import AppKit
import CanopyBrainClient
import SwiftUI

@MainActor
private final class AppNotesEditor: ObservableObject {
    @Published var apps: [NSRunningApplication] = []
    @Published var bundle = ""
    @Published var text = ""
    @Published var editing: UUID?
    @Published var message = ""
}

/// Settings > Privacy > Notes about apps. One app, up to five notes.
struct AppNotesSettings: View {
    @ObservedObject var notes: AppNotes
    @ObservedObject var conversations: ConversationStore
    @StateObject private var editor = AppNotesEditor()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            HStack {
                Text(notes.library.map { "Notes about \($0.name)" } ?? "Notes about an app")
                    .font(.canopyTitle).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("Notes are kept in this Mac’s Keychain. You pick which ones to use when you preview a task.")
                .foregroundStyle(.canopyTextSecondary).fixedSize(horizontal: false, vertical: true)
            if conversations.isPrivate {
                MessageCard(message: "Notes aren’t available in private tasks.")
            } else if notes.storageUnavailable {
                MessageCard("Notes couldn’t be opened", message: "macOS didn’t give Canopy the saved notes. Nothing was changed.", tone: .caution)
            } else {
                ScrollView {
                    VStack(spacing: Theme.Space.m) {
                        PreferenceLearningSettings(learning: notes.preferenceLearning, notes: notes,
                                                   conversations: conversations, message: $editor.message,
                                                   editingNote: editor.editing != nil || !editor.text.isEmpty)
                        list
                    }
                }.scrollBounceBehavior(.basedOnSize)
                editorField
            }
            if !editor.message.isEmpty { MessageCard(message: editor.message, tone: .caution) }
        }
        .buttonStyle(.canopySecondary)
        .foregroundStyle(.canopyText)
        .tint(.canopyAccent)
        .padding(Theme.Space.xxl)
        .frame(width: 500, height: 480, alignment: .top)
        .background(.canopyCanvas)
        .onAppear(perform: refreshApps)
        .onChange(of: conversations.isPrivate) { _, _ in
            resetEditor()
            editor.message = ""
        }
    }

    @ViewBuilder private var list: some View {
        if let library = notes.library {
            CardSection {
                ToggleRow("Offer these notes when I preview a task", isOn: Binding(
                    get: { notes.library?.enabled == true },
                    set: { enabled in perform { try notes.setEnabled(enabled) } }
                ))
                ForEach(library.notes) { note in
                    RowDivider()
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                        Text(verbatim: note.text).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: Theme.Space.s)
                        Button("Edit") { editor.editing = note.id; editor.text = note.text }
                        Button("Remove", role: .destructive) {
                            perform {
                                try notes.remove(note.id)
                                if editor.editing == note.id { resetEditor() }
                            }
                        }.buttonStyle(.canopyDanger)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                }
            }
        } else {
            CardSection {
                SettingRow("App", detail: "Open the app first if it isn’t in the list.") {
                    Picker("App", selection: $editor.bundle) {
                        Text("Choose an app").tag("")
                        ForEach(editor.apps, id: \.processIdentifier) { app in
                            if let id = app.bundleIdentifier { Text(verbatim: app.localizedName ?? id).tag(id) }
                        }
                    }.labelsHidden().fixedSize()
                    Button("Look again", action: refreshApps)
                }
            }
        }
    }

    private var editorField: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            TextField("Note", text: $editor.text, prompt: Text("Something Pip should know about this app"), axis: .vertical)
                .lineLimit(2...5).canopyField(isFocused: false)
            HStack {
                Button(editor.editing == nil ? "Add note" : "Save note", action: save)
                    .buttonStyle(.canopyPrimary)
                    .disabled((notes.library == nil && editor.bundle.isEmpty) ||
                              editor.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if editor.editing != nil { Button("Cancel", action: resetEditor) }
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
