import SwiftUI
import CanopyDesktop
import CanopyEngine

struct WorkflowEditor: View {
    @ObservedObject var model: Workspace
    @Environment(\.dismiss) private var dismiss

    @StateObject private var editor = RoutineEditor()

    private func resolved() throws -> String {
        guard model.workflowSource.contains(RoutineTemplate.token) else { return model.workflowSource }
        return try RoutineTemplate.expand(model.workflowSource, value: editor.value)
    }

    private var compiled: Result<[Intent], Error> {
        Result { try WorkflowPlan.parse(resolved(), previous: model.previousApp) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Build a workflow", systemImage: "list.number").font(.title2.bold())
                Spacer()
                Menu("Examples") {
                    Button("Create a bilingual PDF") {
                        model.workflowSource = "Draft in TextEdit: नमस्ते · Hello\nSave result as PDF\nInspect Preview"
                    }
                    Button("Save a train lookup as PDF") {
                        model.workflowSource = "Find trains from Bengaluru to Mysore\nSave result as PDF\nInspect Preview"
                    }
                    Button("Read the front TextEdit document") {
                        model.workflowSource = "Open TextEdit\nRead TextEdit"
                    }
                    Button("Reusable draft") { model.workflowSource = "Draft in TextEdit: {{input}}\nInspect TextEdit" }
                    Button("Inspect Calculator") { model.workflowSource = "Open Calculator\nInspect it" }
                    Button("Save a train lookup") {
                        model.workflowSource = "Find trains from Bengaluru to Mysore\nSave result to TextEdit\nInspect TextEdit"
                    }
                    Button("हिंदी में ड्राफ़्ट") {
                        model.workflowSource = "कैलकुलेटर खोलो\nटेक्स्ट एडिट में लिखो नमस्ते\nटेक्स्ट एडिट की विंडो देखो"
                    }
                }.fixedSize()
            }
            Text("One command per line. Check all steps before running. A line after a draft starts a new command.")
                .foregroundStyle(.secondary)
            TextEditor(text: $model.workflowSource)
                .font(.system(.body, design: .monospaced))
                .autocorrectionDisabled()
                .frame(height: 100)
                .padding(6)
                .background(.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.secondary.opacity(0.35)))
                .accessibilityLabel("Workflow commands")
            RoutineControls(model: model, editor: editor)
            switch compiled {
            case .failure(let error):
                VStack(alignment: .leading, spacing: 8) {
                    Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    if let source = try? resolved(), !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("Use as goal returns this request to the agent field for review. Nothing is sent yet.")
                            .font(.callout)
                    }
                }.frame(height: 110, alignment: .top)
            case .success(let steps):
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                            HStack(alignment: .top) {
                                Text(String(index + 1)).bold().foregroundStyle(.blue)
                                Text(step.summary).textSelection(.enabled)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 110)
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button((try? compiled.get()) == nil ? "Use as goal" : "Use workflow") {
                    guard let source = try? resolved() else { return }
                    model.instructions = source
                    model.outcome = "Review"
                    dismiss()
                }.buttonStyle(.borderedProminent)
                    .disabled((try? resolved().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) ?? true)
            }
        }.padding(22).frame(width: 510)
    }
}

struct RunDetails: View {
    @ObservedObject var model: Workspace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recent runs").font(.title2.bold())
            Text("Up to 20 recent runs. Receipts contain timings, outcomes and action counts without the command or page text.")
                .foregroundStyle(.secondary)
            RunHistoryControls(model: model)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(model.displayedReceipts, id: \.id) { receipt in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(receipt.phase.rawValue.capitalized).bold()
                                Spacer()
                                Text("\(receipt.actions) actions · \(receipt.observations) observations")
                            }
                            Text(receipt.summary).font(.caption)
                            if let issue = receipt.issue {
                                Text("Diagnostic · " + issue.rawValue).font(.caption).foregroundStyle(.secondary)
                            }
                            Grid(alignment: .leading, horizontalSpacing: 16) {
                                GridRow {
                                    Text("Step")
                                    Text("Status")
                                    Text("Actions")
                                    Text("Waiting")
                                    Text("Total")
                                }.foregroundStyle(.secondary)
                                ForEach(receipt.goals, id: \.index) { goal in
                                    GridRow {
                                        Text("\(goal.index)")
                                        Text(goal.phase.rawValue)
                                        Text("\(goal.actions)")
                                        Text("\(goal.waitingMS) ms")
                                        Text("\(goal.durationMS) ms")
                                    }
                                }
                            }.monospacedDigit()
                        }
                        Divider()
                    }
                }.padding(.trailing, 8)
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 515, height: 475)
    }
}
