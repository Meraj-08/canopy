import CryptoKit
import Foundation

/// One command in Command.to_wire format. No execution from task summaries or planner text.
public struct DesktopAction: Decodable, Sendable, Equatable {
    public struct Arguments: Decodable, Sendable, Equatable {
        public let text, value, keys, target, app, position, button, expect: String?
        public let x, y, dx, dy, count, ms: Int?
        public let modifiers, dest_app, display, dest_display, canvas_op, points, operation: String?
        let item, new_name, destination, payload: String?
        let save_stamp: String?
        var everydayFields: [String?] { [item, new_name, destination, payload] }

        /// The Brain can only raise the risk. "required" is the one known value.
        public let review: String?
        let repeat_index, repeat_total: RepeatField?
        var hasRepeat: Bool { repeat_index != nil || repeat_total != nil }
        var hasExtendedManipulation: Bool {
            modifiers != nil || dest_app != nil || display != nil || dest_display != nil ||
                canvas_op != nil || points != nil || operation != nil
        }
    }

    /// Preserve the signed representation even for an invalid display value.
    enum RepeatField: Decodable, Sendable, Equatable {
        case integer(Int), invalid(String)

        init(from decoder: Decoder) throws {
            let field = try decoder.singleValueContainer()
            if let value = try? field.decode(Bool.self) { self = .invalid(value ? "True" : "False") }
            else if let value = try? field.decode(Int.self) { self = .integer(value) }
            else if let value = try? field.decode(String.self) { self = .invalid(value) }
            else { self = .invalid(String(try field.decode(Double.self))) }
        }

        var number: Int? {
            if case .integer(let value) = self { return value }
            return nil
        }

        var signed: String {
            switch self {
            case .integer(let value): String(value)
            case .invalid(let text): text
            }
        }
    }
    public let id: String
    public let kind: String
    public let args: Arguments
    public let element: Int?
    public let permit: DispatchPermitToken?
    public let actionProof: String?
    var referenceOwner: ReferenceOwner? = nil

    // Match PermitIssuer.action_proof. Byte lengths distinguish nil, empty,
    // embedded separators and multi-byte Hindi text without JSON normalization.
    func signedContent(signature: String, includeRepeat: Bool = true) -> Data {
        var data = Data("canopy action\n".utf8)
        var values: [String?] = [signature, kind, element.map(String.init), args.text,
                                args.value, args.keys, args.target, args.app, args.position,
                                args.button, args.expect]
        for number in [args.x, args.y, args.dx, args.dy, args.count, args.ms] {
            values.append(number.map(String.init))
        }
        // Appended only when present, so every older command keeps its proof.
        if let review = args.review { values.append(review) }
        if includeRepeat && args.hasRepeat {
            values.append(contentsOf: ["repeat", args.repeat_index?.signed, args.repeat_total?.signed])
        }
        if args.hasExtendedManipulation {
            values.append(contentsOf: [
                "manip", args.modifiers, args.dest_app, args.display, args.dest_display,
                args.canvas_op, args.points, args.operation
            ])
        }
        if kind == "everyday" { values.append(contentsOf: args.everydayFields) }
        if let stamp = args.save_stamp { values += ["textedit-save", stamp] }
        for value in values {
            if let value {
                data.append(contentsOf: "\(value.utf8.count):".utf8)
                data.append(contentsOf: value.utf8)
            } else {
                data.append(contentsOf: "-:".utf8)
            }
        }
        return data
    }

    enum CodingKeys: String, CodingKey {
        case id = "cmd_id"
        case referenceOwner = "reference_owner"
        case actionProof = "action_proof"
        case kind, args, element, permit
    }
}

public enum DispatchCertainty: String, Sendable {
    case notSent = "not_sent"
    case possiblySent = "possibly_sent"
    case observedEffect = "observed_effect"
    /// The app accepted the input. Whether it did what was wanted is unknown.
    case dispatched
}

public struct DesktopResult: Sendable, Equatable {
    public let ok: Bool
    public let verified: Bool
    public let message: String
    public let evidence: String
    public let retryable: Bool
    public let partialChange: Bool
    public let dispatchCertainty: DispatchCertainty
    /// Something in the app changed after a dispatched input. Not proof of the goal.
    public let changeObserved: Bool
    /// Local history may use these after a verified native archive. Never included in wire(id:).
    package internal(set) var mailArchiveCounts: MailArchiveCounts?
    var editStamp, appendedTo: String?
    var approved = false
    /// A stroke or drag stopped partway. Nothing read it back and nothing can undo it.
    private(set) var interruptedInput = false
    /// Only a partial change with a verified inverse settles the write it came from.
    var settledPartial: Bool { partialChange && !interruptedInput }
    /// Measured from sending the input to first seeing the app change. Nil when it was not measured.
    var appResponseMs: Double?

    init(ok: Bool, verified: Bool, message: String, evidence: String, retryable: Bool,
         partialChange: Bool = false, dispatchCertainty: DispatchCertainty = .possiblySent,
         changeObserved: Bool = false) {
        self.ok = ok
        self.verified = verified
        self.message = message
        self.evidence = evidence
        self.retryable = retryable
        self.partialChange = partialChange
        self.dispatchCertainty = dispatchCertainty
        self.changeObserved = changeObserved
    }

    /// Sent once and accepted, with no proof of the intended result.
    static func dispatched(_ evidence: String, changed: Bool) -> Self {
        .init(ok: true, verified: false, message: "Sent, not verified", evidence: evidence, retryable: false,
              dispatchCertainty: .dispatched, changeObserved: changed)
    }

    static func failure(_ message: String, retryable: Bool = false) -> Self {
        .init(ok: false, verified: false, message: message, evidence: "", retryable: retryable, partialChange: false)
    }

