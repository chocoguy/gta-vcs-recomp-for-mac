// Processes: posix_spawn in a process group of their own, so Cancel stops a tool and everything it started (CMake,
// Ninja, the compilers) with one killpg; no file descriptor of the launcher leaks into them.
import Darwin
import Foundation

final class Spawned: @unchecked Sendable {
    let pid: pid_t
    private let lock = NSLock()
    private var exited = false

    init(pid: pid_t) { self.pid = pid }

    /// SIGTERM to the whole group, then SIGKILL to what is left 3 s later.
    func terminateGroup() {
        let pid = self.pid
        killpg(pid, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let done = self.exited
            self.lock.unlock()
            if !done { killpg(pid, SIGKILL) }
        }
    }

    /// Waits for the process: its exit code, or 128 + the signal that ended it.
    func wait() -> Int32 {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        lock.lock()
        exited = true
        lock.unlock()
        let signal = status & 0x7F
        if signal == 0 { return (status >> 8) & 0xFF }
        return 128 + signal
    }
}

enum Spawn {
    enum Output {
        case pipe            // stdout and stderr into one pipe, read by `onLine`
        case file(URL)       // stdout and stderr into a file (truncated)
        case inherit         // the launcher's own (the command-line forms)
    }

    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    /// Starts `argv` (argv[0] an absolute path) in `cwd`, with `env` added to the launcher's environment. With
    /// `.pipe`, `onLine` gets each line of output on a background thread and `onEnd` the exit code after the last line.
    @discardableResult
    static func start(_ argv: [String], cwd: URL? = nil, env: [String: String] = [:], output: Output = .pipe,
                      newGroup: Bool = true, onLine: (@Sendable (String) -> Void)? = nil,
                      onEnd: (@Sendable (Int32) -> Void)? = nil) throws -> Spawned {
        var actions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }

        var flags = Int32(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
        if newGroup {
            flags |= Int32(POSIX_SPAWN_SETPGROUP)
            posix_spawnattr_setpgroup(&attr, 0)
        }
        var defaults = sigset_t()
        sigfillset(&defaults)
        posix_spawnattr_setsigdefault(&attr, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attr, &mask)
        posix_spawnattr_setflags(&attr, Int16(flags))

        var readEnd: Int32 = -1
        switch output {
        case .pipe:
            var fds: [Int32] = [0, 0]
            guard pipe(&fds) == 0 else { throw Failure(description: "pipe: \(String(cString: strerror(errno)))") }
            readEnd = fds[0]
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_adddup2(&actions, fds[1], 1)
            posix_spawn_file_actions_adddup2(&actions, fds[1], 2)
            posix_spawn_file_actions_addclose(&actions, fds[1])
            defer { close(fds[1]) }
            return try launch(argv, cwd: cwd, env: env, actions: &actions, attr: &attr, readEnd: readEnd,
                              onLine: onLine, onEnd: onEnd)
        case .file(let url):
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_addopen(&actions, 1, url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            posix_spawn_file_actions_adddup2(&actions, 1, 2)
        case .inherit:
            posix_spawn_file_actions_addinherit_np(&actions, 0)
            posix_spawn_file_actions_addinherit_np(&actions, 1)
            posix_spawn_file_actions_addinherit_np(&actions, 2)
        }
        return try launch(argv, cwd: cwd, env: env, actions: &actions, attr: &attr, readEnd: -1, onLine: nil, onEnd: onEnd)
    }

    private static func launch(_ argv: [String], cwd: URL?, env: [String: String],
                               actions: inout posix_spawn_file_actions_t?, attr: inout posix_spawnattr_t?, readEnd: Int32,
                               onLine: (@Sendable (String) -> Void)?, onEnd: (@Sendable (Int32) -> Void)?) throws -> Spawned {
        if let cwd { posix_spawn_file_actions_addchdir(&actions, cwd.path) }
        var environment = ProcessInfo.processInfo.environment
        for (k, v) in env { environment[k] = v }
        let cArgs = argv.map { strdup($0) } + [nil]
        let cEnv = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            cArgs.forEach { free($0) }
            cEnv.forEach { free($0) }
        }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, argv[0], &actions, &attr, cArgs, cEnv)
        guard rc == 0 else {
            if readEnd >= 0 { close(readEnd) }
            throw Failure(description: "\(argv[0]) could not start: \(String(cString: strerror(rc)))")
        }
        let process = Spawned(pid: pid)
        if readEnd >= 0 {
            let thread = Thread {
                var pending = Data()
                var buffer = [UInt8](repeating: 0, count: 65536)
                while true {
                    let n = read(readEnd, &buffer, buffer.count)
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { break }
                    pending.append(buffer, count: n)
                    while let nl = pending.firstIndex(of: 0x0A) {
                        let line = String(decoding: pending[pending.startIndex..<nl], as: UTF8.self)
                        pending.removeSubrange(pending.startIndex...nl)
                        onLine?(line.hasSuffix("\r") ? String(line.dropLast()) : line)
                    }
                }
                if !pending.isEmpty { onLine?(String(decoding: pending, as: UTF8.self)) }
                close(readEnd)
                let code = process.wait()
                onEnd?(code)
            }
            thread.name = "vcs tool output"
            thread.start()
        } else if let onEnd {
            Thread { onEnd(process.wait()) }.start()
        }
        return process
    }

    /// Runs `argv` to the end and returns its output (stdout and stderr) and exit code - short checks only.
    static func capture(_ argv: [String], cwd: URL? = nil, env: [String: String] = [:]) -> (status: Int32, output: String) {
        final class Box: @unchecked Sendable {
            var text = ""
            var status: Int32 = 1
            let lock = NSLock()
        }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        do {
            try start(argv, cwd: cwd, env: env, output: .pipe, newGroup: false, onLine: { line in
                box.lock.lock()
                box.text += line + "\n"
                box.lock.unlock()
            }, onEnd: { code in
                box.status = code
                done.signal()
            })
        } catch {
            return (127, String(describing: error))
        }
        done.wait()
        return (box.status, box.text)
    }
}
