import AppKit
import CanopyBrainClient
import SwiftUI

/// The History window: tasks saved on this Mac on the left, the chosen task on the right.
/// Real records only. Sizes come from `Theme.Size.history`.
struct HistoryView: View {
    @ObservedObject var model: HistoryModel

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: Theme.Size.historySidebar)
                .background(Color.canopySidebar)
                .overlay(alignment: .trailing) { Rectangle().fill(Color.canopyHairline).frame(width: 1) }
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.canopyCanvas)
        }
        .frame(width: Theme.Size.history.width, height: Theme.Size.history.height)
        .background(Color.canopyCanvas)
        .task { await model.open() }
        .confirmationDialog("Start fresh and keep the old files?", isPresented: $model.confirmFresh, titleVisibility: .visible) {
            Button("Start fresh") { model.startFresh() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Canopy will clear current history and keep the old files in Previous History. Unconfirmed steps stay visible when readable. To remove the copies, choose Delete history in Settings.")
        }
        .confirmationDialog(model.clearPrompt, isPresented: $model.confirmClear, titleVisibility: .visible) {
            Button(model.isPrivate ? "Forget them" : "Clear current history", role: .destructive) { model.clearAll() }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete this task? This can’t be undone.",
                            isPresented: Binding(get: { model.deleteCandidate != nil }, set: { if !$0 { model.deleteCandidate = nil } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) { model.confirmDelete() }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Part of this task may already have happened. Fill it in again anyway? Nothing runs until you send it.",
                            isPresented: Binding(get: { model.reuseCandidate != nil }, set: { if !$0 { model.reuseCandidate = nil } }),
                            titleVisibility: .visible) {
            Button("Fill it in") { model.confirmReuse() }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(model.removalQuestion, isPresented: $model.confirmRemoveKept, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { model.removeKeptRecords() }
            Button("Keep them", role: .cancel) {}
        }
    }

    // MARK: Left

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(spacing: Theme.Space.s) {
                Image(systemName: "magnifyingglass").foregroundStyle(Color.canopyTextTertiary)
                    .accessibilityHidden(true)
                TextField("Search tasks…", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.canopyBody)
                    .accessibilityLabel("Search tasks")
            }
            .padding(.horizontal, Theme.Space.m)
            .frame(height: 32)
            .background(Color.canopyWell, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .padding(.horizontal, Theme.Space.m)
            .padding(.top, Theme.Space.l)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2, pinnedViews: []) {
                    ForEach(model.sections) { section in
                        Text(section.title)
                            .font(.canopyCallout.weight(.semibold))
                            .foregroundStyle(Color.canopyTextSecondary)
                            .padding(.horizontal, Theme.Space.s + 4)
                            .padding(.top, Theme.Space.m)
                            .padding(.bottom, 2)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(section.tasks) { task in row(task) }
                    }
                }
                .padding(.horizontal, Theme.Space.s)
            }

            VStack(alignment: .leading, spacing: 2) {
                Button(model.clearLabel) { model.beginClear() }
                    .buttonStyle(.canopyQuiet)
                    .disabled(!model.canClear)
                if !model.canChange {
                    Text("Stop the task first").font(.canopyCallout).foregroundStyle(Color.canopyTextSecondary)
                        .padding(.leading, Theme.Space.s)
                }
            }
            .padding(.horizontal, Theme.Space.m)
            .padding(.bottom, Theme.Space.m)
        }
    }

    private func row(_ task: Conversation) -> some View {
        let selected = model.selected?.id == task.id
        return Button { model.select(task.id) } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(task.title)
                    .font(.canopyBodyMedium)
                    .foregroundStyle(Color.canopyText)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                HStack(spacing: Theme.Space.s) {
                    Text(rowDetail(task)).font(.canopyCallout).foregroundStyle(Color.canopyTextSecondary).lineLimit(1)
                    Spacer(minLength: 0)
                    HistoryStatus.summary(task).tag
                }
                if let snippet = model.matchSnippet(for: task) {
                    Text(snippet).font(.canopyCallout).foregroundStyle(Color.canopyTextSecondary)
                        .lineLimit(2).multilineTextAlignment(.leading)
                }
                if model.isPrivate {
                    Label("Private task · Not saved", systemImage: "lock")
                        .font(.canopyCallout).foregroundStyle(Color.canopyTextSecondary)
                }
            }
            .padding(.horizontal, Theme.Space.s + 2)
            .padding(.vertical, Theme.Space.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.canopyAccentTint : Color.clear,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func rowDetail(_ task: Conversation) -> String {
        Self.appName(HistoryStatus.representative(task)?.target) ?? ""
    }

    // MARK: Right

    @ViewBuilder private var detail: some View {
        switch model.load {
        case .loading:
            ProgressView("Opening history…")
                .font(.canopyBody)
                .foregroundStyle(Color.canopyTextSecondary)
        case .unreadable:
            VStack {
                let recovering = model.store.failure == .recovery
                let busy = model.store.failure == .inUse
                let title = busy ? "Another copy of Canopy is using your history" :
                    (recovering ? "Canopy couldn’t finish clearing history" : "Canopy couldn’t read your history")
                let message = busy ? "Tasks here won’t be saved. Quit the other copy, then try again." :
                    (recovering ? "Try again or start fresh. Canopy will keep the old files in a folder named Previous History."
                     : "Nothing was deleted. You can try again, look at the file, or clear history to start fresh.")
                EmptyState(model.problem ?? title, message: message) {
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 34)).foregroundStyle(Color.canopyCaution)
                } actions: {
                    HStack(spacing: Theme.Space.s) {
                        Button("Try again") { model.retry() }.buttonStyle(.canopyPrimary).disabled(!model.canChange)
                        if !busy {
                            Button("Show in Finder") { model.showInFinder() }.buttonStyle(.canopySecondary)
                            if recovering {
                                Button("Start fresh…") { model.confirmFresh = true }.buttonStyle(.canopySecondary).disabled(!model.canChange)
                            } else {
                                Button("Clear history…") { model.beginClear() }.buttonStyle(.canopyDanger).disabled(!model.canClear)
                            }
                        }
                    }
                }
            }
            .padding(Theme.Space.l)
        case .ready:
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                banners
                if let task = model.selected {
                    taskDetail(task)
                } else if model.isSearching {
                    EmptyState("No tasks found", message: "Nothing matches “\(model.query)”.") {
                        Image(systemName: "magnifyingglass").font(.system(size: 34)).foregroundStyle(Color.canopyTextTertiary)
                    } actions: { EmptyView() }
                } else if model.recordsProblem != nil {
                    Button("Try again") { model.refresh() }.buttonStyle(.canopySecondary)
                } else {
                    EmptyState("Nothing here yet", message: model.isPrivate
                               ? "Private tasks appear here until you leave private mode."
                               : "Tasks you run will show up here.") {
                        Image(systemName: "clock.arrow.circlepath").font(.system(size: 34)).foregroundStyle(Color.canopyTextTertiary)
                    } actions: { EmptyView() }
                }
            }
            .padding(Theme.Space.xl)
        }
    }

    @ViewBuilder private var banners: some View {
        if model.isPrivate {
            MessageCard(message: "Private task. Nothing you run now is saved to History.", tone: .accent, symbol: "lock")
        }
        if model.hasConflictingResult {
            MessageCard(message: "History changed. Save the result in Previous History and reload the current tasks. If you quit now, the result will be lost.", tone: .caution)
            Button("Save result and reload") { model.retry() }.buttonStyle(.canopySecondary).disabled(!model.canChange)
        } else if model.hasSaveProblem || (!model.isPrivate && model.store.failure == .changed) {
            MessageCard(message: model.store.failure == .changed ? "History changed. Reload it before making changes." :
                        (model.store.unsavedFinish ? "This task ended, but Canopy couldn’t save the result. If you quit now, the result will be lost." : HistoryModel.saveProblemText), tone: .caution)
            Button("Try again") { model.retry() }.buttonStyle(.canopySecondary).disabled(!model.canChange)
        }
        if let warning = model.unresolvedWarning {
            MessageCard(message: warning, tone: .caution)
            if !model.bannerRecords.isEmpty {
                Button(model.removeRecordsLabel) { model.beginRemovingRecords() }.buttonStyle(.canopyQuiet).disabled(!model.canClear)
            }
        }
        if let problem = model.problem, model.store.failure != .changed {
            MessageCard(message: problem, tone: .danger)
        }
        if let note = model.recordsProblem {
            MessageCard(message: note, tone: .caution)
        }
        if let notice = model.notice {
            MessageCard(message: notice, tone: .accent)
        }
    }

    private func taskDetail(_ task: Conversation) -> some View {
        let heading = model.heading(for: task)
        return VStack(alignment: .leading, spacing: Theme.Space.l) {
            HStack(spacing: Theme.Space.s) {
                HistoryStatus.summary(task).tag
                if model.isPrivate {
                    Tag("Private task", tone: .neutral, symbol: "lock")
                    Tag("Not saved", tone: .neutral)
                }
                Text(headerLine(task)).font(.canopyCallout).foregroundStyle(Color.canopyTextSecondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.l) {
                    Text(heading)
                        .font(.canopyTitle)
                        .foregroundStyle(Color.canopyText)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(task.entries) { entry in entryCards(entry, showRequest: task.entries.count > 1 || entry.goal != heading) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: Theme.Space.s) {
                Button("Delete") { model.delete(task) }.buttonStyle(.canopyDanger).disabled(!model.canChange)
                Spacer()
                Button(model.copied ? "Copied" : "Copy") {
                    model.copy(task) { text in
                        NSPasteboard.general.clearContents()
                        return NSPasteboard.general.setString(text, forType: .string)
                    }
                }
                .buttonStyle(.canopySecondary)
                if model.canReuse(task) {
                    Button("Do this again") { model.doAgain(task) }.buttonStyle(.canopyPrimary)
                }
            }
        }
        .onChange(of: task.id) { model.copied = false }
    }

    static func appName(_ target: String?) -> String? {
        guard let target, target.contains(".") else { return target }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: target) else { return "App unavailable" }
        return url.deletingPathExtension().lastPathComponent
    }

    private func headerLine(_ task: Conversation) -> String {
        [model.time(for: task), Self.appName(HistoryStatus.representative(task)?.target)].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder private func entryCards(_ entry: ConversationEntry, showRequest: Bool) -> some View {
        if showRequest {
            HistoryStatus.effective(entry).tag
            Text(entry.goal).font(.canopyBodyMedium).foregroundStyle(Color.canopyText)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let reply = entry.reply, !reply.isEmpty {
            CardSection("Pip’s reply") {
                Text(reply)
                    .font(.canopyBody)
                    .foregroundStyle(Color.canopyTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(Theme.Space.m + 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        if !entry.steps.isEmpty {
            let verified = entry.steps.filter { $0.verification == .verified }.count
            CardSection("Steps on this Mac", note: "\(verified) of \(entry.steps.count) checked") {
                ForEach(Array(entry.steps.enumerated()), id: \.element.id) { index, step in
                    if index > 0 { RowDivider() }
                    StepRow(step.summary, mark: HistoryStatus.mark(for: step.verification))
                        .padding(.horizontal, Theme.Space.m + 2)
                        .padding(.vertical, Theme.Space.s + 2)
                }
            }
        }
    }
}

/// Plain words for how a task ended.
enum HistoryStatus: Int {
    // Order is the priority for the conversation summary, independent of recency.
    case recorded, reply, completed, preview, refused, blocked, running, failed, interrupted, stopped, uncertain

    var label: String {
        switch self {
        case .recorded: "No steps recorded"
        case .reply: "Reply"
        case .completed: "Completed"
        case .running: "Working"
        case .preview: "Planned"
        case .refused: "Declined"
        case .blocked: "Couldn’t start"
        case .failed: "Didn’t finish"
        case .stopped: "Stopped"
        case .interrupted: "Interrupted"
        case .uncertain: "Not confirmed"
        }
    }

    var tone: Tone {
        switch self {
        case .completed: .success
        case .running: .accent
        case .recorded, .reply, .preview: .neutral
        case .refused, .stopped, .interrupted, .uncertain: .caution
        case .blocked, .failed: .danger
        }
    }

    static func effective(_ entry: ConversationEntry) -> HistoryStatus {
        if entry.status != .running && entry.steps.contains(where: {
            $0.verification == .pending || $0.verification == .uncertain
        }) { return .uncertain }
        switch entry.status {
        case .completed:
            guard !entry.steps.isEmpty else { return entry.reply?.isEmpty == false ? .reply : .recorded }
            return entry.steps.allSatisfy { $0.verification == .verified } ? .completed : .uncertain
        case .running: return .running
        case .preview: return .preview
        case .refused: return .refused
        case .blocked: return .blocked
        case .failed: return .failed
        case .stopped: return .stopped
        case .interrupted: return .interrupted
        case .uncertain: return .uncertain
        }
    }

    static func representative(_ task: Conversation) -> ConversationEntry? {
        task.entries.reversed().max { effective($0).rawValue < effective($1).rawValue }
    }

    static func summary(_ task: Conversation) -> HistoryStatus {
        representative(task).map(effective) ?? .recorded
    }

    @MainActor var tag: Tag { Tag(label, tone: tone) }

    static func mark(for verification: ConversationStep.Verification) -> StepMark {
        switch verification {
        case .verified: .checked
        case .pending: .sent
        case .refused: .skipped
        case .uncertain: .unsure
        }
    }
}
