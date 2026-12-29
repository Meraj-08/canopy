import SwiftUI

@MainActor
private final class TranscriptPosition: ObservableObject {
    @Published var atEnd = true
    @Published var viewportHeight: CGFloat = 0
    var pendingSource: UUID?
}

private struct TranscriptEndVisible: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

struct WorkspaceTranscript: View {
    @ObservedObject var session: LiveSessionController
    @ObservedObject var store: ConversationStore
    let scrollRequest: UUID
    let scrollEntry: UUID?
    let stageDraft: (String) -> Void
    let reuse: (UUID, Bool, Bool) -> Void
    let openDiagnostics: () -> Void

    @StateObject private var position = TranscriptPosition()
    @StateObject private var summaryPresentation = ConversationSummaryPresentation()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var end: String { "canopy-workspace-end" }
    private var earlierTurns: String { "canopy-workspace-earlier-turns" }

    private var stopAction: (() -> Void)? {
        guard session.isRunning || session.liveEnabled else { return nil }
        return {
            session.emergencyStop(
                reason: "Stopped",
                stopTiming: .init(inputMs: ResponseTiming.currentUserInputEventMs(), surface: .workspace)
            )
        }
    }

    private var reviewAction: (() -> Void)? {
        guard session.pendingApproval != nil else { return nil }
        return { session.bringPendingReviewForward() }
    }

