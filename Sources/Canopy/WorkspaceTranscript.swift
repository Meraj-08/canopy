import SwiftUI

@MainActor
private final class TranscriptPosition: ObservableObject {
    @Published var atEnd = true
    @Published var viewportHeight: CGFloat = 0
}

private struct TranscriptEndVisible: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

struct WorkspaceTranscript: View {
    @ObservedObject var session: LiveSessionController
    let conversation: Conversation?
    let scrollRequest: UUID
    let scrollEntry: UUID?
    let stageDraft: (String) -> Void
    let reuse: (UUID, Bool, Bool) -> Void
    let openDiagnostics: () -> Void

    @StateObject private var position = TranscriptPosition()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var entries: [ConversationEntry] { conversation?.entries ?? [] }
    private var end: String { "canopy-workspace-end" }

    var body: some View {
        if entries.isEmpty {
            ScrollView {
                emptyState
                    .frame(maxWidth: 620)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 20)
            }
            .defaultScrollAnchor(.center)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 29) {
                        ForEach(entries) { entry in
                            WorkspaceTurn(entry: entry, reuse: reuse, openDiagnostics: openDiagnostics,
                                          canReuse: !session.isRunning && !session.liveEnabled,
                                          liveActivity: entry.id == session.activeEntryID && session.isRunning ? activity : nil,
                                          liveStatus: entry.id == session.activeEntryID && session.isRunning ? session.statusLine : nil,
                                          liveTarget: entry.id == session.activeEntryID && session.isRunning ? session.targetBundle : nil)
                                .id(entry.id)
                        }
                        Color.clear.frame(height: 1).id(end).background {
                            GeometryReader { geometry in
                                let bottom = geometry.frame(in: .named("workspace-transcript")).maxY
                                Color.clear.preference(key: TranscriptEndVisible.self, value: bottom <= position.viewportHeight + 24)
                            }
                        }
                    }
                    .padding(.horizontal, 23)
                    .padding(.top, 27)
                    .padding(.bottom, 9)
                    .frame(maxWidth: 680)
                    .frame(maxWidth: .infinity)
                }
                .coordinateSpace(name: "workspace-transcript")
                .background {
                    GeometryReader { geometry in
                        Color.clear
                            .onAppear { position.viewportHeight = geometry.size.height }
                            .onChange(of: geometry.size.height) { _, height in position.viewportHeight = height }
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !position.atEnd {
                        Button {
                            jump(proxy, to: entries.last(where: { $0.status == .running })?.id)
                        } label: {
                            Label("Jump to latest", systemImage: "arrow.down.circle")
                        }
                        .buttonStyle(.bordered)
                        .padding(.trailing, 19)
                        .padding(.bottom, 8)
                    }
                }
                .onPreferenceChange(TranscriptEndVisible.self) { position.atEnd = $0 }
                .onAppear { jump(proxy, to: scrollEntry) }
                .onChange(of: conversation?.id) { _, _ in jump(proxy, to: scrollEntry) }
                .onChange(of: scrollRequest) { _, _ in jump(proxy, to: scrollEntry) }
                .onChange(of: entries.last?.updatedAt) { _, _ in
                    if position.atEnd { proxy.scrollTo(end, anchor: .bottom) }
                }
            }
        }
    }

    private var activity: HUDActivity {
        HUDActivity.resolve(companion: session.companion, running: session.isRunning,
                            liveMic: session.micEnabled && session.isLiveStreaming,
                            sharing: session.screenCaptureEnabled, reduceMotion: reduceMotion)
    }

    private var emptyState: some View {
        VStack(spacing: 15) {
            CanopyHUDCloud(activity: .idle)
                .scaleEffect(1.25)
                .frame(width: 88, height: 68)
            VStack(spacing: 7) {
                Text("What would you like to do?")
                    .font(.system(size: 31, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("Give Canopy a goal for the app you’re working in.")
                    .font(.system(size: 14))
                    .foregroundStyle(.primary.opacity(0.78))
                    .multilineTextAlignment(.center)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 9) {
                    starter("Preview a scroll", goal: "Scroll down", icon: "arrow.down")
                    starter("Open Calculator", goal: "Open Calculator", icon: "calculator")
                    starter("Try Hindi", goal: "कैलकुलेटर खोलो", icon: "text.bubble")
                }.fixedSize(horizontal: true, vertical: false)
                VStack(spacing: 8) {
                    starter("Preview a scroll", goal: "Scroll down", icon: "arrow.down")
                    starter("Open Calculator", goal: "Open Calculator", icon: "calculator")
                    starter("Try Hindi", goal: "कैलकुलेटर खोलो", icon: "text.bubble")
                }
            }
            .padding(.top, 8)
            .disabled(session.isRunning || session.liveEnabled)
        }
        .padding(.vertical, 40)
    }

    private func starter(_ title: String, goal: String, icon: String) -> some View {
        Button { stageDraft(goal) } label: {
            Label(title, systemImage: icon)
                .font(.callout.weight(.medium))
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(.primary.opacity(0.05), in: Capsule())
                .overlay { Capsule().strokeBorder(.primary.opacity(0.10)).allowsHitTesting(false) }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Fill the composer for review")
    }

    private func jump(_ proxy: ScrollViewProxy, to id: UUID?) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.24)) {
            if let id { proxy.scrollTo(id, anchor: .top) } else { proxy.scrollTo(end, anchor: .bottom) }
        }
    }
}

