import Foundation
import os

/// Metadata only. No edit lease, AX objects, content or resume identifier.
package struct DraftReview: Sendable, Equatable {
    let id, turn: UUID
    let task, command: String
    // Process-local rejection only. A collision refuses the correction.
    let declinedHash: Int
    let fresh: DocumentBlankness.Scan
    let display: UInt32
    let expires: ContinuousClock.Instant
    let permitExpiry: Double

    // Only called after native permit/proof verification and successful creation.
    static func verifiedTask(_ creation: DesktopAction) -> String? {
        guard creation.kind == "new_document", creation.permit?.cmdID == creation.id,
              let task = taskID(in: creation.id),
              creation.referenceOwner.map({ $0.task_id == task }) ?? true else { return nil }
        return task
    }

    static func taskID(in id: String) -> String? {
        guard let match = id.wholeMatch(of: /draft-(task_[0-9a-f]{8})-[0-9a-f]{32}-([0-9]{4}|[1-9][0-9]{4,})/),
              match.2 != "0000" else { return nil }
        return String(match.1)
    }

    var current: Bool {
        !Task.isCancelled && .now < expires && Date().timeIntervalSince1970 < permitExpiry
    }

    func wire(_ observation: DesktopObservation, binding: CaptureGrantBinding) -> [String: Any]? {
        guard current, fresh.origin.draftTaskID == task, observation.documentBlankness == nil,
              observation.scopeID == fresh.origin.scopeID, observation.bundleID == "com.apple.TextEdit",
              observation.scanStatus == "complete", observation.layer == nil,
              binding.isActionable, binding.mediaRequirement == .axSufficient,
              binding.windowID == fresh.origin.windowID, binding.captureGeneration == fresh.generation,
              binding.displayID == display, display > 0,
              let editor = observation.focusedEditor, editor.role == "AXTextArea",
              editor.ref == fresh.fieldRef, (1...Int(Int32.max)).contains(editor.ref),
              editor.value?.isEmpty != false,
              Set(observation.elements.map(\.ref)).count == observation.elements.count else { return nil }
        return ["review_id": id.uuidString, "creation_cmd_id": fresh.origin.creationID, "field_ref": editor.ref]
    }

    private func flag(_ value: Any?, _ expected: Bool) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue == expected
    }

    var receipt: [String: String] {
        ["session_id": fresh.origin.sessionID, "task_id": task, "creation_cmd_id": fresh.origin.creationID,
         "review_id": id.uuidString, "declined_cmd_id": command]
    }

    func matches(_ text: String) -> Bool {
        let origin = fresh.origin
        guard current, let envelope = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              envelope["session"] as? String == origin.sessionID, envelope["type"] as? String == "task.updated",
              let data = envelope["data"] as? [String: Any], data["route"] as? String == "planner",
              let terminal = data["task"] as? [String: Any], terminal["task_id"] as? String == task,
              terminal["mode"] as? String == "drive", terminal["status"] as? String == "declined",
              data["draft_decline"] as? [String: String] == receipt,
              let results = data["results"] as? [[String: Any]], (2...3).contains(results.count),
              Set(results.compactMap { $0["cmd_id"] as? String }).count == results.count,
              let last = results.last, last["cmd_id"] as? String == command,
              Set(last.keys) == ["cmd_id", "status", "ok", "reason", "retryable", "dispatch_certainty", "dispatched"],
              last["status"] as? String == "declined", last["dispatch_certainty"] as? String == "not_sent",
              flag(last["ok"], false), flag(last["retryable"], false), flag(last["dispatched"], true),
              last["reason"] is String, results.dropLast().last?["cmd_id"] as? String == origin.creationID
        else { return false }
        // "dispatched" records dispatch to the desktop, not delivery to TextEdit.
        return results.dropLast().allSatisfy {
            $0["status"] as? String == "verified" && $0["dispatch_certainty"] as? String == "observed_effect"
                && flag($0["ok"], true) && flag($0["dispatched"], true)
        }
    }
}

