// One run of a tool: its `@vcs {json}` event lines (tools/toolchain.py event / stage / fail) turned into stages,
// progress and an error with its code; everything else is its log (docs/LAUNCHER.md "Events").
import AppKit
import Foundation

struct Stage: Identifiable {
    let id: Int
    var title: String
    var start: Date
    var end: Date?
}

@MainActor
final class ToolTask: ObservableObject, Identifiable {
    let id = UUID()
    let kind: String
    let title: String
    let started = Date()
    @Published var stages: [Stage] = []
    @Published var fraction: Double?   // 0...1; nil: no count yet (an endless bar)
    @Published var eta: Double?        // seconds left
    @Published var note = ""
    @Published var log: [String] = []
    @Published var finished = false
    @Published var exitCode: Int32 = 0
    @Published var errorCode = ""
    @Published var errorMessage = ""
    @Published var errorLog = ""
    @Published var cancelled = false
    @Published var ended: Date?
    var result: [String: Any] = [:]
    fileprivate var process: Spawned?

    static let logLines = 4000
    static let eventPrefix = "@vcs "

    init(kind: String, title: String) {
        self.kind = kind
        self.title = title
    }

    var running: Bool { !finished }
    var ok: Bool { finished && !cancelled && exitCode == 0 && errorCode.isEmpty }
    var failed: Bool { finished && !cancelled && !ok }
    var currentStage: String { stages.last?.title ?? title }

    func handle(_ line: String) {
        guard line.hasPrefix(Self.eventPrefix) else {
            log.append(line)
            if log.count > Self.logLines { log.removeFirst(log.count - Self.logLines) }
            return
        }
        let json = line.dropFirst(Self.eventPrefix.count)
        guard let data = json.data(using: .utf8),
              let e = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            log.append(line)
            return
        }
        if let id = e["stage"] as? String {
            if !stages.isEmpty, stages[stages.count - 1].end == nil { stages[stages.count - 1].end = Date() }
            stages.append(Stage(id: stages.count, title: e["title"] as? String ?? id, start: Date()))
            fraction = nil
            eta = nil
            note = ""
            _ = id
        }
        if let n = (e["progress"] as? NSNumber)?.doubleValue {
            let total = (e["total"] as? NSNumber)?.doubleValue ?? 0
            fraction = total > 0 ? min(1, max(0, n / total)) : nil
            eta = (e["eta"] as? NSNumber)?.doubleValue
            note = e["note"] as? String ?? ""
        }
        if let code = e["error"] as? String {
            errorCode = code
            errorMessage = e["message"] as? String ?? ""
            errorLog = e["log"] as? String ?? ""
        }
        if e["result"] != nil { result = e }
    }

    func finish(_ code: Int32) {
        exitCode = code
        finished = true
        ended = Date()
        if !stages.isEmpty, stages[stages.count - 1].end == nil { stages[stages.count - 1].end = Date() }
        if !cancelled && code != 0 && errorCode.isEmpty {
            errorCode = kind == "install" ? "install_failed" : "python_failed"
            errorMessage = "\(title) stopped (exit code \(code))."
        }
    }

    func cancel() {
        guard running, let process else { return }
        cancelled = true
        log.append("Cancelling…")
        process.terminateGroup()
    }

    /// Starts the tool (python -I [-B] script args) and feeds its output into this task on the main actor.
    func start(python: String, args: [String], folders: Folders, onDone: @escaping @MainActor (ToolTask) -> Void) {
        var argv = [python, "-I"]
        // the release's own copy of the scripts inside VCSLauncher.app: no __pycache__ written there (a sealed
        // resource added breaks the app's signature, and macOS refuses it)
        if let payload = folders.payload, let script = args.first, script.hasPrefix(payload.path) { argv.append("-B") }
        argv += args
        var env = ["VCS_PROGRESS": "json", "PYTHONUTF8": "1", "PYTHONIOENCODING": "utf-8", "PYTHONUNBUFFERED": "1"]
        if folders.payload != nil, let bundle = Folders.appBundle { env["VCS_APP_BUNDLE"] = bundle.path }
        do {
            process = try Spawn.start(argv, cwd: folders.root, env: env, output: .pipe, onLine: { line in
                Task { @MainActor in self.handle(line) }
            }, onEnd: { code in
                Task { @MainActor in
                    self.finish(code)
                    onDone(self)
                }
            })
        } catch {
            errorCode = "python_failed"
            errorMessage = String(describing: error)
            finish(127)
            onDone(self)
        }
    }

    /// The log to open for this task: the one the error names, else the newest log the tool writes.
    var logURL: URL? { errorLog.isEmpty ? nil : URL(fileURLWithPath: errorLog) }
}

