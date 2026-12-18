import CanopyEngine
import CanopyCore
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
            HStack(spacing: 10) {
                WorkspaceMascot(voice: model.mascotVoice, speech: model.speech,
                                isRunning: model.running, taskOutcome: model.outcome,
                                isInspecting: model.mascotInspecting)
                Picker("Workspace", selection: $model.section) {
                    ForEach(SectionName.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).disabled(model.running)
            }
            if model.running && model.section != .desktop && model.section != .notes {
                HStack {
                    Text(model.progress).lineLimit(1)
                    Spacer()
                    Button("Stop") { model.stop() }.keyboardShortcut(.cancelAction)
                }
            }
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
                Text("Canopy").font(.title.bold())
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
            HStack {
                if model.instructions.contains("\n") {
                    Button("Edit multiline workflow…") { model.workflowSource = model.instructions; model.editing = true }
                    Spacer()
                } else {
                    TextField("Open Calculator", text: $model.instructions)
                        .textFieldStyle(.roundedBorder).controlSize(.large)
                    Button("Compose…") { model.workflowSource = model.instructions; model.editing = true }
                }
                Button { model.history = true } label: { Image(systemName: "clock.arrow.circlepath") }
                    .help("Recent run timings")
                    .accessibilityLabel("Recent run timings")
            }.disabled(model.running)
                .sheet(isPresented: $model.editing) { WorkflowEditor(model: model) }
                .sheet(isPresented: $model.history) { RunDetails(model: model) }
            if !model.running && !model.plannerVisible && !model.editing {
                VoiceControls(onActivityChange: { activity in
                    model.mascotVoice = switch activity {
                    case .idle: .idle
                    case .preparing: .preparing
                    case .listening: .listening
                    case .transcribing: .transcribing
                    case .readyForReview: .readyForReview
                    case .blocked: .blocked
                    case .cancelled: .cancelled
                    }
                }) { command in
                    if !model.running { model.instructions = command }
                }
            }
            HStack {
                Menu("Workflows") {
                    ForEach(["Find trains from Bengaluru to Mysore then save result to TextEdit",
                             "Weather in Bengaluru", "Bengaluru airport route from Indiranagar",
                             "Search YouTube for Build What Moves India finale", "Draft in TextEdit: नमस्ते",
                             "Search Finder for Canopy", "Scroll down in Preview", "Press Back in Safari"], id: \.self) { command in
                        Button(command) { model.instructions = command }
                    }
                }.fixedSize()
                ForEach(["कैलकुलेटर खोलो","Create a poster"], id: \.self) { sample in
                    Button(sample) { model.instructions = sample }.controlSize(.small)
                }
            }.disabled(model.running)
            Divider()
            HStack {
                Text("Review steps").font(.headline)
                Spacer()
                Menu("Guide") {
                    Text("Bring the reviewed app forward and choose Guide from the leaf menu.")
                    Toggle("Speak guidance", isOn: $model.spokenGuide)
                    Toggle("Use Hindi voice", isOn: $model.hindiGuide)
                        .disabled(!model.spokenGuide)
                }.fixedSize().disabled(model.running)
                Button("Check steps…") { model.checking = true }
                    .disabled(model.running || model.plan == nil)
                    .sheet(isPresented: $model.checking) { PreflightView(steps: model.plan ?? [], display: model.displayID) }
                if model.localExcerpt != nil {
                    Button("Document text") { model.showExcerpt = true }
                        .disabled(model.running)
                        .sheet(isPresented: $model.showExcerpt) { DocumentExcerpt(model: model) }
                }
            }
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
    var plan: [Intent]? { try? WorkflowPlan.parse(instructions, previous: previousApp) }

    func runSteps() {
        guard !running, let steps = plan else { return }
        running = true
        desktopStatus = ""
        localExcerpt = nil
        outcome = "Running"
        task = Task {
            defer { task = nil; running = false; mascotInspecting = false }
            var goals = [AutonomousGoal]()
            for step in steps {
                goals.append(AutonomousGoal(step, workspace: self, prior: goals.last))
            }
            let run = await ExecutionEngine().execute(goals) { [self] event in
                progress = event.detail
                let index = event.index - 1
                if steps.indices.contains(index) {
                    // Use the reviewed action kind for this engine event, not
                    // the request, status message or contents being inspected.
                    switch steps[index] {
                    case .inspect, .read: mascotInspecting = true
                    default: mascotInspecting = false
                    }
                }
                switch event.phase {
                case .verified, .uncertain, .blocked, .stopped:
                    desktopStatus += event.detail + "\n"
                default: break
                }
            }
            let receipt = RunReceipt(run)
            record(receipt)
            outcome = run.complete ? "Complete" : (Task.isCancelled ? "Stopped" : "Incomplete")
            desktopStatus += "Verified \(run.events.filter { $0.phase == .verified }.count)/\(steps.count) · \(run.actions) action\(run.actions == 1 ? "" : "s") · \(run.observations) observations"
            desktopStatus += "\n" + receipt.summary
        }
    }

    func engineSmokeTest() async {
        instructions = "Open Calculator then open Calculator"
        runSteps()
        await task?.value
        print(outcome, desktopStatus)
        guard outcome == "Complete", desktopStatus.contains("already active") else { exit(1) }
        instructions = "Find trains from Bengaluru to Mysore then save result to TextEdit"
        runSteps()
        for _ in 0..<100 where progress != "Reading matching page values…" && running {
            try? await Task.sleep(for: .milliseconds(15))
        }
        guard running, section == .browser else { exit(1) }
        stop()
        await task?.value
        print(outcome, desktopStatus)
        guard outcome == "Stopped", previousApp == .calculator, desktopStatus.contains("Verified 0/2"),
              !desktopStatus.contains("Draft-") else { exit(1) }
        runSteps()
        await task?.value
        print(outcome, desktopStatus)
        guard outcome == "Complete", previousApp == .textEdit, desktopStatus.contains("ixigo.com"),
              desktopStatus.contains("Draft-"), desktopStatus.contains("Verified 2/2") else { exit(1) }
        exit(0)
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
