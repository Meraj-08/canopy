import Foundation

/// Correlation only. No target data or authority comes from the planner.
public struct MotionReceipt: Equatable, Sendable {
    let session: String
    let task: String
    let request: String?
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
        self.task = taskID
        if let id = data["motion_check"] as? String,
           id.wholeMatch(of: /[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}/) != nil {
            request = id
        } else {
            request = nil
        }
        self.session = session
        command = id
    }
}

/// One local request about a historical target. Never a permit or an executable action.
@MainActor
package final class MotionRefusal {
    private enum Phase { case awaiting, acknowledged(UUID, ContinuousClock.Instant), reviewing(ContinuousClock.Instant), spent }
    private var phase = Phase.awaiting
    private var receipt: MotionReceipt?
    private var checked: MotionReceipt?
    private var destination: MotionDestination?
    private var reference: MotionReference?
    private var pinCurrent: (@MainActor () -> Bool)?
    private let comparisonNow: () -> ContinuousClock.Instant
    private let sourceCurrent: @MainActor () -> Bool
    private let cacheCurrent: @MainActor () -> Bool
    package let frameDeadline: ContinuousClock.Instant
    private let session, command: String
    private let expiry: Double
    private let editorLimit: Duration

    package convenience init?(executor: DesktopActionExecutor, action: DesktopAction, result: DesktopResult,
                  session: String, grant: ExecutionBroker.Grant) {
        guard action.kind == "visual_act", action.args.operation == "move", action.id.hasPrefix("move-task_"),
              let permit = action.permit, result.approved, !result.ok, !result.verified, !result.retryable,
              result.dispatchCertainty == .notSent, !result.partialChange, !result.changeObserved,
              result.evidence.isEmpty, let pin = executor.takeMotionVeto(action, sessionID: session, grant: grant)
        else { return nil }
        guard let stream = pin.stream, let cache = stream.activeMotionCache,
              let revision = cache.comparisonRevision else { return nil }
        let consent = stream.consentRevision
        let generation = executor.captureGeneration
        self.init(target: pin.target, session: session, command: action.id, expiry: permit.expiresAt,
                  frameDeadline: pin.frame.boundAt + .seconds(WindowFrameCache.maxAge),
                  sourceCurrent: { [weak stream] in stream?.consentIsCurrent == true },
                  cacheCurrent: { [weak stream, weak cache, weak executor] in
            guard executor?.captureGeneration == generation, let stream, let cache, stream.isStreaming,
                  !stream.hasPendingLocalNotice, stream.consentRevision == consent,
                  stream.activeMotionCache === cache else { return false }
            return cache.comparisonRevision == revision
        }) { pin.current }
        let goal = pin.goal, scope = pin.frame.scope, target = pin.target
        destination = MotionDestination(goal: goal, scope: scope, generation: generation) { [weak executor] reader in
            guard let executor else { return false }
            #if DEBUG
            if let isolated = executor.isolatedManipulation {
                guard reader.available, let source = isolated.source, source.current(), reader.available,
                      let hit = source.hit(goal), reader.available else { return false }
                return !hit.namedControl && hit.motionIdentity == target
            }
            #endif
            return reader.sameHit(target, goal: goal, scope: scope)
        }
    }

    init(target: ManipulationBoundary.MotionIdentity, session: String, command: String,
         expiry: Double, frameDeadline: ContinuousClock.Instant,
         comparisonNow: @escaping () -> ContinuousClock.Instant = { .now },
         editorLimit: Duration = .seconds(30),
         sourceCurrent: @escaping @MainActor () -> Bool = { true },
         cacheCurrent: @escaping @MainActor () -> Bool = { true },
         pinCurrent: @escaping @MainActor () -> Bool) {
        reference = MotionReference(target)
        self.pinCurrent = pinCurrent
        self.comparisonNow = comparisonNow
        self.sourceCurrent = sourceCurrent
        self.cacheCurrent = cacheCurrent
        self.session = session
        self.command = command
        self.expiry = expiry
        self.editorLimit = min(editorLimit, .seconds(30))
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
        withinLimits && pinCurrent?() == true && withinLimits
    }

    package func acknowledge(_ event: BrainServerEvent, draft: UUID) -> Bool {
        let previous = phase
        phase = .spent
        defer { pinCurrent = nil }
        guard case .awaiting = previous, reference != nil, case .plannerResult("failed", _, let receipt?) = event,
              receipt.session == session, receipt.command == command, current else { return false }
        self.receipt = receipt
        phase = .acknowledged(draft, .now + editorLimit)
        return true
    }

    /// A comparison consumes the reference before any blocking read, including on failure.
    package func request(_ text: String, typed: Bool, draft: UUID,
                         authorityCurrent: @MainActor () -> Bool, compare: (MotionReference) -> Bool) -> Bool {
        let previous = phase
        phase = .spent
        let original = reference
        reference = nil
        pinCurrent = nil
        guard case .acknowledged(let old, let deadline) = previous, old != draft, typed,
              Self.matches(text), let original else { return false }
        let matched = MotionComparison.bounded(start: comparisonNow(), until: deadline) {
            comparisonCurrent(authorityCurrent) && compare(original) && comparisonCurrent(authorityCurrent)
        }
        guard matched else { return false }
        phase = .reviewing(deadline)
        return true
    }

    package var reviewDeadline: ContinuousClock.Instant? {
        guard case .reviewing(let deadline) = phase else { return nil }
        return deadline
    }

    package func reviewCurrent(authorityCurrent: @MainActor () -> Bool, windowCurrent: () -> Bool) -> Bool {
        guard let reviewDeadline, Date().timeIntervalSince1970 < expiry else { return false }
        return MotionComparison.bounded(until: reviewDeadline) {
            windowCurrent() && comparisonCurrent(authorityCurrent) && Date().timeIntervalSince1970 < expiry
        }
    }

    package func checkConnection(_ connection: BrainConnection) async -> Bool {
        guard let receipt, let deadline = reviewDeadline, cacheCurrent(), Date().timeIntervalSince1970 < expiry else { return false }
        self.receipt = nil
        guard await connection.checkMotion(receipt, until: deadline) else { return false }
        guard reviewDeadline == deadline, cacheCurrent(), .now < deadline,
              Date().timeIntervalSince1970 < expiry else { return false }
        checked = receipt
        return true
    }

    package private(set) var delivering: UUID?

    package func writerCurrent(_ gate: LiveExecutionAuthority, revision: UInt64) -> Bool {
        guard let delivering else { return gate.motionComparisonCurrent(revision: revision, command: command) }
        return gate.activeRevision == revision && !gate.takeoverVetoed &&
            gate.stopTimingSnapshot().stopRequestedAt == nil &&
            gate.allowsCommittedWrite(revision: revision, commandID: delivering.uuidString)
    }

    package func reviewMove(connection: BrainConnection, broker: ExecutionBroker, original: UUID,
                            gate: LiveExecutionAuthority, visibility: MotionVisibility, current: @MainActor () -> Bool,
                            decide: @MainActor (ActionConfirmation, MotionPlacement) async -> Bool,
                            capture: @MainActor () async -> Bool, compare: @MainActor () -> Bool,
                            pointer: MotionPointer) async -> DraftCorrectionReview.Outcome? {
        let prior = checked
        checked = nil
        guard let prior, let destination, let deadline = reviewDeadline,
              let revision = gate.activeRevision else { return nil }
        func hitCurrent(until expiry: ContinuousClock.Instant) -> Bool {
            MotionComparison.bounded(until: expiry) {
                guard let limit = MotionComparison.deadline, current(), .now < limit else { return false }
                let reader = MotionAXReader(budget: .init(deadline: limit))
                reader.permitted = { [self] in
                    gate.motionComparisonCurrent(revision: revision, command: command) &&
                        broker.motionWriterCurrent(original) && cacheCurrent()
                }
                guard reader.available, visibility.unobscured(at: destination.goal, scope: destination.scope),
                      reader.available else { return false }
                return destination.sameHit(reader) && reader.available && current() && .now < limit
            }
        }
        guard hitCurrent(until: deadline) else { return nil }
        let placement = MotionPlacement(goal: destination.goal, bounds: destination.scope.bounds)
        guard await decide(destination.question, placement), current() else { return .notSent }
        let end = min(deadline, ContinuousClock.now + .seconds(BoundedMotionPolicy.maxAllowedCrossModalSkewSeconds))
        guard await capture(), .now < end, hitCurrent(until: end) else { return .notSent }
        let evidence = MotionEvidence(window: destination.scope.windowID, generation: destination.generation,
                                      deadline: end)
        guard let signed = await connection.signMotion(prior, evidence: evidence), let id = signed.id,
              current(), .now < end else { return .notSent }
        defer { signed.invalidate() }
        return await broker.moveOnce(original, command: command, request: evidence.id, approval: id) {
            let start: CGPoint? = MotionComparison.bounded(until: end) {
                guard current(), compare(), hitCurrent(until: end),
                      let limit = MotionComparison.deadline, .now < limit,
                      // A nonactivating panel can cover the goal during the AX walk without changing focus.
                      visibility.unobscured(at: destination.goal, scope: destination.scope),
                      .now < limit, !Task.isCancelled,
                      gate.motionComparisonCurrent(revision: revision, command: command),
                      broker.motionWriterCurrent(original), cacheCurrent() else { return nil }
                return pointer.post(destination) {
                    .now < limit && cacheCurrent() && signed.commit(id, gate: gate, revision: revision, original: command)
                }
            }
            guard let start else { return .notSent }
            delivering = id
            defer { delivering = nil }
            let arrived = await pointer.arrived(destination, from: start, until: end) {
                writerCurrent(gate, revision: revision) && broker.motionWriterCurrent(original) && cacheCurrent()
            }
            let exact = arrived && MotionComparison.bounded(until: end) { current() && cacheCurrent() }
            return gate.finishOnce(id, exact: exact, deadline: end) ? .verified : .uncertain
        }
    }

    package func finishReview() {
        checked = nil
        destination = nil
        if case .reviewing = phase { phase = .spent }
    }

    private func comparisonCurrent(_ authorityCurrent: @MainActor () -> Bool) -> Bool {
        guard let limit = MotionComparison.deadline else { return false }
        @MainActor func available() -> Bool { !Task.isCancelled && comparisonNow() < limit }
        // The output queue can advance during either consent or foreground AX reads.
        return available() && cacheCurrent() && sourceCurrent() && available() && cacheCurrent()
            && authorityCurrent() && cacheCurrent() && available()
    }

    package static func confirmation(for target: DesktopTarget) -> ActionConfirmation {
        ActionConfirmation(app: target.bundle, title: "Recheck the same target once",
            detail: "Take one new local screenshot of this shared window and check the accessible target, its parents and its bounds.",
            reason: "This check sends no data and does not authorize moving or clicking the pointer.",
            everyday: true)
    }

    package static func matches(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "move the pointer to that same target"
    }
}

