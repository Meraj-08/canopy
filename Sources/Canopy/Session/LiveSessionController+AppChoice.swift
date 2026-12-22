import CanopyBrainClient
import Foundation

extension LiveSessionController {
    struct PendingAppChoice {
        let choice: AmbiguousAppChoice
        let connection: ObjectIdentifier
        let generation: Int
        let revision: UInt64
        let run: UUID
        let conversation: UUID?
    }

    var ambiguousAppChoice: AmbiguousAppChoice? {
        guard let pending = pendingAppChoice, let connection,
              pending.connection == ObjectIdentifier(connection),
              pending.generation == generation, pending.run == handoffRunID,
              pending.revision == authority?.activeRevision,
              pending.conversation == conversations.selectedID,
              activeMode == .drive, !external, !conversations.isPrivate else { return nil }
        return pending.choice
    }

    func receiveAppChoice(_ choice: AmbiguousAppChoice?, from source: BrainConnection) {
        guard connection === source else { return }
        pendingAppChoice = nil
        guard let choice, let revision = authority?.activeRevision, isRunning,
              currentTurn != nil, !lastGoalText.isEmpty, activeMode == .drive,
              !external, !conversations.isPrivate else { return }
        pendingAppChoice = PendingAppChoice(choice: choice, connection: ObjectIdentifier(source),
            generation: generation, revision: revision, run: handoffRunID, conversation: conversations.selectedID)
    }

    func dismissAppChoice(id: UUID) {
        if pendingAppChoice?.choice.id == id { pendingAppChoice = nil }
    }

    @discardableResult
    func chooseApp(id: UUID, index: Int) -> Bool {
        guard let choice = ambiguousAppChoice, choice.id == id, canRecord,
              !taskStarted, currentTurn == nil, grant == nil,
              connectionState == .connected, authority?.hasUnresolvedWrite == false,
              let goal = choice.goal(at: index) else { return false }
        guard draft.text.isEmpty else {
            draft.notice = "Send or clear your draft before choosing an app."
            statusLine = draft.notice ?? statusLine
            return false
        }
        pendingAppChoice = nil
        // Only the explicitly selected name becomes a new user request. Never
        // reuse the old action, permit or broker grant.
        draft.load(goal)
        return submitDraft()
    }
}
