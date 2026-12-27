import CanopyBrainClient
import Foundation

extension LiveSessionController {
    private var continuityAllowed: Bool {
        !external && !liveEnabled && !conversations.isPrivate && !preferences.unreadable &&
            plannerLocalOnly && activeMode != .background && !backgroundSchedule.running &&
            (activeMode != .drive || preferences.effective.driveConsent && preferences.effective.confirmations) &&
            lesson == nil && lessonResume == nil && pausedTask == nil &&
            conversations.ownsHistory && conversations.failure == nil && !conversations.unsavedFinish &&
            conversations.loadState == .readable
    }

    private var continuityAuthorityIsActive: Bool {
        authority?.isActive == true && authority?.mode == activeMode
    }

    /// Leave no writer or takeover listener watching an idle user switch
    /// windows. Never carry a live connection or re-arm the old authority.
    func retireContinuityWriter() {
        guard activeMode == .drive, let reference = continuity, reference.retiredSource == nil else { return }
        continuity = nil
        guard continuityAllowed, continuityAuthorityIsActive, authority?.hasUnresolvedWrite == false,
              currentTurn == nil, !taskStarted, grant == nil, !nativeActionPending, pendingApproval == nil,
              let source = boundTarget, source.window != nil,
              let last = conversations.selectedConversation?.entries.last, last.status == .completed,
              last.steps.isEmpty else { return }
        let observed = observationGeneration
        detachSession()
        if let retired = reference.scope.retiringWriter(from: observed, to: observationGeneration) {
            continuity = (retired, source)
        }
    }

    /// Resolve against the immediately preceding local turn before detaching.
    /// Never reopen an older entry, restore a paused command or consult the reply.
    func takeContinuity(to target: DesktopTarget?, mode: BrainExecutionMode) -> ContinuityScope.Intent? {
        defer { continuity = nil }
        guard let continuity, continuityAllowed, mode == activeMode, !isRunning, !taskStarted,
              currentTurn == nil, grant == nil, pendingApproval == nil, !nativeActionPending,
              let previous = continuity.retiredSource ?? boundTarget, previous.window != nil,
              let target, target.window != nil, target != previous, foreground() == target,
              let conversation = conversations.selectedConversation, let last = conversation.entries.last,
              activeEntryID == last.id, last.target == previous.bundle, last.mode == mode.rawValue,
              last.status == .completed || last.status == .preview,
              last.steps.allSatisfy({ $0.verification == .verified }),
              (try? conversations.taskRevision()) != nil else { return nil }
        if mode == .drive {
            guard continuity.retiredSource != nil, boundTarget == nil, connection == nil,
                  authority == nil, takeoverDetector == nil, executor == nil else { return nil }
        } else {
            guard continuity.retiredSource == nil, continuityAuthorityIsActive else { return nil }
        }
        return continuity.scope.resolve(conversation: conversation.id, latestEntry: last.id, observation: observationGeneration)
    }

    /// Called only for the initial AX observation. Never learn from screen
    /// contents, action results, voice, paired clients, notes or resumed tasks.
    func checkContinuityObservation(_ kind: ContinuityScope.Observation, target: DesktopTarget,
                                    complete: Bool, safe: Bool, observation: Int) throws {
        if case .ordinary = kind { return }
        let valid = complete && safe && continuityAllowed && continuityAuthorityIsActive &&
            observation == observationGeneration &&
            currentTurn != nil &&
            target.window != nil && boundTarget == target && foreground() == target &&
            (activeMode != .drive || grant != nil)
        switch kind {
        case .ordinary: break
        case .source(let intent):
            guard valid, let conversation = conversations.selectedID, let entry = currentTurn?.entryID else { return }
            continuity = (ContinuityScope(intent, conversation: conversation, entry: entry, observation: observation), nil)
        case .destination:
            guard valid, activeMode == .guide || activeMode == .dryRun, grant == nil else { throw CancellationError() }
        }
    }

    func continuityDestinationIsCurrent(_ target: DesktopTarget?, observation: Int) -> Bool {
        guard let target, let executor, continuityAllowed, observationGeneration == observation,
              !executor.hasSensitiveContent, !executor.captureHeld, !executor.scopeRevoked,
              continuityAuthorityIsActive, activeMode == .guide || activeMode == .dryRun, grant == nil,
              notesSurfaceIsCurrent(target), (try? conversations.taskRevision()) != nil else { return false }
        return true
    }
}
