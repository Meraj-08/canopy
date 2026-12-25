import AppKit
import CanopyBrainClient
import Foundation

extension LiveSessionController {
    /// Window text may leave only while the executor that performs this task's
    /// input also consults the read gate. A disconnect turns this off by itself.
    var pairedWindowAfterReadGateAvailable: Bool { readGate.isConnected(to: executor) }

    func preparePairedObservation(id: UUID, rawID: String,
                                  view: PairedObservationView) async throws -> PreparedPairedObservation {
        guard pairedObservationTaskIsCurrent(id) else { throw PairedObservationRefusal.taskUnavailable }
        guard !conversations.isPrivate, !progressPrivate else { throw PairedObservationRefusal.privateWindow }
        guard !preferences.unreadable, !plannerLocalOnly else { throw PairedObservationRefusal.notAllowed }
        if view == .window { return try await preparePairedWindow(id: id, rawID: rawID) }

        let taskGeneration = generation
        let observationRevision = observationGeneration
        let target = try pairedTaskObservationWindow()
        if let target {
            guard pairedObservationTargetIsCurrent(target) else { throw PairedObservationRefusal.taskUnavailable }
            try await WindowCaptureScope.checkPairedTaskWindow(target)
        }
        let payload = PairedObservationPayload(taskID: rawID, steps: pairedObservationSteps)
        return PreparedPairedObservation(payload: payload, isCurrent: { [weak self] in
            guard let self, self.pairedObservationTaskIsCurrent(id),
                  self.generation == taskGeneration, self.observationGeneration == observationRevision,
                  self.boundTarget == target, !self.conversations.isPrivate, !self.progressPrivate,
                  !self.preferences.unreadable, !self.plannerLocalOnly else { return false }
            guard let target else { return self.allowsWindowlessPairedObservation }
            return self.pairedObservationTargetIsCurrent(target)
        }, record: { [weak self] agent in
            self?.conversations.recordPairedObservation(task: id, agentLabel: agent, view: view) == true
        })
    }

    private var allowsWindowlessPairedObservation: Bool {
        activeMode == .dryRun && pairedObservationAllowsWindowlessTask && boundTarget == nil
    }

    private func pairedTaskObservationWindow() throws -> DesktopTarget? {
        if let target = boundTarget, target.window != nil { return target }
        if allowsWindowlessPairedObservation { return nil }
        throw PairedObservationRefusal.taskUnavailable
    }

    var pairedObservationAgent: PairedObservationConsent.Agent? {
        guard let id = grant?.id, pairedObservationTaskIsCurrent(id),
              !conversations.isPrivate, !progressPrivate, !preferences.unreadable, !plannerLocalOnly
        else { return nil }
        return goalPort?.observationAgent(for: id)
    }

    /// Only one paired agent may observe the current task at a time.
    /// Revoking always succeeds and immediately cancels in-flight replies and window sharing.
    @discardableResult
    func setPairedObservationAllowed(_ allowed: Bool, for agent: UUID) -> Bool {
        if allowed && pairedObservationConsent.agents.contains(where: { $0.allowed && $0.id != agent }) {
            return false
        }
        pairedObservationConsent.setAllowed(allowed, for: agent)
        if !allowed {
            goalPort?.cancelObservationReplies(agent: agent)
            if pairedObservationWindow?.offer.agent.id == agent { stopPairedObservationWindow() }
        }
        return true
    }

    /// Called by the app when presenting the local confirmation for a named window.
    func pairedObservationWindowOffer() async -> PairedObservationWindowOffer? {
        guard pairedWindowAfterReadGateAvailable, let id = grant?.id,
              let agent = pairedObservationAgent, let target = boundTarget,
              let consent = pairedObservationConsent.revision(for: agent.id),
              let snapshot = try? await WindowCaptureScope.pairedSnapshot(target),
              grant?.id == id, pairedObservationAgent == agent, boundTarget == target,
              pairedObservationConsent.revision(for: agent.id) == consent else { return nil }
        return PairedObservationWindowOffer(task: id, agent: agent, target: target,
                                            scope: snapshot.scope, name: snapshot.name, consent: consent)
    }