/// Actor-confined. A reply can reach the reader before the send resumes.
final class MotionCheck {
    let receipt: MotionReceipt
    let completion: CheckedContinuation<Bool, Never>
    var move: SignedMotion?
    var sent = false
    var matched = false
    var timeout: Task<Void, Never>?

    init(receipt: MotionReceipt, completion: CheckedContinuation<Bool, Never>) {
        self.receipt = receipt
        self.completion = completion
    }

    func accepts(_ message: URLSessionWebSocketTask.Message, token: String) -> Bool {
        guard !matched, case .string(let text) = message,
              let envelope = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              Set(envelope.keys) == ["type", "id", "session", "ts", "data"],
              envelope["type"] as? String == (move == nil ? "motion.checked" : "motion.signed"),
              envelope["session"] as? String == receipt.session,
              let frame = envelope["id"] as? String, frame.wholeMatch(of: /[0-9a-f]{16}/) != nil,
              let timestamp = envelope["ts"] as? NSNumber, CFGetTypeID(timestamp) != CFBooleanGetTypeID(),
              let data = envelope["data"] as? [String: Any] else { return false }
        if let move { return move.accept(data, receipt: receipt, token: token) }
        guard data.count == 2,
              data["request_id"] as? String == receipt.request,
              let result = data["matched"] as? NSNumber, CFGetTypeID(result) == CFBooleanGetTypeID()
        else { return false }
        return result.boolValue
    }
}
