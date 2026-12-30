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

    private enum Phase { case awaiting, acknowledged(UUID, ContinuousClock.Instant), spent }
    private var phase = Phase.awaiting
    // Drop the AX object and the closure over the frame independently of HUD typing.
    private struct Evidence {
        let target: ManipulationBoundary.MotionIdentity
        let goal: CGPoint
        let pinCurrent: @MainActor () -> Bool
    }
    private var evidence: Evidence?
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
        evidence = Evidence(target: target, goal: goal, pinCurrent: pinCurrent)
        self.session = session
        self.command = command
        self.expiry = expiry
        self.frameDeadline = frameDeadline
    }

    /// Typing is local and cannot renew a permit or prove the target.
    package var editorDeadline: ContinuousClock.Instant? {
        guard case .acknowledged(_, let deadline) = phase, .now < deadline else { return nil }
        return deadline
    }

    private var withinLimits: Bool {
        !Task.isCancelled && Date().timeIntervalSince1970 < expiry && .now < frameDeadline
    }

    private var current: Bool {
        // Consent checks can block on AX. Check both clocks again on return.
        withinLimits && evidence?.pinCurrent() == true && withinLimits
    }

    package func acknowledge(_ event: BrainServerEvent, draft: UUID) -> Bool {
        let previous = phase
        phase = .spent
        guard case .awaiting = previous, case .plannerResult("failed", _, let receipt?) = event,
              receipt.session == session, receipt.command == command, current else { return false }
        phase = .acknowledged(draft, .now + .seconds(30))
        let remaining = max(0, min(expiry - Date().timeIntervalSince1970, WindowFrameCache.maxAge))
        let retireAt = min(frameDeadline, ContinuousClock.now + .seconds(remaining))
        Task { @MainActor [weak self] in
            try? await Task.sleep(until: retireAt)
            self?.evidence = nil
        }
        return true
    }

    package func expiredHistory(for draft: UUID) -> Bool {
        guard case .acknowledged(let old, let deadline) = phase, old != draft,
              !Task.isCancelled, .now < deadline else { return false }
        return Date().timeIntervalSince1970 >= expiry || .now >= frameDeadline
    }

    package func request(_ text: String, typed: Bool, draft: UUID) -> Intent? {
        let previous = phase
        phase = .spent
        defer { evidence = nil }
        guard case .acknowledged(let old, let deadline) = previous, old != draft, typed,
              Self.matches(text), .now < deadline, current, .now < deadline, let evidence else { return nil }
        return Intent(id: draft, target: evidence.target, goal: evidence.goal)
    }

    package static func matches(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "move the pointer to that same target"
    }
}
