// VCS Launcher: from "downloaded the release" to playing, without a terminal (docs/LAUNCHER.md). SwiftUI since
// 2026-12-09, modelled on the MacAndreas launcher (DECISIONS.md).
//
//   VCSLauncher                          the window
//   VCSLauncher --check                  tools/doctor.py's report in the terminal
//   VCSLauncher --build [--iso X]        tools/build.py --recompile-if-needed, its output in the terminal
//   VCSLauncher --play [--iso X]         start the game and wait for it; its exit code
//   VCSLauncher --self-test [--iso X]    the launcher's own checks (CI, tools/release.py): folder, Python, scripts,
//                                        doctor, the disc check
//   ... --out FILE                       the output to a file instead (scripts, CI)
//   VCSLauncher --after-update PID       (Restart after an update) wait for the old launcher to end, then the window
import AppKit
import Darwin
import SwiftUI

@main
@MainActor
enum Main {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if let i = args.firstIndex(of: "--after-update"), i + 1 < args.count, let pid = Int32(args[i + 1]) {
            // the old launcher is ending (it started this one and quits): at most 15 s
            for _ in 0..<150 where kill(pid, 0) == 0 { usleep(100_000) }
        }
        if args.contains(where: { ["--check", "--build", "--play", "--self-test"].contains($0) }) {
            exit(Headless.run(args))
        }
        LauncherApp.main()
    }
}

final class LauncherDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct LauncherApp: App {
    @NSApplicationDelegateAdaptor(LauncherDelegate.self) var delegate
    @StateObject private var model = LauncherModel()

    var body: some Scene {
        Window("VCS Launcher", id: "main") {
            ContentView(model: model)
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    model.screen = .updates
                    model.checkForUpdates()
                }
                .disabled(!model.isRelease || model.busy)
            }
            CommandGroup(replacing: .help) {
                Button("Show Logs") { model.screen = .logs }
                Button("Make a Report") { model.makeReport() }.disabled(model.busy)
                Button("VCS Launcher on GitHub") { NSWorkspace.shared.open(AppInfo.repository) }
            }
        }
    }
}

struct ContentView: View {
    @ObservedObject var model: LauncherModel

    var body: some View {
        NavigationSplitView {
            List(Screen.allCases, selection: Binding(get: { model.screen }, set: { if let s = $0 { model.screen = s } })) { screen in
                Label(screen.title, systemImage: screen.symbol)
                    .badge(badge(for: screen))
                    .tag(screen)
            }
            .navigationSplitViewColumnWidth(min: 160, ideal: 180)
        } detail: {
            switch model.screen {
            case .play: PlayView(model: model)
            case .saves: SavesView(model: model)
            case .settings: SettingsView(model: model)
            case .logs: LogsView(model: model)
            case .updates: UpdatesView(model: model)
            }
        }
        .frame(minWidth: 780, minHeight: 580)
        .onAppear { model.start() }
    }

    private func badge(for screen: Screen) -> Text? {
        switch screen {
        case .play:
            if model.task?.kind == "build" && model.task?.running == true { return Text("…") }
            if model.gameRunning { return Text("▶") }
            return nil
        case .updates:
            return model.updateAvailable || model.updatedTo != nil ? Text("New") : nil
        default:
            return nil
        }
    }
}

