import SwiftUI
import CanopyDesktop
import CanopySpeech
import CanopyCamera
import CanopyBrowser
import CanopyPoster
import ApplicationServices

enum SectionName: String, CaseIterable {
    case desktop = "Desktop", browser = "Web", camera = "Hand game", poster = "Poster", notes = "Field Notes"
}

struct WorkspaceView: View {
    @ObservedObject var model: Workspace

    var body: some View {
        VStack(spacing: 12) {
            Picker("Workspace", selection: $model.section) {
                ForEach(SectionName.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented).disabled(model.running)
            Divider()
            Group {
                switch model.section {
                case .desktop: DesktopView(model: model)
                case .browser: BrowserView()
                case .camera: HandGameView()
                case .poster: PosterView()
                case .notes: ControlRoom(model: model)
                }
            }.frame(width: 540, height: 480)
        }.padding(16)
    }
}

private struct DesktopView: View {
    @ObservedObject var model: Workspace

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Canopy", systemImage: "leaf.fill").font(.title.bold()).foregroundStyle(.blue)
                Spacer()
                Picker("Display", selection: $model.displayID) {
                    Text("Primary").tag(nil as CGDirectDisplayID?)
                    ForEach(Array(NSScreen.screens.enumerated()), id: \.offset) { index, screen in
                        if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                            Text("\(index+1) · \(screen.localizedName)").tag(Optional(number.uint32Value))
                        }
                    }
                }.frame(width: 240).disabled(model.running)
            }
            TextField("Open Calculator", text: $model.instructions)
                .textFieldStyle(.roundedBorder).controlSize(.large).disabled(model.running)
            if !model.running && !model.plannerVisible {
                VoiceControls { command in
                    if !model.running { model.instructions = command }
                }
            }
            HStack {
                ForEach(["कैलकुलेटर खोलो","Open TextEdit left and Safari right","Create a poster"], id: \.self) { sample in
                    Button(sample) { model.instructions = sample }.controlSize(.small)
                }
            }.disabled(model.running)
            Divider()
            Text("Review steps").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if let plan = model.plan {
                        ForEach(Array(plan.enumerated()), id: \.offset) { index, intent in
                            Text("\(index + 1).  " + intent.summary)
                        }
                    } else {
                        Text("Try Open Calculator, Move Safari left, Play rock paper scissors or पोस्टर बनाओ.")
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 72)
            HStack {
                Button("Local planner…") {
                    model.proposalStatus = ""
                    model.plannerVisible = true
                }.disabled(model.running)
                .sheet(isPresented: $model.plannerVisible) { PlannerSheet(model: model) }
                Button("Run steps") { model.runSteps() }.buttonStyle(.borderedProminent)
                    .disabled(model.running || model.plan == nil)
                Button("Stop") { model.stop() }.disabled(!model.running).keyboardShortcut(.cancelAction)
                Spacer()
                Text(model.outcome).font(.headline)
            }
            ScrollView {
                Text(model.desktopStatus).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.frame(minHeight: 44, maxHeight: 80)
            Text("Use the leaf menu to stop. Window placement needs Accessibility permission.")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(.horizontal, 8)
    }
}

extension Workspace {
    var plan: [Intent]? { try? Commands.parse(instructions, previous: previousApp) }

    func runSteps() {
        guard !running, let steps = plan else { return }
        running = true
        desktopStatus = ""
        outcome = "Running"
        task = Task {
            defer { task = nil; running = false }
            do {
                for step in steps {
                    try Task.checkCancellation()
                    switch step {
                    case .open(let app, let placement):
                        let evidence = try await Desktop.perform(app, placement: placement, display: displayID) { [self] frame in
                            guard !Task.isCancelled else { return }
                            cursor.show(axFrame: frame, label: app.rawValue)
                            defer { cursor.hide() }
                            try? await Task.sleep(for: .milliseconds(420))
                        }
                        previousApp = app
                        desktopStatus += evidence + "\n"
                    case .minimize(let app):
                        let evidence = try await Desktop.minimize(app)
                        previousApp = app
                        desktopStatus += evidence + "\n"
                    case .game, .poster, .browser:
                        NSApp.activate(ignoringOtherApps: true)
                        section = step == .game ? .camera : (step == .browser ? .browser : .poster)
                        desktopStatus += "Opened " + step.summary + "\n"
                    }
                }
                outcome = "Complete"
            } catch {
                outcome = Task.isCancelled ? "Stopped" : "Incomplete"
                desktopStatus += Task.isCancelled ? "Inspect the last window. A pending action may have completed." : error.localizedDescription
            }
        }
    }

    // Opt-in local acceptance check. Opens only named applications and never edits user documents.
    func desktopSmokeTest() async {
        for (phrase, expected) in [("कैलकुलेटर खोलो", MacApp.calculator), ("Open TextEdit", .textEdit)] {
            instructions = phrase
            runSteps()
            await task?.value
            print(phrase, outcome, desktopStatus)
            guard outcome == "Complete", previousApp == expected else { exit(1) }
        }
        if AXIsProcessTrusted() {
            do { try await Desktop.checkTextEditWindow() }
            catch { print("Placement failed", error.localizedDescription); exit(1) }
        } else {
            instructions = "Move it left"
            runSteps()
            await task?.value
            guard outcome == "Incomplete", desktopStatus.contains("Accessibility") else { exit(1) }
            print("Placement correctly blocked without permission")
        }
        for (phrase, expected) in [("Play rock paper scissors",SectionName.camera), ("पोस्टर बनाओ",.poster), ("Open web workspace",.browser)] {
            instructions = phrase
            runSteps()
            await task?.value
            try? await Task.sleep(for: .milliseconds(450))
            guard section == expected else { exit(1) }
            print("Opened", section.rawValue)
        }
        exit(0)
    }
}

private struct PlannerSheet: View {
    @ObservedObject var model: Workspace
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Plan with a local model").font(.title2.bold())
            Text("Only the typed or transcribed request and supported commands go to the selected server. Check the server’s own privacy settings before sharing sensitive text.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Picker("Server", selection: $model.provider) {
                ForEach(LocalProvider.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).disabled(model.running)
            TextField("Installed model name", text: $model.modelName).disabled(model.running)
            TextField("Your request", text: $model.instructions, axis: .vertical).lineLimit(2...5)
                .disabled(model.running)
            Text(model.proposalStatus).font(.caption).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Cancel") {
                    if model.running { model.stop() }
                    model.plannerVisible = false
                }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Propose steps") { model.propose() }
                    .buttonStyle(.borderedProminent).disabled(model.running || model.modelName.isEmpty)
            }
        }.padding(24).frame(width: 450).interactiveDismissDisabled(model.running)
    }
}

extension Workspace {
    func propose() {
        guard !running else { return }
        let original = instructions
        running = true
        proposalStatus = "Waiting for the selected local server…"
        task = Task {
            defer { task = nil; running = false }
            do {
                let proposal = try await LocalPlanner.propose(original, model: modelName, provider: provider)
                try Task.checkCancellation()
                guard plannerVisible, instructions == original else {
                    proposalStatus = "Request changed. Propose again."
                    return
                }
                instructions = proposal
                plannerVisible = false
                outcome = "Review"
                desktopStatus = "Original request · " + original + "\nReview every step before running."
            } catch {
                proposalStatus = Task.isCancelled ? "Cancelled" : error.localizedDescription
                outcome = "Ready"
            }
        }
    }
}
