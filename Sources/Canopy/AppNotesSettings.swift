import AppKit
import CanopyBrainClient
import SwiftUI

@MainActor
private final class AppNotesSettingsEditor: ObservableObject {
    @Published var apps: [NSRunningApplication] = []
    @Published var bundle = ""
    @Published var text = ""
    @Published var editing: UUID?
    @Published var message = ""
    @Published var confirmClear = false
}

struct AppNotesSettings: View {
    @ObservedObject var notes: AppNotes
    @ObservedObject var conversations: ConversationStore
    @StateObject private var editor = AppNotesSettingsEditor()

    var body: some View {
        Section("App Notes") {
            if conversations.isPrivate {
                Text("App notes are unavailable in private mode.")
            } else {
                DisclosureGroup("Manage notes for one app") {
                    Text("Notes are stored in this Mac’s Keychain. You can opt in to selecting notes for a Dry Run preview from the assistant panel.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let library = notes.library {
                        Text(verbatim: "\(library.name) (\(library.bundle))")
                        Toggle("Allow selection in Dry Run previews", isOn: Binding(
                            get: { notes.library?.enabled == true },
                            set: { enabled in perform { try notes.setEnabled(enabled) } }
                        ))
                        ForEach(library.notes) { note in
                            VStack(alignment: .leading) {
                                Text(verbatim: note.text)
                                HStack {
                                    Button("Edit") { editor.editing = note.id; editor.text = note.text }
                                    Button("Remove", role: .destructive) {
                                        perform {
                                            try notes.remove(note.id)
                                            if editor.editing == note.id { resetEditor() }
                                        }
                                    }
                                }
                            }
                        }
                    } else if !notes.storageUnavailable {
                        Picker("Running app", selection: $editor.bundle) {
                            Text("Choose an app").tag("")
                            ForEach(editor.apps, id: \.processIdentifier) { app in
                                if let id = app.bundleIdentifier {
                                    Text(verbatim: "\(app.localizedName ?? id) (\(id))").tag(id)
                                }
                            }
                        }
                        Button("Refresh running apps", action: refreshApps)
                    }
                    if !notes.storageUnavailable {
                        TextField("App note", text: $editor.text, axis: .vertical).lineLimit(2...5)
                        HStack {
                            Button(editor.editing == nil ? "Add Note" : "Save Edit", action: save)
                                .disabled((notes.library == nil && editor.bundle.isEmpty) ||
                                          editor.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            if editor.editing != nil { Button("Cancel Edit", action: resetEditor) }
                        }
                    }
                    if notes.library != nil || notes.storageUnavailable {
                        Button("Clear App Notes…", role: .destructive) { editor.confirmClear = true }
                    }
                    if notes.storageUnavailable { Text("App notes storage is unavailable.") }
                    if !editor.message.isEmpty { Text(verbatim: editor.message) }
                }
            }
        }
        .onAppear(perform: refreshApps)
        .onChange(of: conversations.isPrivate) { _, _ in
            resetEditor()
            editor.confirmClear = false
            editor.message = ""
        }
        .confirmationDialog("Clear all app notes from this Mac?", isPresented: $editor.confirmClear, titleVisibility: .visible) {
            Button("Clear App Notes", role: .destructive) {
                guard !conversations.isPrivate else { return }
                perform { try notes.clear(); resetEditor(); editor.bundle = "" }
            }
        }
    }

    private func refreshApps() {
        let candidates = NSWorkspace.shared.runningApplications.filter { app in
            guard app.activationPolicy == .regular, !app.isTerminated, let id = app.bundleIdentifier else { return false }
            return DesktopTarget(pid: app.processIdentifier, bundle: id, window: nil) != nil
        }
        editor.apps = candidates.filter { app in
            candidates.filter { $0.bundleIdentifier == app.bundleIdentifier }.count == 1
        }.sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
        if !editor.apps.contains(where: { $0.bundleIdentifier == editor.bundle }) { editor.bundle = "" }
    }

    private func save() {
        let id = notes.library?.bundle ?? editor.bundle
        let name = notes.library?.name ?? editor.apps.first(where: { $0.bundleIdentifier == id })?.localizedName ?? id
        perform {
            try notes.save(editor.text, id: editor.editing, bundle: id, name: name)
            resetEditor()
        }
    }

    private func perform(_ operation: () throws -> Void) {
        guard !conversations.isPrivate else { return }
        do { try operation(); editor.message = "" }
        catch { editor.message = error.localizedDescription }
    }

    private func resetEditor() {
        editor.text = ""
        editor.editing = nil
    }
}
