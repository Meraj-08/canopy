import CryptoKit
import Foundation

/// One command in Command.to_wire format. No execution from task summaries or planner text.
public struct DesktopAction: Decodable, Sendable, Equatable {
    public struct Arguments: Decodable, Sendable, Equatable {
        public let text, value, keys, target, app, position, button, expect: String?
        public let x, y, dx, dy, count, ms: Int?
    }
    public let id: String
    public let kind: String
    public let args: Arguments
    public let element: Int?
    public let permit: DispatchPermitToken?
    public let actionProof: String?

    // Match PermitIssuer.action_proof. Byte lengths distinguish nil, empty,
    // embedded separators and multi-byte Hindi text without JSON normalization.
    func signedContent(signature: String) -> Data {
        var data = Data("canopy action\n".utf8)
        var values: [String?] = [signature, kind, element.map(String.init), args.text,
                                args.value, args.keys, args.target, args.app, args.position,
                                args.button, args.expect]
        for number in [args.x, args.y, args.dx, args.dy, args.count, args.ms] {
            values.append(number.map(String.init))
        }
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
        case actionProof = "action_proof"
        case kind, args, element, permit
    }
}

public enum DispatchCertainty: String, Sendable {
    case notSent = "not_sent"
    case possiblySent = "possibly_sent"
    case observedEffect = "observed_effect"
}

public struct DesktopResult: Sendable, Equatable {
    public let ok: Bool
    public let verified: Bool
    public let message: String
    public let evidence: String
    public let retryable: Bool
    public let partialChange: Bool
    public let dispatchCertainty: DispatchCertainty

    init(ok: Bool, verified: Bool, message: String, evidence: String, retryable: Bool,
         partialChange: Bool = false, dispatchCertainty: DispatchCertainty = .possiblySent) {
        self.ok = ok
        self.verified = verified
        self.message = message
        self.evidence = evidence
        self.retryable = retryable
        self.partialChange = partialChange
        self.dispatchCertainty = dispatchCertainty
    }

    static func failure(_ message: String, retryable: Bool = false) -> Self {
        .init(ok: false, verified: false, message: message, evidence: "", retryable: retryable, partialChange: false)
    }

    static func refused(_ message: String, refresh: Bool = false) -> Self {
        .init(ok: false, verified: false, message: message, evidence: "", retryable: refresh,
              dispatchCertainty: .notSent)
    }

    static func inspection(_ evidence: String) -> Self {
        .init(ok: true, verified: true, message: "Verified", evidence: evidence, retryable: false,
              dispatchCertainty: .notSent)
    }

    static func success(_ evidence: String) -> Self {
        .init(ok: true, verified: true, message: "Verified", evidence: evidence, retryable: false,
              dispatchCertainty: .observedEffect)
    }

    /// Only after the native history retains a verified inverse of a partial placement.
    static func partialPlacement(_ message: String) -> Self {
        .init(ok: false, verified: false, message: message, evidence: "", retryable: false, partialChange: true)
    }

    func wire(id: String) -> [String: Any] {
        ["cmd_id": id, "ok": ok, "verified": verified, "message": message,
         "evidence": evidence, "retryable": retryable, "partial_change": partialChange, "dispatch_certainty": dispatchCertainty.rawValue]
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
