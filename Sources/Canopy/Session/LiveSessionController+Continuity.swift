import CanopyBrainClient
import Foundation

extension LiveSessionController {
    private var continuityAllowed: Bool {
        !external && !liveEnabled && !conversations.isPrivate && !preferences.unreadable &&
            plannerLocalOnly && activeMode != .background && !backgroundSchedule.running &&
            authority?.isActive == true && authority?.mode == activeMode &&
            (activeMode != .drive || preferences.effective.driveConsent && preferences.effective.confirmations) &&
            lesson == nil && lessonResume == nil && pausedTask == nil &&
            conversations.ownsHistory && conversations.failure == nil && !conversations.unsavedFinish &&
            conversations.loadState == .readable
    }

    /// Resolve against the immediately preceding local turn before detaching.
    /// Never reopen an older entry, restore a paused command or consult the reply.
    func takeContinuity(to target: DesktopTarget?, mode: BrainExecutionMode) -> ContinuityScope.Intent? {
        defer { continuity = nil }
        guard let continuity, continuityAllowed, mode == activeMode, !isRunning, !taskStarted,
              currentTurn == nil, grant == nil, pendingApproval == nil, !nativeActionPending,
              let previous = boundTarget, previous.window != nil,
              let target, target.window != nil, target != previous, foreground() == target,
              let conversation = conversations.selectedConversation, let last = conversation.entries.last,
              last.target == previous.bundle, last.mode == mode.rawValue,
              last.status == .completed || last.status == .preview,
              last.steps.allSatisfy({ $0.verification == .verified }),
              (try? conversations.taskRevision()) != nil else { return nil }
        return continuity.resolve(conversation: conversation.id, latestEntry: last.id, observation: observationGeneration)
    }

    /// Called only for the initial AX observation. Never learn from screen
    /// contents, action results, voice, paired clients, notes or resumed tasks.
    func checkContinuityObservation(_ kind: ContinuityScope.Observation, target: DesktopTarget,
                                    complete: Bool, safe: Bool, observation: Int) throws {
        if case .ordinary = kind { return }
        let valid = complete && safe && continuityAllowed && observation == observationGeneration &&
            currentTurn != nil &&
            target.window != nil && boundTarget == target && foreground() == target &&
            (activeMode != .drive || grant != nil)
        switch kind {
        case .ordinary: break
        case .source(let intent):
            guard valid, let conversation = conversations.selectedID, let entry = currentTurn?.entryID else { return }
            continuity = ContinuityScope(intent, conversation: conversation, entry: entry, observation: observation)
        case .destination:
            guard valid else { throw CancellationError() }
        }
    }

    func continuityDestinationIsCurrent(_ target: DesktopTarget?, observation: Int) -> Bool {
        guard let target, let executor, continuityAllowed, observationGeneration == observation,
              !executor.hasSensitiveContent, !executor.captureHeld, !executor.scopeRevoked,
              activeMode != .drive || grant != nil,
              notesSurfaceIsCurrent(target), (try? conversations.taskRevision()) != nil else { return false }
        return true
    }
}
