// The launcher's state and actions. Every button runs one of tools/ (docs/LAUNCHER.md "The tools"): the launcher only
// shows what they say, so a player's build and the README's manual one are the same pipeline.
import AppKit
import Foundation
import SwiftUI
import UserNotifications

enum Screen: String, CaseIterable, Identifiable {
    case play, saves, settings, logs, updates
    var id: String { rawValue }
    var title: String {
        switch self {
        case .play: return "Play"
        case .saves: return "Saves"
        case .settings: return "Settings"
        case .logs: return "Logs"
        case .updates: return "Updates"
        }
    }
    var symbol: String {
        switch self {
        case .play: return "play.circle"
        case .saves: return "externaldrive"
        case .settings: return "slider.horizontal.3"
        case .logs: return "doc.text.magnifyingglass"
        case .updates: return "arrow.down.circle"
        }
    }
}

/// Settings > When the game starts
enum GameStart: String, CaseIterable, Identifiable {
    case hide, stay, quit
    var id: String { rawValue }
    var title: String {
        switch self {
        case .hide: return "Hide VCS Launcher until the game ends"
        case .stay: return "Keep VCS Launcher open"
        case .quit: return "Quit VCS Launcher"
        }
    }
}

/// The build type (tools/build.py --opt); "" keeps the current build's
enum BuildType: String, CaseIterable, Identifiable {
    case keep = "", standard = "lto", quick = "none", fastest = "pgo"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .keep: return "As before"
        case .standard: return "Standard"
        case .quick: return "Quick"
        case .fastest: return "Fastest"
        }
    }
    var help: String {
        switch self {
        case .keep: return "The type the game was built with last time (Standard for a first build)."
        case .standard: return "Optimised across the whole game (ThinLTO): what most players want."
        case .quick: return "Builds faster, plays a little slower: for trying changes."
        case .fastest: return "Standard plus a profile of the game running: the fastest game, and a build of about half an hour."
        }
    }
}

struct DiscState {
    var path: URL
    var ok: Bool
    var message: String
}

@MainActor
final class LauncherModel: ObservableObject {
    @Published var screen: Screen = .play
    @Published var folders: Folders?
    @Published var folderProblem: String?
    @Published var hasCommandLineTools = true
    @Published var python: String?
    @Published var doctor: [String: Any] = [:]
    @Published var doctorRunning = false
    @Published var doctorProblem: String?
    @Published var disc: DiscState?
    @Published var discChecking = false
    @Published var task: ToolTask?
    @Published var gameStarted: Date?
    @Published var gameStatus = ""
    @Published var backups: [[String: Any]] = []
    @Published var updateInfo: [String: Any] = [:]
    @Published var updatedTo: String?
    @Published var notice = ""
    @Published var buildDirCheck: [String: Any] = [:]
    @AppStorage("buildType") var buildType: BuildType = .keep
    @AppStorage("gameStart") var gameStart: GameStart = .hide
    @AppStorage("checkUpdates") var checkUpdates = true
    @AppStorage("lastUpdateCheck") var lastUpdateCheck: Double = 0

    private var game: Spawned?
    private var waiting: [() -> Void] = [] // background runs asked for while another ran
    private var activity: NSObjectProtocol?
    private var started = false

    var busy: Bool { task?.running == true }
    var gameRunning: Bool { game != nil }
    var isRelease: Bool { folders?.payload != nil }

    // ---- start -------------------------------------------------------------------------------------------------

    func start() {
        guard !started else { return }
        started = true
        do {
            folders = try Folders.resolve()
        } catch {
            folderProblem = String(describing: error)
            return
        }
        checkTools()
    }

    /// The Command Line Tools and Python first; then the release's files into place, or the folder's state.
    func checkTools() {
        Task.detached {
            let clt = Toolchain.commandLineToolsInstalled()
            let python = clt ? Toolchain.findPython() : nil
            await MainActor.run {
                self.hasCommandLineTools = clt
                self.python = python
                guard clt, python != nil, let folders = self.folders else { return }
                if folders.needsInstall {
                    self.install()
                } else {
                    self.folderReady()
                }
            }
        }
    }

    func installCommandLineTools() {
        // macOS' own installer (the call returns at once); Check Again when it has finished
        _ = try? Spawn.start(["/usr/bin/xcode-select", "--install"], output: .pipe, newGroup: false)
        notice = "macOS is showing Apple's installer for the Command Line Tools. Choose Check Again when it has finished."
    }

