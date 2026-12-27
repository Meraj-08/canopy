import CanopyBrainClient
import Foundation

struct RestartRecoveryChoice: Identifiable, Equatable {
    let id: UUID
    let goal: String
    let verifiedStepCount: Int

    static func discover(in entries: [ConversationEntry], reopened: Set<UUID>, now: Date) -> [Self] {
        var laterGoals = Set<String>()
        var laterArchives = Set<TaskFollowUp.MailArchiveIdentity>()
        var choices: [Self] = []
        for entry in entries.reversed() {
            let superseded = !laterGoals.insert(entry.goal).inserted
            if entry.status == .completed, entry.updatedAt <= now,
               let last = entry.steps.last, last.summary == "Mail Archive", last.timestamp <= now,
               entry.steps.allSatisfy({ $0.verification == .verified }),
               let archive = TaskFollowUp.MailArchiveIdentity(entry) {
                laterArchives.insert(archive)
            }
            guard !superseded, reopened.contains(entry.id), entry.status == .interrupted,
                  entry.mode == BrainExecutionMode.drive.rawValue || entry.mode == BrainExecutionMode.background.rawValue,
                  entry.steps.allSatisfy({ $0.verification == .verified }),
                  !entry.goal.contains("[redacted]"), RequestGuard.allows(entry.goal)
            else { continue }
            if !laterArchives.isEmpty, let archive = TaskFollowUp.MailArchiveIdentity(entry),
               laterArchives.contains(archive) { continue }
            // Reopening history can update the entry timestamp without verifying anything.
            guard let lastVerified = entry.steps.map(\.timestamp).max(), lastVerified <= now,
                  now.timeIntervalSince(lastVerified) < 1_800,
                  case .review = TaskFollowUp.continuation(entry.id).resolve(in: entries, now: now, calendar: .current)
            else { continue }
            let filtered = PromptInjectionFilter().sanitizeUntrusted(entry.goal)
            guard !filtered.detectedInjection, filtered.sanitizedText == entry.goal else { continue }
            let label = entry.goal.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            choices.append(Self(id: entry.id, goal: String(label.prefix(160)) + (label.count > 160 ? "…" : ""),
                                verifiedStepCount: entry.steps.count))
        }
        return choices
    }
}

struct RestartRecoveryOffer {
    let conversationID: UUID
    let historyRevision: Data
    let choices: [RestartRecoveryChoice]
}

enum RestartRecoveryRequest {
    case afterRestart, continuation

    init?(_ text: String) {
        let phrase = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .?!।"))
            .replacingOccurrences(of: #"^(?:canopy,\s*)?(?:(?:can|could) (?:you|we) )?(?:please )?"#,
                                  with: "", options: .regularExpression)
        switch phrase {
        case "continue after restart", "resume after restart", "continue unfinished work", "resume unfinished work",
             "continue unfinished tasks", "resume unfinished tasks", "continue the unfinished task",
             "resume the unfinished task":
            self = .afterRestart
        case "continue", "resume", "continue the task", "resume the task", "keep going", "continue where we left off":
            self = .continuation
        default:
            return nil
        }
    }
}

extension LiveSessionController {
    func shouldOfferRestartRecovery(for request: RestartRecoveryRequest) -> Bool {
        if request == .afterRestart { return true }
        // A live pause may have been vetoed without leaving a checkpoint or a history entry.
        guard pausedTask == nil, correctionPhase == .idle, !isRunning, !conversations.isPrivate,
              let latest = conversations.selectedConversation?.entries.last else { return false }
        return conversations.reopenedEntryIDs.contains(latest.id)
    }

    func routeRestartRecoveryQuery(_ text: String, mode: BrainExecutionMode, typed: Bool) -> Bool? {
        guard let request = RestartRecoveryRequest(text), shouldOfferRestartRecovery(for: request) else { return nil }
        restartRecoveryOffer = nil
        guard canReviewRestartRecovery else { return false }
        defer { leavePlanOnly() }
        if conversations.isPrivate {
            showLocalMemoryReply("Saved tasks are unavailable in Private mode.")
            return true
        }
        guard let conversation = conversations.selectedConversation,
              let revision = restartHistoryRevision() else {
            showLocalMemoryReply(Self.noRestartTasks)
            return true
        }
        let choices = restartRecoveryChoices(in: conversation)
        guard !choices.isEmpty else {
            showLocalMemoryReply(Self.noRestartTasks)
            return true
        }
        restartRecoveryOffer = RestartRecoveryOffer(conversationID: conversation.id, historyRevision: revision,
                                                    choices: choices)
        showLocalMemoryReply("Choose an unfinished task to review, or skip. Check the current window before submitting the remaining work.")
        return true
    }

    func reviewRestartRecovery(_ id: UUID) {
        guard canReviewRestartRecovery, let offer = restartRecoveryOffer, !conversations.isPrivate,
              offer.choices.contains(where: { $0.id == id }) else { return }
        guard draft.text.isEmpty else {
            draft.notice = "Clear your current draft to review this unfinished task."
            return
        }
        guard let conversation = conversations.selectedConversation, conversation.id == offer.conversationID,
              restartHistoryRevision() == offer.historyRevision,
              restartRecoveryChoices(in: conversation).contains(where: { $0.id == id }) else {
            restartRecoveryOffer = nil
            showLocalMemoryReply(Self.noRestartTasks)
            return
        }
        if stageTaskContinuation(entryID: id) { restartRecoveryOffer = nil }
    }

    func declineRestartRecovery() {
        guard restartRecoveryOffer != nil else { return }
        restartRecoveryOffer = nil
        if draft.text.isEmpty { draft.notice = "" }
        showLocalMemoryReply("Skipped unfinished work. You can start a new request.")
    }

    private static var noRestartTasks: String {
        "No unfinished task is available for review in this conversation. Check the app and type the work that still needs doing."
    }

    private var canReviewRestartRecovery: Bool {
        canRecord && grant == nil && pausedTask == nil && correctionPhase == .idle && !external &&
            lesson == nil && lessonResume == nil && !isLiveStreaming && currentTurn == nil &&
            pendingApproval == nil && !backgroundSchedule.running
    }

    private func restartHistoryRevision() -> Data? {
        guard !conversations.isPrivate, conversations.loadState == .readable, conversations.failure == nil
        else { return nil }
        return try? conversations.taskRevision()
    }

    private func restartRecoveryChoices(in conversation: Conversation) -> [RestartRecoveryChoice] {
        RestartRecoveryChoice.discover(in: conversation.entries, reopened: conversations.reopenedEntryIDs,
                                       now: conversations.restartRecoveryTime)
    }
}