    static func refused(_ message: String, refresh: Bool = false) -> Self {
        .init(ok: false, verified: false, message: message, evidence: "", retryable: refresh,
              dispatchCertainty: .notSent)
    }

    /// The picture this step was decided from has been replaced. Nothing was sent.
    package static let pictureChanged = refused("The shared window changed before this step. Look again.", refresh: true)

    /// Refused before any input, and only because the observation was out of date.
    package var canLookAgain: Bool { !ok && retryable && dispatchCertainty == .notSent }

    static func inspection(_ evidence: String) -> Self {
        .init(ok: true, verified: true, message: "Verified", evidence: evidence, retryable: false,
              dispatchCertainty: .notSent)
    }

    static func success(_ evidence: String) -> Self {
        .init(ok: true, verified: true, message: "Verified", evidence: evidence, retryable: false,
              dispatchCertainty: .observedEffect)
    }

    /// A separate, trusted deferred decision is required. Compare the complete
    /// result before wire conversion so no approval or effect metadata survives.
    package var isCleanUnsentResult: Bool { self == .refused(message) }

    /// Only after the native history retains a verified inverse of a partial placement.
    static func partialPlacement(_ message: String) -> Self {
        .init(ok: false, verified: false, message: message, evidence: "", retryable: false, partialChange: true)
    }

    /// Some input was posted before the gesture stopped, so the target may be partly changed.
    static func interruptedInput(_ reason: String, steps: Int, released: Int) -> Self {
        let letGo = released > 0 ? " and Pip let go of the pointer and keys" : ""
        var result = Self(ok: false, verified: false,
            message: "\(reason) Stopped after \(steps) input step\(steps == 1 ? "" : "s")\(letGo). Check the window.",
            evidence: "", retryable: false, partialChange: true)
        result.interruptedInput = true
        return result
    }

    func wire(id: String, declinedDraft: DesktopAction? = nil) -> [String: Any] {
        var data: [String: Any] = [
            "cmd_id": id, "ok": ok, "verified": verified, "message": message, "evidence": evidence,
            "retryable": retryable, "partial_change": partialChange, "dispatch_certainty": dispatchCertainty.rawValue
        ]
        if dispatchCertainty == .dispatched { data["change_observed"] = changeObserved }
        if verified, dispatchCertainty == .observedEffect, let editStamp {
            data["edit_stamp"] = editStamp
            if let appendedTo { data["appended_to"] = appendedTo }
        }
        // A card decision identifies a refusal only. It conveys no target or approval.
        if let draft = declinedDraft, draft.id == id, ["type", "ax_set"].contains(draft.kind),
           draft.args.expect == "new_document", draft.args.review == "required", isCleanUnsentResult {
            data["decision"] = "draft_declined"
        }
        if approved { data["approved"] = true }
        if let appResponseMs { data["app_response_ms"] = (appResponseMs * 10).rounded() / 10 }
        return data
    }
}

extension LocalPermitGuard {
    /// Matches safety.PermitIssuer. Authenticate before adding anything to the replay cache.
    mutating func authorize(_ action: DesktopAction, ownerToken: String, sessionID: String,
                            bundleID: String, now: Double, binding: CaptureGrantBinding? = nil, authority: LiveExecutionAuthority? = nil) -> Bool {
        guard let permit = action.permit, !ownerToken.isEmpty, !sessionID.isEmpty,
              !action.id.isEmpty, !permit.permitID.isEmpty,
              permit.cmdID == action.id, permit.sessionID == sessionID,
              !bundleID.isEmpty, bundleID != "*", permit.targetApp == bundleID,
              permit.issuedAt <= now + 1, now < permit.expiresAt, permit.signature.utf8.count == 64
        else { return false }
        if let binding {
            guard binding.isActionable,
                  permit.captureGeneration == binding.captureGeneration else {
                return false
            }
            if let expectedWin = binding.windowID, expectedWin != 0,
               permit.windowID != expectedWin {
                return false
            }
            if let expectedDisp = binding.displayID,
               permit.displayID != expectedDisp {
                return false
            }
            if let expectedScale = binding.displayScale {
                guard let permitScale = permit.displayScale,
                      abs(permitScale - expectedScale) <= 0.001 else {
                    return false
                }
            }
            if binding.mediaRequirement == .imageRequired, permit.frameSeq <= 0 {
                return false
            }
        }
        let expiry = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), permit.expiresAt)
        var payload = [permit.permitID, sessionID, action.id, bundleID, String(permit.frameSeq), expiry].joined(separator: "|")
        if permit.captureGeneration != nil || permit.windowID != nil || permit.displayID != nil || permit.displayScale != nil {
            let genPart = permit.captureGeneration.map(String.init) ?? ""
            let winPart = permit.windowID.map(String.init) ?? ""
            let dispPart = permit.displayID.map(String.init) ?? ""
            let scalePart = permit.displayScale.map {
                String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), $0)
            } ?? ""
            payload += "|\(genPart)|\(winPart)|\(dispPart)|\(scalePart)"
        }
        let key = SymmetricKey(data: Data(ownerToken.utf8))
        let expected = HMAC<SHA256>.authenticationCode(for: Data(payload.utf8), using: key)
        let proof = HMAC<SHA256>.authenticationCode(for: action.signedContent(signature: permit.signature), using: key)
        guard proof.map({ String(format: "%02x", $0) }).joined() == action.actionProof,
              expected.map({ String(format: "%02x", $0) }).joined() == permit.signature
        else { return false }
        func consume(_ local: inout LocalPermitGuard) -> Bool {
            guard case .success = local.verifyAndConsume(permit, expectedTarget: bundleID, now: now)
            else { return false }
            return true
        }
        if let authority { return authority.consume { consume(&self) } }
        return consume(&self)
    }
}