private struct WorkspaceTurn: View {
    let entry: ConversationEntry
    let reuse: (UUID, Bool, Bool) -> Void
    let openDiagnostics: () -> Void
    let canReuse: Bool
    let liveActivity: HUDActivity?
    let liveStatus: String?
    let liveTarget: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Spacer(minLength: 24)
                Text(verbatim: entry.goal)
                    .font(.system(size: 14))
                    .textSelection(.enabled)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 10)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 17))
                    .frame(maxWidth: 468, alignment: .trailing)
                    .accessibilityLabel("You")
                    .accessibilityValue(entry.goal)
            }
            HStack(alignment: .top, spacing: 10) {
                CanopyHUDCloud(activity: liveActivity ?? (entry.reply == nil ? .idle : .reply))
                    .scaleEffect(0.49)
                    .frame(width: 37, height: 30)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Canopy").font(.subheadline.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    if let reply = entry.reply, !reply.isEmpty {
                        Text(verbatim: reply)
                            .font(.system(size: 15))
                            .lineSpacing(3)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let liveActivity, let liveStatus, !liveStatus.isEmpty, liveStatus != entry.reply {
                        Label(liveStatus, systemImage: liveActivity.label.icon)
                            .font(.callout)
                            .foregroundStyle(liveActivity == .waiting ? Color.orange : Color.primary.opacity(0.8))
                            .accessibilityAddTraits(.updatesFrequently)
                    }
                    WorkspaceReceipt(entry: entry, liveTarget: liveTarget)
                    if canReuse && entry.status != .running {
                        Menu("Follow up…") {
                            Button("Include previous goal") { reuse(entry.id, false, true) }
                            if entry.reply?.isEmpty == false {
                                Button("Include goal and written reply") { reuse(entry.id, true, true) }
                            }
                            Button("Edit previous goal") { reuse(entry.id, false, false) }
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .controlSize(.small)
                    }
                    if [.failed, .refused, .blocked, .interrupted, .stopped, .uncertain].contains(entry.status) || entry.hasUncertainEffect {
                        Button("Open diagnostics…", action: openDiagnostics)
                            .buttonStyle(.link)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private struct WorkspaceReceipt: View {
    let entry: ConversationEntry
    var liveTarget: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { metadata }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 5) { metadata }
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(.primary.opacity(0.78))
            if entry.hasUncertainEffect {
                Label("An action may have changed the target. Inspect it before retrying.", systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            ForEach(entry.steps, id: \.id) { step in
                VStack(alignment: .leading, spacing: 3) {
                    Label(step.verification.workspaceLabel, systemImage: step.verification.workspaceIcon)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(step.verification == .uncertain ? Color.orange : Color.primary.opacity(0.8))
                    Text(verbatim: step.displaySummary).font(.callout).textSelection(.enabled)
                }
            }
            if let receiptID = entry.receiptID {
                Text("Receipt \(receiptID)").font(.callout.monospaced()).foregroundStyle(.primary.opacity(0.78))
                    .textSelection(.enabled)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private var metadata: some View {
        Label(entry.workspaceStatus, systemImage: entry.workspaceIcon)
        Label(entry.workspaceMode, systemImage: "slider.horizontal.3")
        if let target = liveTarget ?? entry.target, !target.isEmpty {
            Label(ConversationEntry.targetName(target), systemImage: "macwindow").help(target)
        }
    }
}

struct WorkspaceTaskHistory: View {
    @ObservedObject var store: ConversationStore
    let navigationLocked: Bool
    let stop: (() -> Void)?
    let openChat: (UUID, UUID) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Task history").font(.title2.bold())
                Spacer()
                if let stop { Button("Stop", role: .destructive, action: stop) }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if store.conversations.allSatisfy({ $0.entries.isEmpty }) {
                ContentUnavailableView("No tasks yet", systemImage: "clock",
                                       description: Text("Completed and interrupted tasks will appear here."))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 15) {
                        ForEach(store.conversations.sorted { $0.updatedAt > $1.updatedAt }) { chat in
                            ForEach(chat.entries.sorted { $0.createdAt > $1.createdAt }) { entry in
                                VStack(alignment: .leading, spacing: 7) {
                                    HStack {
                                        Text(verbatim: chat.title).font(.callout).foregroundStyle(.primary.opacity(0.78))
                                        Spacer()
                                        Text(entry.createdAt, format: .dateTime.month().day().hour().minute())
                                            .font(.callout).foregroundStyle(.primary.opacity(0.78))
                                    }
                                    Text(verbatim: entry.goal).font(.headline).textSelection(.enabled)
                                    WorkspaceReceipt(entry: entry)
                                    Button("Open conversation") { openChat(chat.id, entry.id) }
                                        .buttonStyle(.link).disabled(navigationLocked)
                                }
                                Divider()
                            }
                        }
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 580, height: 505)
    }
}
