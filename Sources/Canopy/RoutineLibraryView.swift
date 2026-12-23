import CanopyBrainClient
import AppKit
import CanopyDesktop
import SwiftUI

@MainActor
final class PromptLibraryModel: ObservableObject {
    private let prompts: RoutineLibrary

    init(prompts: RoutineLibrary = RoutineLibrary(storage: .prompts)) {
        self.prompts = prompts
    }
    @Published var saved = [Routine]()
    @Published var originals = [Routine]()
    @Published var unknownFile: Data?
    @Published var name = ""
    @Published var notice = ""
    @Published var pendingRemoval: Routine?

    func refresh() {
        reloadPrompts()
        do {
            switch try RoutineLibrary().review() {
            case .items(let items): originals = items
            case .original(let data): unknownFile = data
            }
        } catch { notice = error.localizedDescription }
    }

    func save(_ text: String) {
        guard RequestGuard.allows(name), RequestGuard.allows(text) else {
            notice = RequestGuard.refusal
            return
        }
        do {
            try prompts.save(name: name, source: text)
            name = ""
            reloadPrompts()
        } catch { notice = error.localizedDescription }
    }

    func remove(_ item: Routine) {
        do { try prompts.remove(id: item.id); reloadPrompts() }
        catch { notice = error.localizedDescription }
    }

    private func reloadPrompts() {
        do { saved = try prompts.list(); notice = "" }
        catch { notice = error.localizedDescription }
    }

    func export(_ data: Data, filename: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = filename
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url, options: .withoutOverwriting)
            notice = "Exported a copy."
        } catch { notice = error.localizedDescription }
    }
}

struct RoutineLibraryView: View {
    @ObservedObject var draft: GoalDraft
    @StateObject private var model = PromptLibraryModel()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Saved prompts").font(.title2.bold())
            Text("Load text into the goal editor for review. This replaces the current draft without sending it.")
            HStack {
                TextField("Name for current goal", text: $model.name)
                Button("Save on this Mac") {
                    model.save(draft.text)
                }
                .disabled(model.name.trimmingCharacters(in: .whitespaces).isEmpty ||
                          draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if !model.notice.isEmpty { Text(model.notice).textSelection(.enabled) }
            List {
                ForEach(model.saved) { item in
                    HStack {
                        Text(verbatim: item.name)
                        Spacer()
                        Button("Load for review") { load(item.source) }
                        Button("Remove…") { model.pendingRemoval = item }
                    }
                }
                Section("Original routines · Read-only") {
                    if let unknownFile = model.unknownFile {
                        Text("This library has an unsupported format. Export a copy to inspect it.")
                        Button("Export original library…") { model.export(unknownFile, filename: "Canopy routines.json") }
                    } else if model.originals.isEmpty {
                        Text("No original routines available.").foregroundStyle(.secondary)
                    }
                    ForEach(model.originals) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: item.name).bold()
                            Text(verbatim: item.source).font(.callout).textSelection(.enabled)
                            HStack {
                                if let goal = item.reviewGoal {
                                    Button("Load for review") { load(goal) }
                                } else {
                                    Text("Unresolved parameters or unsupported commands. Export to keep the original text.")
                                        .font(.caption)
                                }
                                Spacer()
                                Button("Export text…") { model.export(Data(item.source.utf8), filename: "Canopy routine.txt") }
                            }
                        }.padding(.vertical, 6)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 540, height: 480)
        .onAppear(perform: model.refresh)
        .alert(item: $model.pendingRemoval) { item in
            Alert(title: Text("Remove “\(item.name)”?"),
                  primaryButton: .destructive(Text("Remove")) {
                      model.remove(item)
                  },
                  secondaryButton: .cancel())
        }
    }

    private func load(_ goal: String) {
        draft.load(goal)
        dismiss()
    }
}