/// Owned by one connection reader. Every frame takes the prior state, even if
/// malformed, filtered from the event stream or unrelated to the current card.
enum DraftExchange {
    case idle
    case editing(String, String)
    case scanned(DraftReview, String)
    case refused(DraftReview)

    var pending: Bool {
        if case .idle = self { return false }
        return true
    }

    mutating func begin(_ action: DesktopAction) {
        guard action.args.expect == "new_document", action.args.review == "required",
              let proof = action.actionProof else { self = .idle; return }
        self = .editing(action.id, proof)
    }

    mutating func outgoing(type: String, data: inout [String: Any], observation: DesktopObservation?,
                           binding: CaptureGrantBinding?, declined: DesktopAction?, session: String?,
                           revision: UInt64?) {
        let prior = self
        self = .idle
        switch prior {
        case .editing(let command, let proof):
            guard type == "ax.elements", let observation, let binding, let review = observation.draftReview,
                  review.command == command, data["cmd_id"] as? String == command,
                  review.fresh.origin.sessionID == session, review.fresh.origin.revision == revision,
                  let wire = review.wire(observation, binding: binding) else { return }
            data["draft_review"] = wire
            self = .scanned(review, proof)
        case .scanned(let review, let proof):
            guard type == "action.result", review.current, review.fresh.origin.sessionID == session,
                  review.fresh.origin.revision == revision, declined?.actionProof == proof,
                  data["cmd_id"] as? String == review.command, data["decision"] as? String == "draft_declined"
            else { return }
            self = .refused(review)
        default: break
        }
    }

    mutating func receive(_ text: String, session: String?, revision: UInt64?) -> DraftReview? {
        defer { self = .idle }
        guard case .refused(let review) = self, review.fresh.origin.sessionID == session,
              review.fresh.origin.revision == revision, review.matches(text) else { return nil }
        return review
    }
}

/// One comparison attempt. Only a matched Brain reply can trigger a second
/// read of the same editor. Neither read confers authority to edit.
@MainActor
package final class DraftComparison {
    package let expires: ContinuousClock.Instant
    struct Match: Sendable {
        let request = DraftRequest()
        let review: DraftReview
        let deadline: ContinuousClock.Instant

        fileprivate init(_ review: DraftReview, deadline: ContinuousClock.Instant) {
            self.review = review
            self.deadline = deadline
        }

        var current: Bool { request.current && review.current && .now < deadline }

        func isCurrent(for gate: LiveExecutionAuthority) -> Bool {
            gate.mode == .drive && !gate.takeoverVetoed && !gate.hasUnresolvedWrite &&
                gate.stopTimingSnapshot().stopRequestedAt == nil &&
                gate.activeRevision == review.fresh.origin.revision && current
        }
    }

    private let review: DraftReview
    private enum Phase { case ready, matched(String), spent }
    private var phase = Phase.ready
    private let check: () -> Bool

    init<Handle: Equatable>(review: DraftReview, window: Handle, field: Handle,
                            read: @escaping () -> (Handle, [Handle])?) {
        self.review = review
        // The original permit may end before the ten-second decline window.
        let remaining = max(0, review.permitExpiry - Date().timeIntervalSince1970)
        expires = min(review.expires, .now + .seconds(min(10, remaining)))
        check = {
            guard review.current, let (freshWindow, fields) = read() else { return false }
            return freshWindow == window && fields == [field] && review.current
        }
    }

    package func consume(_ replacement: Substring) -> Bool {
        let prior = phase
        phase = .spent
        guard case .ready = prior, replacement.hashValue != review.declinedHash,
              .now < expires, check(), .now < expires else { return false }
        phase = .matched(String(replacement))
        return true
    }

    func takeMatch() -> Match? {
        defer { phase = .spent }
        guard case .matched = phase, review.current, .now < expires else { return nil }
        return Match(review, deadline: expires)
    }

    package func confirmBlank(on connection: BrainConnection,
                              current: @MainActor () -> Bool) async -> DraftCorrectionReview? {
        guard case .matched(let literal) = phase, let match = takeMatch(),
              let gate = connection.authority else { return nil }
        @MainActor func valid() -> Bool { current() && match.isCurrent(for: gate) }
        guard valid(), await connection.checkDraft(match), valid(), check(), valid() else { return nil }
        return DraftCorrectionReview(match, gate, literal, check)
    }
}