    private func install() {
        guard let folders, let payload = folders.payload else { return }
        try? FileManager.default.createDirectory(at: folders.root, withIntermediateDirectories: true)
        run("install", "Putting the game's files in place",
            [payload.appendingPathComponent("tools/update.py").path, "install", "--from", payload.path, "--to", folders.root.path])
    }

    private func folderReady() {
        guard let folders else { return }
        if !folders.missingTools.isEmpty {
            folderProblem = "Scripts are missing from \(folders.root.path)/tools: \(folders.missingTools.joined(separator: ", ")). The folder doesn't match this launcher."
            return
        }
        folderProblem = nil
        if let iso = GameIni.value("iso", in: folders.gameIni), !iso.isEmpty {
            let url = iso.hasPrefix("/") ? URL(fileURLWithPath: iso) : folders.build.appendingPathComponent(iso)
            checkDisc(url, save: false)
        }
        refresh()
        listBackups()
        if checkUpdates && isRelease && Date().timeIntervalSince1970 - lastUpdateCheck > 24 * 3600 {
            checkForUpdates(quiet: true)
        }
    }

    // ---- the doctor (the folder's state, docs/LAUNCHER.md) -------------------------------------------------------

    func refresh() {
        guard let folders, let python, !doctorRunning else { return }
        doctorRunning = true
        var argv = [python, "-I", folders.tool("doctor.py"), "--json"]
        if let disc, disc.ok { argv += ["--iso", disc.path.path] }
        let root = folders.root
        Task.detached {
            let r = Spawn.capture(argv, cwd: root, env: ["PYTHONUTF8": "1"])
            let json = Self.parseJSON(r.output)
            await MainActor.run {
                self.doctorRunning = false
                if let json {
                    self.doctor = json
                    self.doctorProblem = nil
                    // the disc the player chose before, as doctor reads it (iso= in the game's vcs.ini); never searched for
                    if self.disc == nil, let d = json["disc"] as? [String: Any], let path = d["path"] as? String,
                       d["ok"] as? Bool == true {
                        self.disc = DiscState(path: URL(fileURLWithPath: path), ok: true,
                                              message: d["title"] as? String ?? d["message"] as? String ?? "")
                    }
                } else {
                    self.doctorProblem = "Couldn't check the folder (doctor.py: status \(r.status)). " +
                        r.output.split(separator: "\n").suffix(3).joined(separator: " ")
                }
            }
        }
    }