    var body: some View {
        let allEntries = store.selectedConversation?.entries ?? []
        let summary = summaryPresentation.current(for: store)
        let visibleEntries = summaryPresentation.showsEarlierTurns ? allEntries : Array(allEntries.dropFirst(summary?.compactedCount ?? 0))
        if visibleEntries.isEmpty {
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
                    LazyVStack(alignment: .leading, spacing: 15) {
                        if let summary {
                            WorkspaceConversationSummary(summary: summary, expanded: summaryPresentation.showsEarlierTurns) { source in
                                guard let current = summaryPresentation.revalidate(for: store),
                                      current.conversationID == summary.conversationID,
                                      current.sections.contains(where: { $0.items.contains { $0.id == source } })
                                else { return }
                                reveal(proxy, source, visibleEntries: visibleEntries)
                            } toggle: {
                                summaryPresentation.toggleEarlierTurns(for: store, conversationID: summary.conversationID)
                                if !summaryPresentation.showsEarlierTurns,
                                   summaryPresentation.current(for: store)?.conversationID == summary.conversationID {
                                    proxy.scrollTo(earlierTurns, anchor: .top)
                                }
                            }
                            .id(earlierTurns)
                        }
                        ForEach(Array(visibleEntries.enumerated()), id: \.element.id) { index, entry in
                            if index > 0, WorkspaceMessageGrouping.startsNewGroup(at: entry.createdAt, after: visibleEntries[index - 1].updatedAt) {
                                Text(entry.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                            }
                            WorkspaceTurn(entry: entry, reuse: reuse, openDiagnostics: openDiagnostics,
                                          canReuse: !session.isRunning && !session.liveEnabled,
                                          liveActivity: entry.id == session.activeEntryID && session.isRunning ? activity : nil,
                                          liveStatus: entry.id == session.activeEntryID && session.isRunning ? session.statusLine : nil,
                                          liveTarget: entry.id == session.activeEntryID && session.isRunning ? session.targetBundle : nil,
                                          stop: stopAction, review: entry.id == session.activeEntryID ? reviewAction : nil)
                                .id(entry.id)
                        }
                        Color.clear.frame(height: 1).id(end).background {
                            GeometryReader { geometry in
                                let bottom = geometry.frame(in: .named("workspace-transcript")).maxY
                                Color.clear.preference(key: TranscriptEndVisible.self, value: bottom <= position.viewportHeight + 24)
                            }
                        }
                    }
                    .frame(maxWidth: WorkspaceColors.columnWidth)
                    .padding(.horizontal, 22)
                    .padding(.top, 13)
                    .padding(.bottom, 10)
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
                .overlay(alignment: .bottom) {
                    if !position.atEnd {
                        Button {
                            jump(proxy, to: nil)
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 14, weight: .medium))
                                .frame(width: 31, height: 31)
                                .background(.regularMaterial, in: Circle())
                                .overlay { Circle().strokeBorder(.primary.opacity(0.12)) }
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Jump to latest")
                        .help("Jump to latest")
                        .padding(.bottom, 8)
                    }
                }
                .onPreferenceChange(TranscriptEndVisible.self) { position.atEnd = $0 }
                .onAppear { reveal(proxy, scrollEntry, visibleEntries: visibleEntries) }
                .onChange(of: scrollRequest) { _, _ in reveal(proxy, scrollEntry, visibleEntries: visibleEntries) }
                .onChange(of: visibleEntries.first?.id) { _, _ in
                    guard let source = position.pendingSource else { return }
                    position.pendingSource = nil
                    jump(proxy, to: visibleEntries.contains { $0.id == source } ? source : nil)
                }
                .onChange(of: summary?.conversationID) { _, current in
                    if current == nil {
                        position.pendingSource = nil
                        summaryPresentation.showsEarlierTurns = false
                    }
                }
                .onChange(of: visibleEntries.last?.updatedAt) { _, _ in
                    if position.atEnd { proxy.scrollTo(end, anchor: .bottom) }
                }
            }
        }
    }

    private var activity: HUDActivity {
        session.hudActivity(reduceMotion: reduceMotion)
    }

    private var emptyState: some View {
        VStack(spacing: 15) {
            VStack(spacing: 7) {
                Text("What would you like to do?")
                    .font(.system(size: 26, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("Give Canopy a goal for the app you’re working in.")
                    .font(.system(size: 14))
                    .foregroundStyle(.primary.opacity(0.78))
                    .multilineTextAlignment(.center)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 9) {
                    starter("Scroll down", goal: "Scroll down", icon: "arrow.down")
                    starter("Open Calculator", goal: "Open Calculator", icon: "plus.forwardslash.minus")
                    starter("Try Hindi", goal: "कैलकुलेटर खोलो", icon: "text.bubble")
                }.fixedSize(horizontal: true, vertical: false)
                VStack(spacing: 8) {
                    starter("Scroll down", goal: "Scroll down", icon: "arrow.down")
                    starter("Open Calculator", goal: "Open Calculator", icon: "plus.forwardslash.minus")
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

    private func reveal(_ proxy: ScrollViewProxy, _ id: UUID?, visibleEntries: [ConversationEntry]) {
        guard let id, store.selectedConversation?.entries.contains(where: { $0.id == id }) == true else {
            position.pendingSource = nil
            jump(proxy, to: nil)
            return
        }
        if visibleEntries.contains(where: { $0.id == id }) {
            jump(proxy, to: id)
        } else {
            position.pendingSource = id
            summaryPresentation.showsEarlierTurns = true
        }
    }
}

@MainActor
private final class WorkspaceMessagePresentation: ObservableObject {
    @Published var hovering = false
    @Published var details = false
}

private struct WorkspaceTurn: View {
    let entry: ConversationEntry
    let reuse: (UUID, Bool, Bool) -> Void
    let openDiagnostics: () -> Void
    let canReuse: Bool
    let liveActivity: HUDActivity?
    let liveStatus: String?
    let liveTarget: String?
    let stop: (() -> Void)?
    let review: (() -> Void)?

    @Environment(\.colorScheme) private var scheme
    @StateObject private var presentation = WorkspaceMessagePresentation()

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            bubble(entry.goal, fromUser: true)
                .frame(maxWidth: 490, alignment: .trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityLabel("You")
                .accessibilityValue(entry.goal)
                .contextMenu { messageActions }

            HStack(alignment: .center, spacing: 6) {
                VStack(alignment: .leading, spacing: 4) {
                    if let reply = entry.reply, !reply.isEmpty {
                        bubble(reply, fromUser: false)
                    } else if let liveStatus, !liveStatus.isEmpty {
                        bubble(liveStatus, fromUser: false)
                            .accessibilityAddTraits(.updatesFrequently)
                    } else {
                        bubble(entry.messageOutcome ?? entry.workspaceStatus, fromUser: false)
                    }
                    if let liveStatus, let reply = entry.reply, !reply.isEmpty, liveStatus != reply {
                        Label(liveStatus, systemImage: liveActivity?.label.icon ?? "circle.dotted")
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityAddTraits(.updatesFrequently)
                            .padding(.leading, 10)
                    } else if let reply = entry.reply, !reply.isEmpty, let outcome = entry.messageOutcome {
                        Label(outcome, systemImage: entry.hasUncertainEffect ? "exclamationmark.triangle" : entry.workspaceIcon)
                            .font(.caption)
                            .foregroundStyle(entry.hasUncertainEffect ? Color.orange : Color.secondary)
                            .padding(.leading, 10)
                    }
                }
                .frame(maxWidth: 580, alignment: .leading)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Canopy")
                .accessibilityAction(named: Text("Task details")) { presentation.details = true }
                .contextMenu { messageActions }

                Menu {
                    messageActions
                } label: {
                    Image(systemName: "ellipsis").frame(width: 24, height: 28)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .foregroundStyle(.secondary)
                .opacity(presentation.hovering ? 1 : 0)
                .accessibilityLabel("Message actions")
                .help("Message actions")
                Spacer(minLength: 0)
            }
        }
        .onHover { presentation.hovering = $0 }
        .sheet(isPresented: $presentation.details) {
            WorkspaceMessageDetails(entry: entry, liveTarget: liveTarget, stop: stop, review: review)
        }
    }

    private func bubble(_ text: String, fromUser: Bool) -> some View {
        Text(verbatim: text)
            .font(.system(size: 14))
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(fromUser ? WorkspaceColors.user(scheme) : WorkspaceColors.assistant(scheme),
                        in: RoundedRectangle(cornerRadius: 18))
    }

    @ViewBuilder private var messageActions: some View {
        Button("Task details…") { presentation.details = true }
        if canReuse && entry.status != .running {
            Button("Edit previous goal") { reuse(entry.id, false, false) }
            Button("Include goal in follow-up") { reuse(entry.id, false, true) }
            if entry.reply?.isEmpty == false {
                Button("Include goal and reply in follow-up") { reuse(entry.id, true, true) }
            }
        }
        if entry.messageOutcome != nil || entry.hasUncertainEffect {
            Button("Open diagnostics…", action: openDiagnostics)
        }
    }
}

private struct WorkspaceMessageDetails: View {
    let entry: ConversationEntry
    let liveTarget: String?
    let stop: (() -> Void)?
    let review: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("Task details").font(.title3.bold())
                Spacer()
                if let review { Button("Show review", action: review) }
                if let stop { Button("Stop", role: .destructive, action: stop) }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                WorkspaceReceipt(entry: entry, liveTarget: liveTarget)
            }
            .frame(maxHeight: 260)
        }
        .padding(20)
        .frame(width: 480, height: 360)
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
            if let note = entry.taskNote {
                Label {
                    Text(verbatim: note.summary).textSelection(.enabled)
                    Text(note.updatedAt, format: .dateTime.month().day().hour().minute())
                        .foregroundStyle(.secondary)
                } icon: {
                    Image(systemName: "note.text")
                }
                .font(.callout)
            }
            ForEach(entry.steps, id: \.id) { step in
                VStack(alignment: .leading, spacing: 3) {
                    Label(step.verification.workspaceLabel, systemImage: step.verification.workspaceIcon)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(step.verification == .uncertain ? Color.orange : Color.primary.opacity(0.8))
                    Text(verbatim: step.displaySummary).font(.callout).textSelection(.enabled)
                    if let review = step.taskProgress?.review {
                        Text("\(review.decision.rawValue) · \(review.timestamp, format: .dateTime.hour().minute())")
                            .font(.caption).foregroundStyle(.secondary)
                    }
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
            if store.isPrivate {
                ContentUnavailableView("Private task", systemImage: "lock",
                                       description: Text("Leave private mode to see saved tasks."))
            } else if store.historyTasks.allSatisfy({ $0.entries.isEmpty }) {
                ContentUnavailableView("No tasks yet", systemImage: "clock",
                                       description: Text("Completed and interrupted tasks will appear here."))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 15) {
                        ForEach(store.historyTasks.sorted { $0.updatedAt > $1.updatedAt }) { chat in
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
