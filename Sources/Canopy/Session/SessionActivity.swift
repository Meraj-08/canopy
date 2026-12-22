import CanopyEngine
import Combine
import Foundation

@MainActor
final class SessionActivity {
    static let title = "Activity"
    private weak var session: LiveSessionController?

    init(session: LiveSessionController, model: TelemetryDashboardModel,
         recorder: ActivityRecorder) {
        self.session = session
        session.$isRunning.assign(to: &model.$isTaskActive)
        // Late saves refresh the screen and a failed save shows as a plain note.
        model.bind(to: recorder)
        // Budget updates are cumulative, have no task ID and may arrive late.
        // Only a task-keyed source can ever supplement the unknown initial cost.
        session.onTaskFinished = { [weak model] turn, status in
            if recorder.record(Self.receipt(turn, status)) { model?.refresh() }
        }
    }

    /// Revocation and the emergency stop run first and never wait on Activity bookkeeping,
    /// which only happens afterwards through `onTaskFinished`.
    func stop() {
        guard let session, session.isRunning else { return }
        session.emergencyStop()
    }

    private static func receipt(_ turn: ConversationTurn, _ status: ConversationEntry.Status) -> RunReceipt {
        let count = turn.effects.count
        let phase: Phase
        // The archive interprets a completed run with actions as verified.
        // Never let a reported success override an unconfirmed native effect.
        if turn.effects.values.contains(false) {
            phase = .uncertain
        } else {
            switch status {
            case .completed, .preview: phase = .complete
            case .stopped, .interrupted: phase = .stopped
            case .uncertain, .sent, .running: phase = .uncertain
            case .failed, .blocked, .refused: phase = count == 0 ? .blocked : .stopped
            }
        }
        var timeline = [RunReceipt.Mark(index: 0, phase: .started, milliseconds: 0)]
        if let ms = turn.firstVerifiedMS, phase != .uncertain {
            timeline.append(.init(index: 0, phase: .verified, milliseconds: ms))
        }
        timeline.append(.init(index: 0, phase: phase, milliseconds: turn.elapsedMS))
        return RunReceipt(id: turn.entryID, phase: phase, actions: count, observations: turn.observations,
                          timeline: timeline, dispatchCertainty: RunReceipt.deriveCertainty(
                            actions: count, phase: phase, timeline: timeline))
    }
}
