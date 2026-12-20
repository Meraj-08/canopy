import SwiftUI

private enum ConversationPeriod: String, CaseIterable {
    case today = "Today"
    case yesterday = "Yesterday"
    case week = "Previous 7 days"
    case older = "Older"

    init(date: Date, now: Date, calendar: Calendar) {
        if calendar.isDate(date, inSameDayAs: now) { self = .today }
        else if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
                calendar.isDate(date, inSameDayAs: yesterday) { self = .yesterday }
        else if let week = calendar.date(byAdding: .day, value: -7, to: calendar.startOfDay(for: now)),
                date >= week { self = .week }
        else { self = .older }
    }
}

@MainActor
private final class SidebarEditor: ObservableObject {
    @Published var query = ""
    @Published var renameID: UUID?
    @Published var renameText = ""
    @Published var confirmsRename = false
    @Published var deletion: Conversation?
}

struct WorkspaceSidebar: View {
    @ObservedObject var store: ConversationStore
    let locked: Bool
    let hasDraft: Bool
    let newChat: () -> Void
    let selectChat: (UUID) -> Void
    let showHistory: () -> Void
    let changePrivacy: () -> Void
    @StateObject private var editor = SidebarEditor()

    private var matches: [Conversation] {
        store.search(editor.query).sorted { $0.updatedAt > $1.updatedAt }
    }

    var body: some View {
        VStack(spacing: 13) {
            HStack(spacing: 7) {
                CanopyHUDCloud(activity: .idle)
                    .scaleEffect(0.42)
                    .frame(width: 31, height: 24)
                Text("Canopy").font(.system(size: 15, weight: .semibold))
                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(height: 35)
            Button(action: newChat) {
                HStack {
                    Label("New Chat", systemImage: "square.and.pencil")
                    Spacer()
                    Text("⌘N").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                }
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut("n", modifiers: .command)
            .disabled(locked)
            .padding(.horizontal, 13)
            if store.isPrivate {
                Label("Private conversations", systemImage: "lock")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
            }
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search conversations", text: $editor.query)
                    .textFieldStyle(.plain)
                    .accessibilityLabel("Search conversations")
                if !editor.query.isEmpty {
                    Button {
                        editor.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .font(.callout)
            .padding(8)
            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 13)
            list
            VStack(spacing: 3) {
                Divider().padding(.bottom, 3)
                footerButton("Task history", icon: "clock", action: showHistory)
                footerButton(store.isPrivate ? "Leave private mode" : "Private mode",
                             icon: store.isPrivate ? "lock.open" : "lock", action: changePrivacy)
                    .disabled(locked)
            }
            .padding(.horizontal, 13)
        }
        .padding(.vertical, 10)
        .background(.regularMaterial)
        .alert("Rename conversation", isPresented: $editor.confirmsRename) {
            TextField("Title", text: $editor.renameText)
            Button("Rename") {
                if let id = editor.renameID, !locked { store.rename(id, to: editor.renameText) }
            }
            .disabled(editor.renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
        .alert(item: $editor.deletion) { chat in
            let clearsDraft = chat.id == store.selectedID && hasDraft
            return Alert(title: Text("Delete conversation?"),
                  message: clearsDraft
                      ? Text("“\(chat.title)” and its unsent draft will be discarded.")
                      : Text(verbatim: chat.title),
                  primaryButton: .destructive(Text("Delete")) { if !locked { store.delete(chat.id) } },
                  secondaryButton: .cancel())
        }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 3) {
                let grouped = Dictionary(grouping: matches) { ConversationPeriod(date: $0.updatedAt, now: .now, calendar: .current) }
                if matches.isEmpty {
                    Text(editor.query.isEmpty ? "No conversations yet" : "No matching conversations")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.top, 10)
                }
                ForEach(ConversationPeriod.allCases, id: \.self) { period in
                    if let chats = grouped[period] {
                        Text(period.rawValue)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)
                            .padding(.leading, 8)
                            .padding(.top, 10)
                            .padding(.bottom, 4)
                        ForEach(chats) { row($0) }
                    }
                }
            }
            .padding(.horizontal, 13)
        }
    }

    private func row(_ chat: Conversation) -> some View {
        let selected = chat.id == store.selectedID
        return Button {
            selectChat(chat.id)
        } label: {
            HStack(spacing: 7) {
                Text(verbatim: chat.title).lineLimit(1)
                Spacer(minLength: 0)
                if chat.entries.contains(where: { $0.status == .running }) {
                    Image(systemName: "circle.dotted").foregroundStyle(.tint)
                        .accessibilityLabel("Active task")
                }
            }
            .font(.callout.weight(selected ? .semibold : .regular))
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(Color.accentColor.opacity(selected ? 0.16 : 0), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(locked)
        .contextMenu {
            Button("Rename…") {
                editor.renameID = chat.id
                editor.renameText = chat.title
                editor.confirmsRename = true
            }.disabled(locked)
            Button("Delete…", role: .destructive) { editor.deletion = chat }.disabled(locked)
        }
    }

    private func footerButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 7)
                .frame(height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
