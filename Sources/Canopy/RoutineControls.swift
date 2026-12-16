import SwiftUI
import CanopyDesktop

@MainActor
final class RoutineEditor: ObservableObject {
    private let library = RoutineLibrary()
    @Published var routines: [Routine] = []
    @Published var name = ""
    @Published var value = ""
    @Published var notice = ""
    @Published var pendingRemoval: Routine?

    func reload() {
        do { routines = try library.list() }
        catch { routines = []; notice = error.localizedDescription }
    }

    func save(_ source: String) {
        do {
            let saved = try library.save(name: name, source: source)
            notice = "Saved “" + saved.name + "” on this Mac."
            name = ""
            reload()
        } catch { notice = error.localizedDescription }
    }

    func remove(_ routine: Routine) {
        do {
            try library.remove(id: routine.id)
            notice = "Removed “" + routine.name + "”."
            reload()
        } catch { notice = error.localizedDescription }
    }
}

struct RoutineControls: View {
    @ObservedObject var model: Workspace
    @ObservedObject var editor: RoutineEditor

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Menu("Saved (\(editor.routines.count))") {
                    ForEach(editor.routines) { item in
                        Button(item.name) {
                            model.workflowSource = item.source
                            editor.notice = ""
                            editor.name = ""
                            editor.value = ""
                        }
                    }
                    Divider()
                    Menu("Remove…") {
                        ForEach(editor.routines) { item in
                            Button(item.name) { editor.pendingRemoval = item }
                        }
                    }
                }.fixedSize().disabled(editor.routines.isEmpty)
                TextField("New routine name", text: $editor.name)
                Button("Save locally") { editor.save(model.workflowSource) }
                    .disabled(editor.name.trimmingCharacters(in: .whitespaces).isEmpty ||
                              (try? WorkflowPlan.parse(model.workflowSource)) == nil)
            }
            Text("Saves command text on this Mac. Use {{input}} in a draft or search to supply a value each time.")
                .font(.caption).foregroundStyle(.secondary)
            if !editor.notice.isEmpty { Text(editor.notice).font(.caption).textSelection(.enabled) }
            if model.workflowSource.contains(RoutineTemplate.token) {
                TextField("Value for {{input}}", text: $editor.value).textFieldStyle(.roundedBorder)
            }
        }
        .onAppear { editor.reload() }
        .alert(item: $editor.pendingRemoval) { item in
            Alert(title: Text("Remove “" + item.name + "”?"),
                  message: Text("Files created by this workflow will stay on your Mac."),
                  primaryButton: .destructive(Text("Remove")) { editor.remove(item) },
                  secondaryButton: .cancel())
        }
    }
}