/// The ordered reader can retire the question without holding its text or AX handles.
final class DraftRequest: Sendable {
    let id = UUID().uuidString.lowercased()
    private let live = OSAllocatedUnfairLock(initialState: true)
    var current: Bool { live.withLock { $0 } }
    func invalidate() { live.withLock { $0 = false } }
}

/// Only the authenticated check can create this continuation. Finishing
/// review can offer a separate question, but cannot submit an answer.
@MainActor
package final class DraftCorrectionReview {
    private let match: DraftComparison.Match
    private let gate: LiveExecutionAuthority
    private var check: (() -> Bool)?
    package let literal: String
    package var windowID: UInt32 { match.review.fresh.origin.windowID }
    package var deadline: ContinuousClock.Instant { match.deadline }
    private var approval: DraftCorrectionApproval?
    package var insertionID: UUID? { approval?.id }
    package var current: Bool { (check != nil || approval != nil) && match.isCurrent(for: gate) }

    fileprivate init(_ match: DraftComparison.Match, _ gate: LiveExecutionAuthority,
                     _ literal: String, _ check: @escaping () -> Bool) {
        self.match = match
        self.gate = gate
        self.literal = literal
        self.check = check
    }

    package func invalidate() {
        check = nil
        approval?.cancel()
        approval = nil
        match.request.invalidate()
    }

    package func finishReview(on executor: DesktopActionExecutor?, revision: UUID,
                              current: @escaping @MainActor () -> Bool) -> Bool {
        guard let check else { return false }
        self.check = nil
        guard current(), match.isCurrent(for: gate), check(), current(), match.isCurrent(for: gate) else {
            invalidate()
            return false
        }
        // Keep the comparison's original target alive until the executor
        // takes it. Never derive a new request ID from the approval card.
        if let executor, let request = UUID(uuidString: match.request.id) {
            approval = withExtendedLifetime(check) {
                executor.takeDraftCorrection(match, request: request, revision: revision,
                                             replacement: literal, current: current)
            }
        }
        if approval == nil { invalidate() }
        return true
    }

    package enum Outcome { case notSent, verified, uncertain }

    package func insertOnce(id: UUID, revision: UUID, displayed: String) -> Outcome {
        defer { invalidate() }
        guard let approval, let request = UUID(uuidString: match.request.id), current else { return .notSent }
        return approval.answer(id: id, request: request, revision: revision, replacement: displayed, approved: true)
    }
}

/// The ordered reader alone supplies the reply. A send acknowledgement alone
/// cannot complete the exchange, and the first unrelated frame retires it.
final class DraftCheck {
    var id: String { match.request.id }
    let match: DraftComparison.Match
    var review: DraftReview { match.review }
    let completion: CheckedContinuation<Bool, Never>
    var sent = false
    var matched = false
    var timeout: Task<Void, Never>?

    init(_ match: DraftComparison.Match, completion: CheckedContinuation<Bool, Never>) {
        self.match = match
        self.completion = completion
    }

    func accepts(_ message: URLSessionWebSocketTask.Message) -> Bool {
        guard !matched, case .string(let text) = message,
              let envelope = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              Set(envelope.keys) == ["type", "id", "session", "ts", "data"],
              envelope["type"] as? String == "draft.correction.checked",
              envelope["session"] as? String == review.fresh.origin.sessionID,
              let frame = envelope["id"] as? String, frame.wholeMatch(of: /[0-9a-f]{16}/) != nil,
              let timestamp = envelope["ts"] as? NSNumber, CFGetTypeID(timestamp) != CFBooleanGetTypeID(),
              let data = envelope["data"] as? [String: Any], data.count == 2,
              data["request_id"] as? String == id,
              let result = data["matched"] as? NSNumber, CFGetTypeID(result) == CFBooleanGetTypeID()
        else { return false }
        return result.boolValue
    }
}