    /// The visible app control confirms an offer. The socket has no access to this entry.
    @discardableResult
    func sharePairedObservationWindow(_ offer: PairedObservationWindowOffer) async -> Bool {
        guard pairedWindowAfterReadGateAvailable, windowOfferIsCurrent(offer),
              let snapshot = try? await WindowCaptureScope.pairedSnapshot(offer.target),
              snapshot.scope == offer.scope, snapshot.name == offer.name,
              windowOfferIsCurrent(offer) else { return false }
        stopPairedObservationWindow()
        guard let share = PairedObservationWindow(offer: offer, revoke: { [weak self] in
            self?.stopPairedObservationWindow()
        }) else { return false }
        pairedObservationWindow = share
        return true
    }

    func stopPairedObservationWindow() {
        if let task = pairedObservationWindow?.offer.task {
            goalPort?.cancelObservationReplies(task: task, view: .window)
        }
        pairedObservationWindow?.stop()
        pairedObservationWindow = nil
    }

    private func preparePairedWindow(id: UUID, rawID: String) async throws -> PreparedPairedObservation {
        // Without the after-read gate a page could steer the task's next input.
        guard pairedWindowAfterReadGateAvailable else { throw PairedObservationRefusal.notAllowed }
        guard let share = pairedObservationWindow, share.offer.task == id,
              pairedWindowIsCurrent(share) else { throw PairedObservationRefusal.windowNotShared }
        let readTask = readGate.task
        let snapshot: WindowCaptureScope.PairedSnapshot
        do {
            snapshot = try await WindowCaptureScope.pairedSnapshot(share.offer.target)
        } catch {
            if pairedObservationWindow === share { stopPairedObservationWindow() }
            throw error
        }
        guard pairedWindowIsCurrent(share) else { throw PairedObservationRefusal.windowNotShared }
        guard snapshot.scope == share.offer.scope, snapshot.name == share.offer.name else {
            stopPairedObservationWindow()
            throw PairedObservationRefusal.windowNotShared
        }
        // Marks this task as read before the reply exists, so it stays marked even if sending fails.
        guard let released = readGate.release(snapshot.description, for: readTask) else {
            throw PairedObservationRefusal.notAllowed
        }
        return PreparedPairedObservation(payload: .init(taskID: rawID, description: released.text),
                                         isCurrent: { [weak self] in
            self?.pairedWindowIsCurrent(share) == true
        }, record: { [weak self] agent in
            self?.conversations.recordPairedObservation(task: id, agentLabel: agent, view: .window) == true
        })
    }

    private func windowOfferIsCurrent(_ offer: PairedObservationWindowOffer) -> Bool {
        grant?.id == offer.task && pairedObservationAgent == offer.agent && boundTarget == offer.target &&
            pairedObservationConsent.revision(for: offer.agent.id) == offer.consent
    }

    private func pairedWindowIsCurrent(_ share: PairedObservationWindow) -> Bool {
        pairedObservationWindow === share && windowOfferIsCurrent(share.offer) &&
            pairedObservationTargetIsCurrent(share.offer.target) &&
            NSWorkspace.shared.frontmostApplication?.processIdentifier == share.offer.target.pid
    }

    /// The worker verifies the exact AX window before and after its walk.
    /// The owner only rechecks locally held state and the foreground process here.
    private func pairedObservationTargetIsCurrent(_ target: DesktopTarget) -> Bool {
        let background = activeMode == .background
        return executor?.diagnosticObservation(background: background) == target &&
            (background || NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid)
    }

    private func pairedObservationTaskIsCurrent(_ id: UUID) -> Bool {
        hudVisible != false && isRunning && taskStarted && external && grant?.id == id &&
            authority?.isActive == true && pausedTask == nil
    }

    func recordPairedObservationStep(kind: String, verified: Bool, certainty: DispatchCertainty) {
        guard external, let id = grant?.id, pairedObservationTaskIsCurrent(id) else { return }
        // The observation does not include arguments, screen evidence, or model
        // prose. These are facts produced by the native action path.
        let summary = switch kind {
        case "open": "Open an app"
        case "new_document": "Create a document"
        case "type", "ax_set": "Enter text"
        case "click", "reviewed_click": "Click a control"
        case "scroll": "Scroll"
        case "inspect": "Look at the task window"
        case "move_window", "maximize", "minimize": "Change window placement"
        case "key": "Press a key"
        default: "Run a task step"
        }
        let result: String
        if verified {
            result = "Checked"
        } else {
            switch certainty {
            case .notSent: result = "Did not run"
            case .possiblySent: result = "May have run"
            default: result = "Sent without a confirmed result"
            }
        }
        if pairedObservationSteps.count == 18 { pairedObservationSteps.removeFirst() }
        pairedObservationSteps.append(.init(summary: summary, result: result))
    }
}