/// The command-line forms: the same folder and tools as the window, their output in the terminal (or --out FILE)
enum Headless {
    static func value(_ args: [String], _ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static func run(_ args: [String]) -> Int32 {
        if let out = value(args, "--out") {
            let fd = open(out, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            if fd >= 0 {
                dup2(fd, 1)
                dup2(fd, 2)
                close(fd)
            }
        }
        setvbuf(stdout, nil, _IOLBF, 0)
        let folders: Folders
        do {
            folders = try Folders.resolve()
        } catch {
            print("error: \(error)")
            return 1
        }
        guard Toolchain.commandLineToolsInstalled() else {
            print("error: Apple's Command Line Tools are needed (the compiler, git and Python the build uses): xcode-select --install")
            return 1
        }
        guard let python = Toolchain.findPython() else {
            print("error: no Python 3.8 or newer found (it comes with the Command Line Tools)")
            return 1
        }
        let env = ["PYTHONUTF8": "1", "PYTHONUNBUFFERED": "1"]
        func tool(_ script: [String], from root: URL? = nil) -> Int32 {
            var argv = [python, "-I"]
            if let payload = folders.payload, script.first?.hasPrefix(payload.path) == true { argv.append("-B") }
            var e = env
            if folders.payload != nil, let bundle = Folders.appBundle { e["VCS_APP_BUNDLE"] = bundle.path }
            guard let p = try? Spawn.start(argv + script, cwd: root ?? folders.root, env: e, output: .inherit,
                                           newGroup: false) else { return 127 }
            return p.wait()
        }
        // a release's files into the install folder first (tools/update.py install)
        if folders.needsInstall, let payload = folders.payload {
            print("putting the game's files in place: \(folders.root.path)")
            try? FileManager.default.createDirectory(at: folders.root, withIntermediateDirectories: true)
            let code = tool([payload.appendingPathComponent("tools/update.py").path, "install", "--from", payload.path,
                             "--to", folders.root.path])
            if code != 0 {
                print("error: the files couldn't be put in place (update.py install: \(code))")
                return 1
            }
        }
        var iso = value(args, "--iso")
        if iso == nil, let saved = GameIni.value("iso", in: folders.gameIni), !saved.isEmpty { iso = saved }

        if args.contains("--check") { return tool([folders.tool("doctor.py")]) }
        if args.contains("--build") {
            return tool([folders.tool("build.py"), "--recompile-if-needed"] + (iso.map { [$0] } ?? []))
        }
        if args.contains("--play") {
            guard let iso else {
                print("error: no disc: give --iso, or choose it in the window first")
                return 2
            }
            let exe = folders.build.appendingPathComponent("vcs")
            guard let game = try? Spawn.start([exe.path, iso], cwd: folders.build, output: .file(folders.gameLog)) else {
                print("error: the game isn't built: \(exe.path)")
                return 1
            }
            print("playing; the game's output: \(folders.gameLog.path)")
            return game.wait()
        }
        return selfTest(folders: folders, python: python, iso: value(args, "--iso"))
    }

    static func selfTest(folders: Folders, python: String, iso: String?) -> Int32 {
        var failed = 0
        func check(_ ok: Bool, _ what: String) {
            print("[\(ok ? "ok" : "FAIL")] \(what)")
            if !ok { failed += 1 }
        }
        check(Folders.exists(folders.root.appendingPathComponent("tools/build.py")), "folder: \(folders.root.path)")
        if let payload = folders.payload { check(!folders.needsInstall, "the release's files in place (from \(payload.path))") }
        check(true, "python: \(python)")
        let missing = folders.missingTools
        check(missing.isEmpty, missing.isEmpty ? "scripts: all in tools" : "scripts missing: \(missing.joined(separator: ", "))")
        let doctor = Spawn.capture([python, "-I", folders.tool("doctor.py"), "--json"] + (iso.map { ["--iso", $0] } ?? []),
                                   cwd: folders.root, env: ["PYTHONUTF8": "1"])
        let json = LauncherModel.parseJSON(doctor.output)
        check(json != nil, "doctor.py --json" + (json == nil ? ": status \(doctor.status)" : ""))
        let next = json?["next"] as? String ?? ""
        check(!next.isEmpty, "doctor's next step: \(next)")
        func disc(_ path: String) -> [String: Any] {
            let r = Spawn.capture([python, "-I", folders.tool("vcs_disc.py"), "check", path, "--json"], env: ["PYTHONUTF8": "1"])
            return LauncherModel.parseJSON(r.output) ?? [:]
        }
        if let iso {
            let d = disc(iso)
            check(d["ok"] as? Bool == true, "disc: \(d["title"] as? String ?? d["message"] as? String ?? "?")")
        }
        let none = disc(folders.root.appendingPathComponent("no-such-disc.iso").path)
        check(none["ok"] as? Bool == false && none["code"] as? String == "not_found", "disc check refuses a missing file")
        let text = disc(folders.root.appendingPathComponent("README.md").path)
        check(text["ok"] as? Bool == false && text["code"] as? String == "not_iso",
              "disc check refuses a text file: \(text["message"] as? String ?? "")")
        if let bundle = Folders.appBundle {
            check(Folders.exists(bundle.appendingPathComponent("Contents/Resources/launcher.icns")), "the app's icon")
        }
        print(failed == 0 ? "self-test ok" : "self-test FAILED")
        return failed == 0 ? 0 : 1
    }
}
