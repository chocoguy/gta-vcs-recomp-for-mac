// Where things are (docs/LAUNCHER.md): the release's files inside the app, the folder they are installed into and
// the game is built in, the build folder the tools use, and the Python that runs them.
import Foundation

enum AppInfo {
    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }
    static var name: String { "VCS Launcher" }
    static var repository: URL { URL(string: "https://github.com/chocoguy/gta-vcs-recomp-for-mac")! }
}

struct Folders {
    /// A release's files inside VCSLauncher.app (Contents/Resources/release), copied into `root` at first start;
    /// nil when the app runs from a clone (tools/build.py --launcher puts it in the repository's root).
    var payload: URL?
    /// The folder with tools/ and src/: the install folder of a release, or the clone.
    var root: URL
    /// The build folder as the tools see it (toolchain.BUILD): VCS_BUILD_DIR, .vcs-build-dir, else build/.
    var build: URL

    static let support = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/VCSRecomp")
    static var card: URL { support.appendingPathComponent("mc0") }

    /// The app bundle (VCS_APP_BUNDLE for update.py), when the app runs from one.
    static var appBundle: URL? {
        let url = Bundle.main.bundleURL
        return url.pathExtension == "app" ? url : nil
    }

    enum Problem: Error, CustomStringConvertible {
        case notFound(String)
        var description: String {
            switch self {
            case .notFound(let at):
                return "VCS Launcher has to stay in the game's folder, next to tools and src (it builds the game from there). It was started from \(at)."
            }
        }
    }

    static func resolve() throws -> Folders {
        let env = ProcessInfo.processInfo.environment
        let exe = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        var payload: URL?
        var root: URL?
        if let app = appBundle {
            let files = app.appendingPathComponent("Contents/Resources/release")
            if exists(files.appendingPathComponent("RELEASE.json")) {
                payload = files
                if let dir = env["VCS_INSTALL_DIR"], !dir.isEmpty {
                    root = URL(fileURLWithPath: dir)
                } else {
                    root = support.appendingPathComponent("install")
                }
            }
        }
        if root == nil {
            // a clone: the app in the repository's root (or anywhere below it)
            var dir = exe.deletingLastPathComponent()
            while dir.path != "/" {
                if exists(dir.appendingPathComponent("tools/build.py")) {
                    root = dir
                    break
                }
                dir.deleteLastPathComponent()
            }
        }
        guard let root else { throw Problem.notFound(exe.deletingLastPathComponent().path) }
        return Folders(payload: payload, root: root, build: buildFolder(root: root))
    }

    static func buildFolder(root: URL) -> URL {
        if let dir = ProcessInfo.processInfo.environment["VCS_BUILD_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir)
        }
        if let chosen = try? String(contentsOf: root.appendingPathComponent(".vcs-build-dir"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !chosen.isEmpty {
            return URL(fileURLWithPath: chosen)
        }
        return root.appendingPathComponent("build")
    }

    /// The release's files aren't in the install folder yet, or are another version's (tools/update.py install).
    var needsInstall: Bool {
        guard let payload else { return false }
        let new = try? Data(contentsOf: payload.appendingPathComponent("RELEASE.json"))
        let old = try? Data(contentsOf: root.appendingPathComponent("RELEASE.json"))
        return new != old
    }

    var sourceVersion: String {
        let from = payload ?? root
        return (try? String(contentsOf: from.appendingPathComponent("VERSION"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
    }

    func tool(_ name: String) -> String { root.appendingPathComponent("tools/\(name)").path }

    /// The game's settings file in the build folder: the launcher keeps its iso= line (vcs's own lines stay).
    var gameIni: URL { build.appendingPathComponent("vcs.ini") }
    var runLogs: URL { build.appendingPathComponent("run") }
    var gameLog: URL { runLogs.appendingPathComponent("launcher_game.log") }

    /// The scripts the launcher runs (tools/release.py's self-test checks a release has them)
    static let tools = ["doctor.py", "build.py", "toolchain.py", "recompile.py", "vcs_disc.py", "backup.py", "report.py",
                        "update.py", "build_dir.py"]

    var missingTools: [String] {
        Self.tools.filter { !Folders.exists(root.appendingPathComponent("tools/\($0)")) }
    }

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
}

enum Toolchain {
    /// Apple's Command Line Tools (or Xcode) are installed: xcode-select knows a developer folder. Without them
    /// /usr/bin/python3 is a stub that opens their installer, so this is asked first.
    static func commandLineToolsInstalled() -> Bool {
        let r = Spawn.capture(["/usr/bin/xcode-select", "-p"])
        guard r.status == 0 else { return false }
        let dir = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return !dir.isEmpty && Folders.exists(URL(fileURLWithPath: dir))
    }

    /// A Python 3.8 or newer for the tools: the Command Line Tools' first (an app started from Finder has no
    /// Homebrew on its PATH), then python3 on PATH.
    static func findPython() -> String? {
        var candidates = ["/usr/bin/python3"]
        for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            candidates.append("\(dir)/python3")
        }
        for exe in candidates where FileManager.default.isExecutableFile(atPath: exe) {
            let r = Spawn.capture([exe, "-I", "-c", "import sys; print(sys.version_info >= (3, 8))"])
            if r.status == 0, r.output.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("True") {
                return exe
            }
        }
        return nil
    }
}

/// The game's settings file: lines the launcher doesn't own stay as they are.
enum GameIni {
    static func value(_ key: String, in url: URL) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == key {
                return parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    static func set(_ key: String, _ value: String, in url: URL) throws {
        var lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        var found = false
        for i in lines.indices {
            let parts = lines[i].split(separator: "=", maxSplits: 1)
            if parts.count >= 1, parts[0].trimmingCharacters(in: .whitespaces) == key {
                lines[i] = "\(key)=\(value)"
                found = true
            }
        }
        if !found { lines.append("\(key)=\(value)") }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

/// View-local state without SwiftUI's @State: in recent SDKs @State is a macro whose plugin only Xcode has, and the
/// launcher builds with the Command Line Tools alone (DECISIONS.md 2026-12-09)
final class ViewState<T>: ObservableObject {
    @Published var value: T
    init(_ value: T) { self.value = value }
}
