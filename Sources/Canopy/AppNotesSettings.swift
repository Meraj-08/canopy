import AppKit
import CanopyBrainClient
import SwiftUI

struct AppNotesSettings: View {
    @ObservedObject var notes: AppNotes
    @ObservedObject var conversations: ConversationStore
    @State private var apps: [NSRunningApplication] = []
    @State private var bundle = ""
    @State private var text = ""
    @State private var editing: UUID?
    @State private var message = ""
    @State private var confirmClear = false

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
                                    Button("Edit") { editing = note.id; text = note.text }
                                    Button("Remove", role: .destructive) {
                                        perform {
                                            try notes.remove(note.id)
                                            if editing == note.id { resetEditor() }
                                        }
                                    }
                                }
                            }
                        }
                    } else if !notes.storageUnavailable {
                        Picker("Running app", selection: $bundle) {
                            Text("Choose an app").tag("")
                            ForEach(apps, id: \.processIdentifier) { app in
                                if let id = app.bundleIdentifier {
                                    Text(verbatim: "\(app.localizedName ?? id) (\(id))").tag(id)
                                }
                            }
                        }
                        Button("Refresh running apps", action: refreshApps)
                    }
                    if !notes.storageUnavailable {
                        TextField("App note", text: $text, axis: .vertical).lineLimit(2...5)
                        HStack {
                            Button(editing == nil ? "Add Note" : "Save Edit", action: save)
                                .disabled((notes.library == nil && bundle.isEmpty) ||
                                          text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            if editing != nil { Button("Cancel Edit", action: resetEditor) }
                        }
                    }
                    if notes.library != nil || notes.storageUnavailable {
                        Button("Clear App Notes…", role: .destructive) { confirmClear = true }
                    }
                    if notes.storageUnavailable { Text("App notes storage is unavailable.") }
                    if !message.isEmpty { Text(verbatim: message) }
                }
            }
        }
        .onAppear(perform: refreshApps)
        .onChange(of: conversations.isPrivate) { _, _ in
            resetEditor()
            confirmClear = false
            message = ""
        }
        .confirmationDialog("Clear all app notes from this Mac?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear App Notes", role: .destructive) {
                guard !conversations.isPrivate else { return }
                perform { try notes.clear(); resetEditor(); bundle = "" }
            }
        }
    }

    private func refreshApps() {
        let candidates = NSWorkspace.shared.runningApplications.filter { app in
            guard app.activationPolicy == .regular, !app.isTerminated, let id = app.bundleIdentifier else { return false }
            return DesktopTarget(pid: app.processIdentifier, bundle: id, window: nil) != nil
        }
        apps = candidates.filter { app in
            candidates.filter { $0.bundleIdentifier == app.bundleIdentifier }.count == 1
        }.sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
        if !apps.contains(where: { $0.bundleIdentifier == bundle }) { bundle = "" }
    }

    private func save() {
        let id = notes.library?.bundle ?? bundle
        let name = notes.library?.name ?? apps.first(where: { $0.bundleIdentifier == id })?.localizedName ?? id
        perform {
            try notes.save(text, id: editing, bundle: id, name: name)
            resetEditor()
        }
    }

    private func perform(_ operation: () throws -> Void) {
        guard !conversations.isPrivate else { return }
        do { try operation(); message = "" }
        catch { message = error.localizedDescription }
    }

    private func resetEditor() {
        text = ""
        editing = nil
    }
}