struct ErrorHelp {
    var title: String
    var fix: String
}

/// What a failure's code means and what to do (the C++ launcher's table for macOS, launcher/model/tasks.cpp until
/// 2026-12-09)
enum Errors {
    static let table: [String: ErrorHelp] = [
        "no_clt": ErrorHelp(title: "Apple's Command Line Tools aren't installed",
                            fix: "Use Install the Command Line Tools on the Play page: macOS opens Apple's installer. Choose Check Again when it has finished."),
        "install_failed": ErrorHelp(title: "The game's files couldn't be put in place",
                                    fix: "Check there is free space in your home folder, then start VCS Launcher again. Open the log for the details."),
        "app_translocated": ErrorHelp(title: "Move VCS Launcher to Applications first",
                                      fix: "macOS runs an app straight from a download in a read-only copy, which can't be updated. Drag VCS Launcher to Applications in Finder, start it from there, then update again."),
        "cpu_unsupported": ErrorHelp(title: "This Mac has an Intel processor",
                                     fix: "The game is for Apple Silicon Macs (M1 and newer)."),
        "no_disc": ErrorHelp(title: "No disc image", fix: "Choose your GTA: Vice City Stories (USA) .iso on the Play page."),
        "disc_not_found": ErrorHelp(title: "The disc image is gone", fix: "It was moved or deleted: choose it again on the Play page."),
        "wrong_disc": ErrorHelp(title: "This is not the supported disc",
                                fix: "Only GTA: Vice City Stories for the USA (SLUS-21590) works. Choose another image."),
        "download_failed": ErrorHelp(title: "A download failed",
                                     fix: "The first build downloads libraries. Check the internet connection and try again."),
        "configure_failed": ErrorHelp(title: "Setting up the build failed", fix: "Open the log for the details, or make a report for help."),
        "disk_full": ErrorHelp(title: "The disk is full", fix: "Free some space (a build needs about 3 GB) and build again."),
        "out_of_memory": ErrorHelp(title: "The Mac ran out of memory", fix: "Close other apps and build again; it continues where it stopped."),
        "file_dates": ErrorHelp(title: "Files are dated in the future",
                                fix: "Some files are newer than the Mac's clock, so the build keeps starting over. Check the date, time and time zone in System Settings, then build again."),
        "file_locked": ErrorHelp(title: "A file was locked", fix: "Something else held a file of the build. Build again."),
        "build_failed": ErrorHelp(title: "The build failed", fix: "Open the log for the details, or make a report for help."),
        "recompiler_failed": ErrorHelp(title: "Recompiling the game failed", fix: "Open the log for the details, or make a report for help."),
        "shader": ErrorHelp(title: "A shader doesn't compile", fix: "Open the log for the details, or make a report for help."),
        "illegal_instruction": ErrorHelp(title: "A program used an instruction this Mac doesn't have",
                                         fix: "Build again: the build is set up for this Mac. If it happens again, make a report for help."),
        "python_failed": ErrorHelp(title: "A tool could not run", fix: "Python stopped with an error: open the log."),
        "git_checkout": ErrorHelp(title: "This is a git checkout", fix: "Update it with git pull, then build again."),
        "build_dir_refused": ErrorHelp(title: "That folder can't be used", fix: "Choose another folder for the build."),
        "network": ErrorHelp(title: "No connection", fix: "Check the internet connection and try again."),
        "update_incomplete": ErrorHelp(title: "The update couldn't replace every file",
                                       fix: "Something held some of them open. Close the game and update again, or download the new disk image from the release page."),
    ]

    static func help(_ code: String) -> ErrorHelp {
        table[code] ?? ErrorHelp(title: "Something went wrong", fix: "Open the log for the details, or make a report for help.")
    }

    /// The game's exit codes (src/disc/vcs_disc_id.h) and signals, for the line under Play
    static func gameExit(_ code: Int32) -> String {
        switch code {
        case 0: return "The game closed normally."
        case 2: return "The game found no disc image: choose it again on the Play page."
        case 3: return "The game couldn't read the disc image. Is it on a drive that was disconnected?"
        case 4: return "The disc image isn't GTA: Vice City Stories (USA)."
        case 5: return "The game couldn't start its window, graphics or sound. The log says which."
        case 129...160:
            let names: [Int32: String] = [4: "an illegal instruction", 6: "an abort", 9: "being killed", 10: "a bus error",
                                          11: "a crash (segmentation fault)", 15: "being stopped"]
            return "The game ended with \(names[code - 128] ?? "signal \(code - 128)"). The log has the details; Make a Report on the Logs page collects them."
        default: return "The game stopped with status \(code). The log has the details."
        }
    }
}
