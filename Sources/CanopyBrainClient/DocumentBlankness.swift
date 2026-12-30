import Foundation

/// Evidence for the authenticated local planner only. No document contents, permit or approval.
struct DocumentBlankness: Equatable, Sendable {
    struct Origin: Equatable, Sendable {
        let sessionID: String
        let localTaskID: UUID
        let revision: UInt64
        let creationID: String
        let scopeID: UUID
        let windowID: UInt32
        var draftTaskID: String? = nil

        func matchesReview(prior: WindowCaptureScope, resolved: WindowCaptureScope, scope: UUID,
                           task: UUID, revision: UInt64?) -> Bool {
            windowID > 0 && windowID == prior.windowID && prior.bundle == "com.apple.TextEdit"
                && prior == resolved && scopeID == scope && localTaskID == task && self.revision == revision
        }
    }

    // Restoring a validated capture scope does not require creation evidence.
    static func restoredScope(prior: WindowCaptureScope, resolved: WindowCaptureScope?) -> WindowCaptureScope? {
        guard prior.windowID > 0, prior == resolved else { return nil }
        return resolved
    }

    /// Only the next observation can compare these objects. Never an edit target.
    struct Pending<Handle> {
        let editor: (window: Handle, field: Handle)
        let refusal: Refusal

        static func take(_ pending: inout Self?) -> Self? {
            defer { pending = nil }
            return pending
        }

        init?(editor: (window: Handle, field: Handle), before: Scan, taskID: String,
              commandID: String, expires: ContinuousClock.Instant, result: DesktopResult) {
            guard let refusal = Refusal(before: before, taskID: taskID, commandID: commandID,
                                        expires: expires, result: result) else { return nil }
            self.editor = editor
            self.refusal = refusal
        }
    }

    struct Scan: Equatable, Sendable {
        let origin: Origin
        let binding: UUID
        let generation: UInt64
        let fieldRef: Int
    }

    struct Refusal: Equatable, Sendable {
        let before: Scan
        let taskID: String
        let commandID: String
        let expires: ContinuousClock.Instant

        init?(before: Scan, taskID: String, commandID: String, expires: ContinuousClock.Instant,
              result: DesktopResult) {
            guard .now < expires, !result.approved, !taskID.isEmpty, !before.origin.sessionID.isEmpty, !before.origin.creationID.isEmpty,
                  before.origin.windowID > 0, !commandID.isEmpty, commandID != before.origin.creationID,
                  result.canLookAgain, !result.verified, !result.partialChange,
                  !result.changeObserved, result.evidence.isEmpty else { return nil }
            self.before = before
            self.taskID = taskID
            self.commandID = commandID
            self.expires = expires
        }

        func matches(sessionID: String?, commandID: String?, now: ContinuousClock.Instant = .now) -> Bool {
            now < expires && sessionID == before.origin.sessionID && commandID == self.commandID
        }

        /// A reference is meaningful only inside its scan. The executor must
        /// also compare both retained AX objects before reading blankness.
        func checked(in scan: Scan, sameEditorIsBlank: () -> Bool) -> DocumentBlankness? {
            guard .now < expires, scan.origin == before.origin, scan.binding != before.binding,
                  scan.generation > before.generation, sameEditorIsBlank(), .now < expires else { return nil }
            return DocumentBlankness(refusal: self, fresh: scan)
        }
    }

    let refusal: Refusal
    let fresh: Scan

    /// This describes one observed refusal. It cannot substitute for another
    /// review, a signed command or the native check at the point of use.
    func wire(sessionID: String?, after commandID: String?, revision: UInt64?,
              observation: DesktopObservation, binding: CaptureGrantBinding) -> [String: Any]? {
        guard refusal.matches(sessionID: sessionID, commandID: commandID),
              revision == fresh.origin.revision, observation.bundleID == "com.apple.TextEdit",
              observation.scanStatus == "complete", observation.layer == nil,
              observation.scopeID == fresh.origin.scopeID,
              binding.isActionable, binding.captureGeneration == fresh.generation,
              binding.windowID == fresh.origin.windowID,
              let editor = observation.focusedEditor, editor.role == "AXTextArea",
              editor.ref == fresh.fieldRef, editor.ref > 0,
              observation.elements.filter({ $0.ref == editor.ref }).count == 1 else { return nil }
        return ["task_id": refusal.taskID, "creation_cmd_id": fresh.origin.creationID,
                "rejected_cmd_id": refusal.commandID, "scope_id": fresh.origin.scopeID.uuidString,
                "window_id": fresh.origin.windowID, "capture_generation": fresh.generation,
                "field_ref": fresh.fieldRef, "observation_binding": fresh.binding.uuidString]
    }

    private init(refusal: Refusal, fresh: Scan) {
        self.refusal = refusal
        self.fresh = fresh
    }
}