    nonisolated static func parseJSON(_ text: String) -> [String: Any]? {
        guard let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a < b,
              let data = String(text[a...b]).data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    func section(_ name: String) -> [String: Any] { doctor[name] as? [String: Any] ?? [:] }
    var next: String { doctor["next"] as? String ?? "" }
    var built: Bool { section("build")["built"] as? Bool ?? false }
    var buildCurrent: Bool { section("build")["current"] as? Bool ?? false }
    var buildReasons: [String] { section("build")["reasons"] as? [String] ?? [] }
    var folderWarnings: [String] {
        var out = section("folder")["warnings"] as? [String] ?? []
        if section("memory")["ok"] as? Bool == false { out.append("Memory: " + (section("memory")["message"] as? String ?? "")) }
        if section("cpu")["ok"] as? Bool == false { out.append(section("cpu")["message"] as? String ?? "") }
        return out
    }
    var builtLine: String {
        let info = section("build")["info"] as? [String: Any] ?? [:]
        var parts: [String] = []
        if let t = (info["time"] as? NSNumber)?.doubleValue {
            let when = Date(timeIntervalSince1970: t)
            let formatter = RelativeDateTimeFormatter()
            formatter.dateTimeStyle = .named
            parts.append(Date().timeIntervalSince(when) < 60 ? "Built just now"
                                                             : "Built " + formatter.localizedString(for: when, relativeTo: Date()))
        }
        if let opt = info["opt"] as? String { parts.append(opt) }
        if let v = (info["source"] as? [String: Any])?["version"] as? String { parts.append("version \(v)") }
        return parts.joined(separator: " · ")
    }

    // ---- the disc ----------------------------------------------------------------------------------------------

    func chooseDisc() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.init(filenameExtension: "iso")!]
        panel.message = "Choose your GTA: Vice City Stories (USA) disc image (.iso)."
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        checkDisc(url, save: true)
    }

    /// tools/vcs_disc.py's check (the same as the game's: SYSTEM.CNF, then the SHA-1 of SLUS_215.90); a good disc
    /// goes into the game's vcs.ini as iso=
    func checkDisc(_ url: URL, save: Bool) {
        guard let folders, let python else { return }
        discChecking = true
        let argv = [python, "-I", folders.tool("vcs_disc.py"), "check", url.path, "--json"]
        Task.detached {
            let r = Spawn.capture(argv, env: ["PYTHONUTF8": "1"])
            let json = Self.parseJSON(r.output) ?? [:]
            await MainActor.run {
                self.discChecking = false
                let ok = json["ok"] as? Bool ?? false
                let message = (ok ? json["title"] as? String : nil) ?? json["message"] as? String ?? "The disc couldn't be checked."
                self.disc = DiscState(path: url, ok: ok, message: message)
                if ok && save {
                    do {
                        try GameIni.set("iso", url.path, in: folders.gameIni)
                    } catch {
                        self.notice = "Couldn't save the disc's place in \(folders.gameIni.path): \(error)"
                    }
                }
                self.refresh()
            }
        }
    }

    // ---- tools ---------------------------------------------------------------------------------------------------

    /// Runs a tool as the task the window shows (one at a time); `later`: after the running one, if any.
    func run(_ kind: String, _ title: String, _ args: [String], later: Bool = false) {
        guard folders != nil, python != nil else { return }
        if busy {
            if later { waiting.append { [weak self] in self?.run(kind, title, args) } }
            return
        }
        guard let folders, let python else { return }
        let t = ToolTask(kind: kind, title: title)
        task = t
        if ["build", "install", "update"].contains(kind) {
            activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                             reason: title)
        }
        t.start(python: python, args: args, folders: folders) { [weak self] t in self?.finished(t) }
    }

    private func finished(_ t: ToolTask) {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        defer {
            if !busy, !waiting.isEmpty { waiting.removeFirst()() }
        }
        switch t.kind {
        case "install":
            if t.ok {
                task = nil
                folderReady()
                return
            }
        case "build":
            if !NSApp.isActive && !t.cancelled { notify(t.ok ? "The game is built" : "The build failed",
                                                        t.ok ? "Choose Play in VCS Launcher." : Errors.help(t.errorCode).title) }
            if t.ok && gameStart != .stay { NSApp.requestUserAttention(.informationalRequest) }
        case "backup_list":
            if t.ok { backups = t.result["backups"] as? [[String: Any]] ?? [] }
            task = t.ok ? nil : t
            return
        case "backup", "restore":
            if t.ok {
                notice = t.kind == "backup" ? "Saves backed up: \(t.result["path"] as? String ?? "")"
                                            : "Saves restored (the card before it was backed up too)."
                task = nil
                listBackups()
                return
            }
        case "update_check":
            lastUpdateCheck = Date().timeIntervalSince1970
            if t.ok { updateInfo = t.result }
            if t.ok || t.title.hasPrefix("Quietly") { task = nil }
            return
        case "update":
            if t.ok, t.result["restart"] as? Bool == true {
                updatedTo = t.result["version"] as? String
                updateInfo = [:]
            }
        case "report":
            if t.ok, let path = t.result["path"] as? String {
                notice = "Report saved: \(path)"
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                task = nil
                return
            }
        case "build_dir_check":
            buildDirCheck = t.result.isEmpty ? ["ok": false, "problem": t.errorMessage] : t.result
            task = nil
            return
        case "build_dir_set":
            if t.ok, let folders = self.folders {
                self.folders?.build = Folders.buildFolder(root: folders.root)
                buildDirCheck = [:]
                notice = t.result["old_built"] as? Bool == true
                    ? "Build folder changed. The game is built again there; the old folder can be deleted afterwards: \(t.result["previous"] as? String ?? "")"
                    : "Build folder changed: \(t.result["path"] as? String ?? "")"
                task = nil
            }
        default:
            break
        }
        refresh()
    }

    func build() {
        guard let folders, let disc, disc.ok else { return }
        var args = [folders.tool("build.py"), "--recompile-if-needed", disc.path.path, "--progress", "json"]
        if buildType != .keep { args += ["--opt", buildType.rawValue] }
        run("build", built ? "Updating the build" : "Building the game", args)
    }

    func cancelTask() { task?.cancel() }

    func dismissTask() { if task?.running == false { task = nil } }

    // ---- the game ------------------------------------------------------------------------------------------------

    var canPlay: Bool {
        guard let disc, disc.ok, built, !busy, !gameRunning, hasCommandLineTools else { return false }
        return true
    }

    func play() {
        guard canPlay, let folders, let disc else { return }
        let exe = folders.root.appendingPathComponent(section("build")["exe"] as? String ?? "build/vcs")
        guard Folders.exists(exe) else {
            gameStatus = "The game isn't built yet: build it first."
            return
        }
        do {
            game = try Spawn.start([exe.path, disc.path.path], cwd: exe.deletingLastPathComponent(),
                                   output: .file(folders.gameLog), onEnd: { code in
                Task { @MainActor in self.gameEnded(code) }
            })
            gameStarted = Date()
            gameStatus = ""
            switch gameStart {
            case .hide: NSApp.hide(nil)
            case .quit: NSApp.terminate(nil)
            case .stay: break
            }
        } catch {
            gameStatus = "The game couldn't start: \(error)"
        }
    }

    private func gameEnded(_ code: Int32) {
        game = nil
        gameStarted = nil
        gameStatus = code == 0 ? "" : Errors.gameExit(code)
        if gameStart == .hide { NSApp.unhide(nil) }
        if code != 0 { NSApp.activate() }
        listBackups()
    }

    // ---- saves ---------------------------------------------------------------------------------------------------

    func listBackups() {
        guard let folders else { return }
        run("backup_list", "Listing backups", [folders.tool("backup.py"), "list"], later: true)
    }

    func backUp() {
        guard let folders else { return }
        run("backup", "Backing up your saves", [folders.tool("backup.py"), "create"])
    }

    func restore(_ name: String) {
        guard let folders, !gameRunning else { return }
        run("restore", "Restoring saves", [folders.tool("backup.py"), "restore", name])
    }

    // ---- logs and reports -----------------------------------------------------------------------------------------

    func makeReport() {
        guard let folders else { return }
        run("report", "Making a report", [folders.tool("report.py")])
    }

    /// The build folder's logs, newest first
    func logFiles() -> [URL] {
        guard let folders else { return [] }
        let fm = FileManager.default
        var out: [URL] = []
        for dir in [folders.build, folders.runLogs] {
            let entries = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            out += entries.filter { $0.pathExtension == "log" }
        }
        return out.sorted { modified($0) > modified($1) }
    }

    func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    // ---- the build folder -----------------------------------------------------------------------------------------

    func chooseBuildFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = "Choose where the game is built (about 3 GB)."
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url, let folders else { return }
        run("build_dir_check", "Checking the folder", [folders.tool("build_dir.py"), "check", url.path])
    }

    func useBuildFolder(_ path: String) {
        guard let folders else { return }
        run("build_dir_set", "Changing the build folder", [folders.tool("build_dir.py"), "set", path])
    }

    func defaultBuildFolder() {
        guard let folders else { return }
        run("build_dir_set", "Changing the build folder", [folders.tool("build_dir.py"), "reset"])
    }

    // ---- updates (tools/update.py: GitHub's newest release, the app replaced in place) ----------------------------

    func checkForUpdates(quiet: Bool = false) {
        guard let folders else { return }
        run("update_check", quiet ? "Quietly checking for updates" : "Checking for updates", [folders.tool("update.py"), "check"],
            later: quiet)
    }

    var updateAvailable: Bool { updateInfo["newer"] as? Bool == true }

    func applyUpdate() {
        guard let folders else { return }
        run("update", "Updating", [folders.tool("update.py"), "apply"])
    }

    /// The new app (update.py put it where this one was) started with --after-update: it waits for this one to end
    func restartAfterUpdate() {
        guard let bundle = Folders.appBundle else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = ["--after-update", String(getpid())]
        NSWorkspace.shared.openApplication(at: bundle, configuration: config) { _, error in
            Task { @MainActor in
                if let error {
                    self.notice = "Couldn't start the new version: \(error.localizedDescription). Quit and open VCS Launcher again."
                } else {
                    NSApp.terminate(nil)
                }
            }
        }
    }

    // ---- notifications ------------------------------------------------------------------------------------------

    private func notify(_ title: String, _ body: String) {
        let center = UNUserNotificationCenter.current()
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    static func reveal(_ url: URL) {
        if Folders.exists(url) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }
}
