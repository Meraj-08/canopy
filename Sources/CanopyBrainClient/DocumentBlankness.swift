import Foundation

/// Local observation evidence only. No document contents, permit or approval.
struct DocumentBlankness: Equatable, Sendable {
    struct Origin: Equatable, Sendable {
        let sessionID: String
        let localTaskID: UUID
        let revision: UInt64
        let creationID: String
        let scopeID: UUID
        let windowID: UInt32
    }

    struct Scan: Equatable, Sendable {
        let origin: Origin
        let binding: UUID
        let generation: UInt64
        let fieldRef: Int
    }

    struct Refusal: Equatable, Sendable {
        let before: Scan
        let commandID: String

        init?(before: Scan, commandID: String, result: DesktopResult) {
            guard !before.origin.sessionID.isEmpty, !before.origin.creationID.isEmpty,
                  before.origin.windowID > 0, !commandID.isEmpty, commandID != before.origin.creationID,
                  result.canLookAgain, !result.verified, !result.partialChange,
                  !result.changeObserved, result.evidence.isEmpty else { return nil }
            self.before = before
            self.commandID = commandID
        }

        func matches(sessionID: String?, commandID: String?) -> Bool {
            sessionID == before.origin.sessionID && commandID == self.commandID
        }

        /// A reference is meaningful only inside its scan. The executor must
        /// also compare both retained AX objects before reading blankness.
        func checked(in scan: Scan, sameEditorIsBlank: () -> Bool) -> DocumentBlankness? {
            guard scan.origin == before.origin, scan.binding != before.binding,
                  scan.generation > before.generation, sameEditorIsBlank() else { return nil }
            return DocumentBlankness(refusal: self, fresh: scan)
        }
    }

    let refusal: Refusal
    let fresh: Scan
    private init(refusal: Refusal, fresh: Scan) {
        self.refusal = refusal
        self.fresh = fresh
    }
}
