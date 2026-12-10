// Play: what the game needs, in order - Apple's Command Line Tools, the disc, a build - and the Play button.
import SwiftUI
import UniformTypeIdentifiers

struct PlayView: View {
    @ObservedObject var model: LauncherModel
    @StateObject private var dropTargeted = ViewState(false)

    var body: some View {
        Form {
            if model.updateAvailable, let latest = model.updateInfo["latest"] as? String {
                Section {
                    HStack {
                        Label("VCS Launcher \(latest) is available.", systemImage: "arrow.down.circle.fill")
                        Spacer()
                        Button("Details") { model.screen = .updates }
                        Button("Update") { model.screen = .updates; model.applyUpdate() }
                            .disabled(model.busy || model.gameRunning)
                    }
                }
            }
            if let problem = model.folderProblem {
                Section {
                    Label(problem, systemImage: "xmark.octagon.fill").foregroundStyle(.red).textSelection(.enabled)
                }
            }
            if !model.hasCommandLineTools {
                commandLineTools
            } else if model.python == nil && model.folders != nil {
                Section {
                    Label("Checking the Command Line Tools…", systemImage: "hourglass")
                }
            }
            if let task = model.task, task.kind == "install" {
                Section("Setting up") { TaskView(task: task, model: model) }
            }
            if model.hasCommandLineTools && model.folderProblem == nil && model.task?.kind != "install" {
                discSection
                gameSection
                playSection
            }
            if !model.notice.isEmpty {
                Section {
                    HStack(alignment: .top) {
                        Text(model.notice).font(.callout).textSelection(.enabled)
                        Spacer()
                        Button { model.notice = "" } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Play")
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.busy, let url = urls.first, url.pathExtension.lowercased() == "iso" else { return false }
            model.checkDisc(url, save: true)
            return true
        } isTargeted: { dropTargeted.value = $0 }
    }

    private var commandLineTools: some View {
        Section("Apple's Command Line Tools") {
            Label("The game is compiled on your Mac, with Apple's free Command Line Tools (the compiler, git and Python the build uses).",
                  systemImage: "hammer")
            HStack {
                Button("Install the Command Line Tools") { model.installCommandLineTools() }
                    .keyboardShortcut(.defaultAction)
                Button("Check Again") { model.checkTools() }
                Spacer()
            }
            Text("macOS shows Apple's installer (about 1 GB to download). Choose Check Again when it has finished.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var discSection: some View {
        Section("Disc") {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.disc?.path.lastPathComponent ?? "No disc image chosen")
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(model.disc == nil ? .secondary : .primary)
                    Text("Your own copy of GTA: Vice City Stories for the PS2 (USA, SLUS-21590) as an .iso. Drop it here, or choose it.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.discChecking { ProgressView().controlSize(.small) }
                if let disc = model.disc {
                    Button("Show in Finder") { LauncherModel.reveal(disc.path) }
                }
                Button("Choose…") { model.chooseDisc() }
                    .disabled(model.busy)
            }
            if let disc = model.disc {
                Label(disc.message, systemImage: disc.ok ? "checkmark.seal.fill" : "xmark.octagon.fill")
                    .foregroundStyle(disc.ok ? .green : .red)
                    .textSelection(.enabled)
            }
        }
        .listRowBackground(dropTargeted.value ? Color.accentColor.opacity(0.15) : nil)
    }

    private var gameSection: some View {
        Section("Game") {
            if model.doctorRunning && model.doctor.isEmpty {
                HStack { ProgressView().controlSize(.small); Text("Checking the folder…").foregroundStyle(.secondary) }
            } else if let problem = model.doctorProblem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).textSelection(.enabled)
                Button("Check Again") { model.refresh() }
            } else if model.built && model.buildCurrent {
                Label(model.builtLine.isEmpty ? "Built and up to date" : model.builtLine, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else if model.built {
                Label("The build is out of date", systemImage: "arrow.triangle.2.circlepath")
                ForEach(model.buildReasons, id: \.self) { Text("• " + $0).font(.caption).foregroundStyle(.secondary) }
            } else if !model.doctor.isEmpty {
                Text("Not built yet. The first build recompiles the game from your disc and compiles it for this Mac: about 10 to 20 minutes, and 3 GB of space.")
                    .foregroundStyle(.secondary)
            }
            ForEach(model.folderWarnings, id: \.self) { w in
                Label(w, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            if let task = model.task, task.kind == "build" {
                TaskView(task: task, model: model)
            }
            if model.task?.running != true || model.task?.kind != "build" {
                HStack {
                    Picker("Build type", selection: $model.buildType) {
                        ForEach(BuildType.allCases) { Text($0.title).tag($0) }
                    }
                    .frame(maxWidth: 320)
                    Spacer()
                    Button(model.built ? (model.buildCurrent ? "Build Again" : "Update the Build") : "Build") { model.build() }
                        .disabled(model.busy || model.gameRunning || model.disc?.ok != true)
                        .keyboardShortcut(model.built ? nil : .defaultAction) // once built, Play is the main action
                }
                Text(model.buildType.help).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var playSection: some View {
        Section {
            HStack(spacing: 14) {
                Button {
                    model.play()
                } label: {
                    Label("Play", systemImage: "play.fill").frame(minWidth: 120)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(model.canPlay ? .defaultAction : nil)
                .disabled(!model.canPlay)
                if let started = model.gameStarted {
                    TimelineView(.periodic(from: started, by: 1)) { context in
                        Label("Playing · \(Duration.seconds(context.date.timeIntervalSince(started)).formatted(.time(pattern: .minuteSecond)))",
                              systemImage: "gamecontroller.fill")
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            if !model.gameStatus.isEmpty {
                Label(model.gameStatus, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).textSelection(.enabled)
                Button("Open the Game's Log") { model.screen = .logs }
            }
        }
    }
}

/// A running or finished tool: stages, progress, time, Cancel, the log, and on a failure what it means
struct TaskView: View {
    @ObservedObject var task: ToolTask
    @ObservedObject var model: LauncherModel
    @StateObject private var confirmCancel = ViewState(false)
    @StateObject private var showLog = ViewState(false)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if task.running {
                TimelineView(.periodic(from: task.started, by: 1)) { context in
                    VStack(alignment: .leading, spacing: 6) {
                        if let f = task.fraction {
                            ProgressView(value: f) { Text(task.currentStage) }
                        } else {
                            ProgressView { Text(task.currentStage) }
                        }
                        Text(timeLine(now: context.date)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
            if task.stages.count > 1 || (task.finished && !task.stages.isEmpty) {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(task.stages) { stage in
                        HStack(spacing: 6) {
                            Image(systemName: stageSymbol(stage)).foregroundStyle(stageColour(stage)).frame(width: 14)
                            Text(stage.title).font(.callout)
                            Spacer()
                            if let end = stage.end {
                                Text(Duration.seconds(end.timeIntervalSince(stage.start)).formatted(.units(allowed: [.minutes, .seconds], width: .narrow)))
                                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                    }
                }
            }
            if task.ok {
                Label(doneText, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else if task.cancelled && task.finished {
                Label("Cancelled. A new build continues where this one stopped.", systemImage: "stop.circle")
                    .foregroundStyle(.secondary)
            } else if task.failed {
                let help = Errors.help(task.errorCode)
                VStack(alignment: .leading, spacing: 4) {
                    Label(help.title, systemImage: "xmark.octagon.fill").font(.headline).foregroundStyle(.red)
                    Text(help.fix)
                    if !task.errorMessage.isEmpty {
                        Text(task.errorMessage).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
            }
            HStack {
                if task.running {
                    Button("Cancel") { confirmCancel.value = true }
                } else if task.failed && task.kind == "build" {
                    Button("Try Again") { model.build() }.keyboardShortcut(.defaultAction)
                }
                if task.failed {
                    if let log = task.logURL { Button("Open the Log") { NSWorkspace.shared.open(log) } }
                    Button("Make a Report") { model.makeReport() }
                }
                Button(showLog.value ? "Hide Details" : "Show Details") { showLog.value.toggle() }
                Spacer()
                if task.finished && task.kind != "install" {
                    Button("Done") { model.dismissTask() }
                }
            }
            if showLog.value || task.failed {
                LogTail(lines: task.log)
            }
        }
        .confirmationDialog("Stop \(task.title.lowercased())?", isPresented: $confirmCancel.value) {
            Button("Stop", role: .destructive) { task.cancel() }
            Button("Keep Going", role: .cancel) {}
        } message: {
            Text(task.kind == "build" ? "A new build continues where this one stopped." : "")
        }
    }

    private var doneText: String {
        switch task.kind {
        case "build": return "The game is built. Choose Play."
        case "update": return "Updated. Restart VCS Launcher to finish."
        default: return "Done."
        }
    }

    private func timeLine(now: Date) -> String {
        var parts: [String] = []
        if let f = task.fraction { parts.append("\(Int(f * 100))%") }
        parts.append(Duration.seconds(now.timeIntervalSince(task.started)).formatted(.time(pattern: .minuteSecond)) + " so far")
        if let eta = task.eta, eta > 0 {
            parts.append("about " + Duration.seconds(eta).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide, maximumUnitCount: 1)) + " left")
        } else if task.note == "linking" {
            parts.append("linking and optimising: one long step")
        }
        return parts.joined(separator: " · ")
    }

    private func stageSymbol(_ s: Stage) -> String {
        let last = s.id == task.stages.last?.id
        if s.end == nil || (last && task.finished && !task.ok) {
            if task.running { return "circle.dotted" }
            return task.cancelled ? "stop.circle" : "xmark.circle.fill"
        }
        return "checkmark.circle.fill"
    }

    private func stageColour(_ s: Stage) -> Color {
        let last = s.id == task.stages.last?.id
        if last && task.failed { return .red }
        if (last && task.cancelled) || s.end == nil { return .secondary }
        return .green
    }
}

/// The last lines of a log, scrolled to the end
struct LogTail: View {
    let lines: [String]
    var fill = false // the whole height it is given (the Logs page), not a panel in a form

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(lines.suffix(400).joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                Color.clear.frame(height: 1).id("end")
            }
            .frame(minHeight: 120, maxHeight: fill ? .infinity : 220)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .onChange(of: lines.count) { proxy.scrollTo("end", anchor: .bottom) }
            .onAppear { proxy.scrollTo("end", anchor: .bottom) }
        }
    }
}
