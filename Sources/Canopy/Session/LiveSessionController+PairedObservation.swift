import CanopyBrainClient
import Foundation

extension LiveSessionController {
    func preparePairedObservation(id: UUID, rawID: String,
                                  view: PairedObservationView) async throws -> PreparedPairedObservation {
        guard pairedObservationTaskIsCurrent(id) else { throw PairedObservationRefusal.taskUnavailable }
        guard !conversations.isPrivate, !progressPrivate else { throw PairedObservationRefusal.privateWindow }
        guard !preferences.unreadable, !plannerLocalOnly else { throw PairedObservationRefusal.notAllowed }
        if view == .window { return try await preparePairedWindow(id: id, rawID: rawID) }

        let taskGeneration = generation
        let observationRevision = observationGeneration
        let target = boundTarget
        if let target, let window = target.window {
            guard targetIsCurrent, WindowCaptureScope.focused(pid: target.pid, bundle: target.bundle,
                                                              observedWindow: window) != nil else {
                throw PairedObservationRefusal.privateWindow
            }
        }
        let payload = PairedObservationPayload(taskID: rawID, steps: pairedObservationSteps)
        // Queued Stop, takeover or privacy changes can run before the final check.
        await Task.yield()
        return PreparedPairedObservation(payload: payload, isCurrent: { [weak self] in
            guard let self, self.pairedObservationTaskIsCurrent(id),
                  self.generation == taskGeneration, self.observationGeneration == observationRevision,
                  self.boundTarget == target, !self.conversations.isPrivate, !self.progressPrivate,
                  !self.preferences.unreadable, !self.plannerLocalOnly else { return false }
            return target == nil || self.targetIsCurrent
        }, record: { [weak self] agent in
            self?.conversations.recordPairedObservation(task: id, agentNumber: agent, view: view) == true
        })
    }

    var pairedObservationAgent: PairedObservationConsent.Agent? {
        guard let id = grant?.id, pairedObservationTaskIsCurrent(id),
              !conversations.isPrivate, !progressPrivate, !preferences.unreadable, !plannerLocalOnly
        else { return nil }
        return goalPort?.observationAgent(for: id)
    }

    func setPairedObservationAllowed(_ allowed: Bool, for agent: UUID) {
        pairedObservationConsent.setAllowed(allowed, for: agent)
        if !allowed && pairedObservationWindow?.offer.agent.id == agent {
            stopPairedObservationWindow()
        }
    }

    /// Called by the app when presenting the local confirmation for a named window.
    func pairedObservationWindowOffer() -> PairedObservationWindowOffer? {
        guard let id = grant?.id, let agent = pairedObservationAgent, let target = boundTarget,
              let consent = pairedObservationConsent.revision(for: agent.id),
              let snapshot = WindowCaptureScope.pairedSnapshot(target) else { return nil }
        return PairedObservationWindowOffer(task: id, agent: agent, target: target,
                                            scope: snapshot.scope, name: snapshot.name, consent: consent)
    }

    /// The visible app control confirms an offer. The socket has no access to this entry.
    @discardableResult
    func sharePairedObservationWindow(_ offer: PairedObservationWindowOffer) -> Bool {
        guard grant?.id == offer.task, pairedObservationAgent == offer.agent, boundTarget == offer.target,
              pairedObservationConsent.revision(for: offer.agent.id) == offer.consent,
              let snapshot = WindowCaptureScope.pairedSnapshot(offer.target),
              snapshot.scope == offer.scope, snapshot.name == offer.name else { return false }
        stopPairedObservationWindow()
        guard let share = PairedObservationWindow(offer: offer, revoke: { [weak self] in
            self?.stopPairedObservationWindow()
        }) else { return false }
        pairedObservationWindow = share
        return true
    }

    func stopPairedObservationWindow() {
        pairedObservationWindow?.stop()
        pairedObservationWindow = nil
    }

    private func preparePairedWindow(id: UUID, rawID: String) async throws -> PreparedPairedObservation {
        guard let share = pairedObservationWindow, share.offer.task == id,
              pairedWindowIsCurrent(share) else { throw PairedObservationRefusal.windowNotShared }
        guard let snapshot = WindowCaptureScope.pairedSnapshot(share.offer.target),
              snapshot.scope == share.offer.scope, snapshot.name == share.offer.name else {
            stopPairedObservationWindow()
            throw PairedObservationRefusal.privateWindow
        }
        await Task.yield()
        return PreparedPairedObservation(payload: .init(taskID: rawID, description: snapshot.description),
                                         isCurrent: { [weak self] in
            guard let self, self.pairedWindowIsCurrent(share),
                  WindowCaptureScope.pairedSnapshot(share.offer.target) == snapshot else { return false }
            return true
        }, record: { [weak self] agent in
            self?.conversations.recordPairedObservation(task: id, agentNumber: agent, view: .window) == true
        })
    }

    private func pairedWindowIsCurrent(_ share: PairedObservationWindow) -> Bool {
        pairedObservationWindow === share && grant?.id == share.offer.task &&
            pairedObservationAgent == share.offer.agent && boundTarget == share.offer.target &&
            pairedObservationConsent.revision(for: share.offer.agent.id) == share.offer.consent &&
            foreground() == share.offer.target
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
        if pairedObservationSteps.count == 24 { pairedObservationSteps.removeFirst() }
        pairedObservationSteps.append(.init(summary: summary, result: result))
    }
}
