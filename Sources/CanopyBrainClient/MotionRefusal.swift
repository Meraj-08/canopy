import Foundation

/// Correlation only. No target data or authority comes from the planner.
public struct MotionReceipt: Equatable, Sendable {
    let session: String
    package let command: String

    init?(_ data: [String: Any], session: String?) {
        guard let session, !session.isEmpty, let task = data["task"] as? [String: Any],
              task["mode"] as? String == "drive", task["status"] as? String == "failed",
              let taskID = task["task_id"] as? String, taskID.hasPrefix("task_"), taskID.count == 13,
              let dispatched = task["commands_dispatched"] as? NSNumber,
              CFGetTypeID(dispatched) != CFBooleanGetTypeID(), dispatched == 1,
              let verified = task["commands_verified"] as? NSNumber,
              CFGetTypeID(verified) != CFBooleanGetTypeID(), verified == 0,
              let rows = data["results"] as? [[String: Any]], rows.count == 1, let row = rows.first,
              Set(row.keys) == ["cmd_id", "status", "ok", "dispatch_certainty", "retryable", "dispatched", "reason"],
              let id = row["cmd_id"] as? String, id.hasPrefix("move-\(taskID)-"),
              row["reason"] is String, row["status"] as? String == "failed",
              row["dispatch_certainty"] as? String == "not_sent",
              let ok = row["ok"] as? NSNumber, CFGetTypeID(ok) == CFBooleanGetTypeID(), !ok.boolValue,
              let retry = row["retryable"] as? NSNumber, CFGetTypeID(retry) == CFBooleanGetTypeID(), !retry.boolValue,
              let sent = row["dispatched"] as? NSNumber, CFGetTypeID(sent) == CFBooleanGetTypeID(), sent.boolValue
        else { return nil }
        self.session = session
        command = id
    }
}

/// One local request about a historical target. Never a permit or an executable action.
@MainActor
package final class MotionRefusal {
    package struct Intent {
        package let id: UUID
        let target: ManipulationBoundary.MotionIdentity
        let goal: CGPoint
    }

    private enum Phase { case awaiting, acknowledged(UUID), spent }
    private var phase = Phase.awaiting
    private let target: ManipulationBoundary.MotionIdentity
    private let goal: CGPoint
    private let pinCurrent: @MainActor () -> Bool
    package let frameDeadline: ContinuousClock.Instant
    private let session, command: String
    private let expiry: Double

    package convenience init?(executor: DesktopActionExecutor, action: DesktopAction, result: DesktopResult,
                  session: String, grant: ExecutionBroker.Grant) {
        guard action.kind == "visual_act", action.args.operation == "move", action.id.hasPrefix("move-task_"),
              let permit = action.permit, result.approved, !result.ok, !result.verified, !result.retryable,
              result.dispatchCertainty == .notSent, !result.partialChange, !result.changeObserved,
              result.evidence.isEmpty, let pin = executor.takeMotionVeto(action, sessionID: session, grant: grant)
        else { return nil }
        self.init(target: pin.target, goal: pin.goal, session: session, command: action.id,
                  expiry: permit.expiresAt, frameDeadline: pin.frame.boundAt + .seconds(WindowFrameCache.maxAge)) {
            pin.current
        }
    }

    init(target: ManipulationBoundary.MotionIdentity, goal: CGPoint, session: String, command: String,
         expiry: Double, frameDeadline: ContinuousClock.Instant, pinCurrent: @escaping @MainActor () -> Bool) {
        self.target = target
        self.goal = goal
        self.session = session
        self.command = command
        self.expiry = expiry
        self.frameDeadline = frameDeadline
        self.pinCurrent = pinCurrent
    }

    package var editorDeadline: ContinuousClock.Instant? {
        guard case .acknowledged = phase, current else { return nil }
        let remaining = expiry - Date().timeIntervalSince1970
        return min(frameDeadline, ContinuousClock.now + .seconds(min(remaining, WindowFrameCache.maxAge)))
    }

    private var current: Bool {
        !Task.isCancelled && Date().timeIntervalSince1970 < expiry &&
            .now < frameDeadline && pinCurrent()
    }

    package func acknowledge(_ event: BrainServerEvent, draft: UUID) -> Bool {
        let previous = phase
        phase = .spent
        guard case .awaiting = previous, case .plannerResult("failed", _, let receipt?) = event,
              receipt.session == session, receipt.command == command, current else { return false }
        phase = .acknowledged(draft)
        return true
    }

    package func request(_ text: String, typed: Bool, draft: UUID) -> Intent? {
        let previous = phase
        phase = .spent
        guard case .acknowledged(let old) = previous, old != draft, typed,
              Self.matches(text), current else { return nil }
        return Intent(id: draft, target: target, goal: goal)
    }

    package static func matches(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "move the pointer to that same target"
    }
}
