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
        .confirmationDialog(HistoryModel.clearQuestion, isPresented: $model.confirmClear, titleVisibility: .visible) {
            Button("Delete all", role: .destructive) { model.clearAll() }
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
        .confirmationDialog("Delete the record of what Pip couldn’t confirm? You won’t be able to check it afterwards.", isPresented: $model.confirmRemoveKept, titleVisibility: .visible) {
            Button("Delete the record", role: .destructive) { model.removeKeptRecords() }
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

            Button("Clear history…") { model.confirmClear = true }
                .buttonStyle(.canopyQuiet)
                .disabled(model.isEmpty && model.unresolvedCount == 0)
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
                    if let entry = task.entries.last { HistoryStatus.tag(for: entry.status) }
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
        task.entries.last?.target ?? ""

    }

    // MARK: Right

    @ViewBuilder private var detail: some View {
        switch model.load {
        case .loading:
            ProgressView("Opening history…")
                .font(.canopyBody)
                .foregroundStyle(Color.canopyTextSecondary)
        case .unreadable:
            EmptyState("Canopy couldn’t read your history", message: "Nothing was deleted. You can try again, look at the file, or clear history to start fresh.") {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 34)).foregroundStyle(Color.canopyCaution)
            } actions: {
                HStack(spacing: Theme.Space.s) {
                    if model.canRetry { Button("Try again") { model.retry() }.buttonStyle(.canopyPrimary) }
                    Button("Show in Finder") { model.showInFinder() }.buttonStyle(.canopySecondary)
                    Button("Clear history…") { model.confirmClear = true }.buttonStyle(.canopyDanger)
                }
            }
        case .ready:
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                banners
                if let task = model.selected {
                    taskDetail(task)
                } else if model.isSearching {
                    EmptyState("No tasks found", message: "Nothing matches “\(model.query)”.") {
                        Image(systemName: "magnifyingglass").font(.system(size: 34)).foregroundStyle(Color.canopyTextTertiary)
                    } actions: { EmptyView() }
                } else {
                    EmptyState("Nothing here yet", message: model.isPrivate
                               ? "Private tasks aren’t saved, so they won’t show up here."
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
        if model.hasSaveProblem {
            MessageCard(message: HistoryModel.saveProblemText, tone: .caution)
        }
        if let warning = model.unresolvedWarning {
            MessageCard(message: warning, tone: .caution)
            if model.hasKeptRecords {
                Button("Delete the record…") { model.confirmRemoveKept = true }.buttonStyle(.canopyQuiet)
            }
        } else if let notice = model.notice {
            MessageCard(message: notice, tone: .caution)
        }
    }

    private func taskDetail(_ task: Conversation) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                HStack(spacing: Theme.Space.s) {
                    if let entry = task.entries.last { HistoryStatus.tag(for: entry.status) }
                    if model.isPrivate {
                        Tag("Private task", tone: .neutral, symbol: "lock")
                        Tag("Not saved", tone: .neutral)
                    }
                    Text(headerLine(task)).font(.canopyCallout).foregroundStyle(Color.canopyTextSecondary)
                }
                Text(task.title)
                    .font(.canopyTitle)
                    .foregroundStyle(Color.canopyText)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.l) {
                    ForEach(task.entries) { entry in entryCards(entry, showRequest: task.entries.count > 1) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: Theme.Space.s) {
                Button("Delete") { model.delete(task) }.buttonStyle(.canopyDanger)
                Spacer()
                Button(model.copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.copyText(for: task), forType: .string)
                    model.copied = true
                }
                .buttonStyle(.canopySecondary)
                Button("Do this again") { model.doAgain(task) }.buttonStyle(.canopyPrimary)
            }
        }
        .onChange(of: task.id) { model.copied = false }
    }

    private func headerLine(_ task: Conversation) -> String {
        [model.time(for: task), task.entries.last?.target].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder private func entryCards(_ entry: ConversationEntry, showRequest: Bool) -> some View {
        if showRequest {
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
enum HistoryStatus {
    static func label(for status: ConversationEntry.Status) -> String {
        switch status {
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

    static func tone(for status: ConversationEntry.Status) -> Tone {
        switch status {
        case .completed: .success
        case .running: .accent
        case .preview: .neutral
        case .refused, .stopped, .interrupted, .uncertain: .caution
        case .blocked, .failed: .danger
        }
    }

    static func tag(for status: ConversationEntry.Status) -> Tag {
        Tag(label(for: status), tone: tone(for: status))
    }

    static func mark(for verification: ConversationStep.Verification) -> StepMark {
        switch verification {
        case .verified: .checked
        case .pending: .sent
        case .refused: .skipped
        case .uncertain: .unsure
        }
    }
}
