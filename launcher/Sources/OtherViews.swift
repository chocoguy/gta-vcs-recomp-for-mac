// Saves, Settings, Logs and Updates
import Combine
import SwiftUI

struct SavesView: View {
    @ObservedObject var model: LauncherModel
    @StateObject private var restoring = ViewState(Optional<String>.none)

    var body: some View {
        Form {
            Section("Memory card") {
                LabeledContent("Saves") {
                    Text(Folders.card.path).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                }
                HStack {
                    Button("Back Up Now") { model.backUp() }.disabled(model.busy)
                    Button("Show in Finder") { LauncherModel.reveal(Folders.card) }
                    Spacer()
                }
                Text("The game also backs the card up by itself before it overwrites or deletes a save.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let task = model.task, ["backup", "restore"].contains(task.kind), !task.ok {
                Section { TaskView(task: task, model: model) }
            }
            Section("Backups") {
                if model.backups.isEmpty {
                    Text("No backups yet.").foregroundStyle(.secondary)
                }
                ForEach(model.backups.indices, id: \.self) { i in
                    let b = model.backups[i]
                    let name = b["name"] as? String ?? "?"
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(date(b)).monospacedDigit()
                            Text("\(b["saves"] as? String ?? "") · \(name)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Restore…") { restoring.value = name }
                            .disabled(model.busy || model.gameRunning)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Saves")
        .toolbar {
            Button { model.listBackups() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
        }
        .confirmationDialog("Restore this backup?", isPresented: Binding(get: { restoring.value != nil }, set: { if !$0 { restoring.value = nil } })) {
            Button("Restore") { if let name = restoring.value { model.restore(name) } }
        } message: {
            Text("The saves on the card now are backed up first, so this can be undone.")
        }
    }

    private func date(_ b: [String: Any]) -> String {
        guard let t = (b["time"] as? NSNumber)?.doubleValue else { return "?" }
        return Date(timeIntervalSince1970: t).formatted(date: .abbreviated, time: .shortened)
    }
}

struct SettingsView: View {
    @ObservedObject var model: LauncherModel

    var body: some View {
        Form {
            Section("When the game starts") {
                Picker("VCS Launcher", selection: $model.gameStart) {
                    ForEach(GameStart.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.radioGroup)
                Text("The game's own settings are in the game: press F2 while playing.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Build folder") {
                LabeledContent("The game is built in") {
                    Text(model.folders?.build.path ?? "?").font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                }
                HStack {
                    Button("Choose Another Folder…") { model.chooseBuildFolder() }.disabled(model.busy || model.gameRunning)
                    Button("Use the Default") { model.defaultBuildFolder() }.disabled(model.busy || model.gameRunning)
                    Button("Show in Finder") { if let b = model.folders?.build { LauncherModel.reveal(b) } }
                    Spacer()
                }
                if !model.buildDirCheck.isEmpty {
                    let ok = model.buildDirCheck["ok"] as? Bool ?? false
                    let path = model.buildDirCheck["path"] as? String ?? ""
                    if ok {
                        Label("The game can be built in \(path).", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        ForEach(model.buildDirCheck["warnings"] as? [String] ?? [], id: \.self) {
                            Label($0, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        }
                        HStack {
                            Button("Build Here") { model.useBuildFolder(path) }.keyboardShortcut(.defaultAction)
                            Button("Cancel") { model.buildDirCheck = [:] }
                        }
                    } else {
                        Label(model.buildDirCheck["problem"] as? String ?? "That folder can't be used.",
                              systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                    }
                }
                Text("About 3 GB. The old folder is left as it is, to delete yourself.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Updates") {
                Toggle("Check for a new release once a day", isOn: $model.checkUpdates)
                    .disabled(!model.isRelease)
            }
            Section("Folders") {
                if let root = model.folders?.root {
                    LabeledContent(model.isRelease ? "The game's files" : "Source folder") {
                        Button("Show in Finder") { LauncherModel.reveal(root) }
                    }
                }
                LabeledContent("Saves and settings") {
                    Button("Show in Finder") { LauncherModel.reveal(Folders.support) }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
    }
}

struct LogsView: View {
    @ObservedObject var model: LauncherModel
    @StateObject private var files = ViewState([URL]())
    @StateObject private var selection = ViewState(Optional<URL>.none)
    @StateObject private var text = ViewState("")
    @StateObject private var shown = ViewState(Optional<Date>.none)
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        HSplitView {
            List(files.value, id: \.self, selection: Binding(get: { selection.value }, set: { selection.value = $0; load(force: true) })) { url in
                VStack(alignment: .leading, spacing: 2) {
                    Text(title(url))
                    Text(model.modified(url).formatted(date: .abbreviated, time: .standard)).font(.caption).foregroundStyle(.secondary)
                }
                .tag(url)
            }
            .frame(minWidth: 190, idealWidth: 220, maxWidth: 280)
            .overlay {
                if files.value.isEmpty {
                    Text("No logs yet. Building or playing writes one.").font(.caption).foregroundStyle(.secondary).padding()
                }
            }
            VStack(spacing: 0) {
                LogTail(lines: text.value.components(separatedBy: "\n"), fill: true)
                    .frame(maxHeight: .infinity)
                    .padding(8)
                Divider()
                HStack {
                    Button("Make a Report") { model.makeReport() }.disabled(model.busy)
                    if let url = selection.value { Button("Show in Finder") { LauncherModel.reveal(url) } }
                    Spacer()
                    Text("A report holds the build logs, the newest game logs and what this Mac is - never your disc or saves.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(8)
            }
        }
        .navigationTitle("Logs")
        .onAppear {
            files.value = model.logFiles()
            selection.value = selection.value ?? files.value.first
            load(force: true)
        }
        .onReceive(timer) { _ in
            files.value = model.logFiles()
            load(force: false)
        }
    }

    private func title(_ url: URL) -> String {
        switch url.deletingPathExtension().lastPathComponent {
        case "launcher_game": return "The game (from VCS Launcher)"
        case "build": return "The build"
        case "configure": return "Setting up the build"
        case "recomp", "build_recomp": return "Recompiling"
        case let name: return name
        }
    }

    private func load(force: Bool) {
        guard let url = selection.value else { text.value = ""; return }
        let date = model.modified(url)
        if !force && date == shown.value { return }
        shown.value = date
        guard let handle = try? FileHandle(forReadingFrom: url) else { text.value = ""; return }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 262_144 ? size - 262_144 : 0)
        text.value = String(decoding: handle.readDataToEndOfFile(), as: UTF8.self)
    }
}

struct UpdatesView: View {
    @ObservedObject var model: LauncherModel

    var body: some View {
        Form {
            Section("This version") {
                LabeledContent("VCS Launcher", value: AppInfo.version)
                if let folders = model.folders { LabeledContent("The game's source", value: folders.sourceVersion) }
            }
            Section("New releases") {
                if !model.isRelease {
                    Text("This VCS Launcher was built from a git clone: update it with git pull, then build again.")
                        .foregroundStyle(.secondary)
                } else {
                    if let version = model.updatedTo {
                        Label("Version \(version) is in place. Restart VCS Launcher to finish.", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Button("Restart") { model.restartAfterUpdate() }.keyboardShortcut(.defaultAction)
                    } else if model.updateAvailable {
                        Label("Version \(model.updateInfo["latest"] as? String ?? "?") is available.", systemImage: "arrow.down.circle.fill")
                            .foregroundStyle(.blue)
                        HStack {
                            Button("Update Now") { model.applyUpdate() }
                                .keyboardShortcut(.defaultAction)
                                .disabled(model.busy || model.gameRunning)
                            if let url = model.updateInfo["url"] as? String, let link = URL(string: url) {
                                Button("Release Page") { NSWorkspace.shared.open(link) }
                            }
                        }
                        Text("VCS Launcher downloads the new disk image and puts the new app where this one is. Your saves and settings stay; the game is built again with the next Play's build.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if let message = model.updateInfo["message"] as? String, !message.isEmpty {
                        Label(message, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                    if let task = model.task, ["update", "update_check"].contains(task.kind), !task.title.hasPrefix("Quietly") {
                        TaskView(task: task, model: model)
                    }
                    HStack {
                        Button("Check Now") { model.checkForUpdates() }.disabled(model.busy)
                        Spacer()
                        if model.lastUpdateCheck > 0 {
                            Text("Last checked \(Date(timeIntervalSince1970: model.lastUpdateCheck).formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Updates")
    }
}
