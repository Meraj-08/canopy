import CanopyBrainClient
import Foundation

extension LiveSessionController {
    func preparePairedObservation(id: UUID, rawID: String,
                                  view: PairedObservationView) async throws -> PreparedPairedObservation {
        guard pairedObservationTaskIsCurrent(id) else { throw PairedObservationRefusal.taskUnavailable }
        guard !conversations.isPrivate, !progressPrivate else { throw PairedObservationRefusal.privateWindow }
        guard !preferences.unreadable, !plannerLocalOnly else { throw PairedObservationRefusal.notAllowed }
        guard view == .task else { throw PairedObservationRefusal.notAllowed }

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
