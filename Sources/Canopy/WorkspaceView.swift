import SwiftUI
import CanopyDesktop
import CanopySpeech
import CanopyCamera
import CanopyPoster
import ApplicationServices

enum SectionName: String, CaseIterable {
    case desktop = "Desktop", camera = "Hand game", poster = "Poster", notes = "Field Notes"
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
                Text("DESKTOP   /   ALPHA").font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            TextField("Open Calculator", text: $model.instructions)
                .textFieldStyle(.roundedBorder).controlSize(.large).disabled(model.running)
            VoiceControls { command in
                if !model.running { model.instructions = command }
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
                        let evidence = try await Desktop.perform(app, placement: placement)
                        previousApp = app
                        desktopStatus += evidence + "\n"
                    case .game, .poster:
                        NSApp.activate(ignoringOtherApps: true)
                        section = step == .game ? .camera : .poster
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
        for (phrase, expected) in [("Play rock paper scissors",SectionName.camera), ("पोस्टर बनाओ",.poster)] {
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
