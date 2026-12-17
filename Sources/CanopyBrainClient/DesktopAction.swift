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

    enum CodingKeys: String, CodingKey {
        case id = "cmd_id"
        case kind, args, element, permit
    }
}

public struct DesktopResult: Sendable, Equatable {
    public let ok: Bool
    public let verified: Bool
    public let message: String
    public let evidence: String
    public let retryable: Bool

    static func failure(_ message: String, retryable: Bool = false) -> Self {
        .init(ok: false, verified: false, message: message, evidence: "", retryable: retryable)
    }

    static func success(_ evidence: String) -> Self {
        .init(ok: true, verified: true, message: "Verified", evidence: evidence, retryable: false)
    }
}

extension LocalPermitGuard {
    /// Matches safety.PermitIssuer. Authenticate before adding anything to the replay cache.
    mutating func authorize(_ action: DesktopAction, ownerToken: String, sessionID: String,
                            bundleID: String, now: Double) -> Bool {
        guard let permit = action.permit, !ownerToken.isEmpty, !sessionID.isEmpty,
              !action.id.isEmpty, !permit.permitID.isEmpty,
              permit.cmdID == action.id, permit.sessionID == sessionID,
              !bundleID.isEmpty, bundleID != "*", permit.targetApp == bundleID,
              permit.issuedAt <= now + 1, now < permit.expiresAt, permit.signature.utf8.count == 64
        else { return false }
        let expiry = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), permit.expiresAt)
        let payload = [permit.permitID, sessionID, action.id, bundleID, String(permit.frameSeq), expiry].joined(separator: "|")
        let key = SymmetricKey(data: Data(ownerToken.utf8))
        let expected = HMAC<SHA256>.authenticationCode(for: Data(payload.utf8), using: key)
        guard expected.map({ String(format: "%02x", $0) }).joined() == permit.signature,
              case .success = verifyAndConsume(permit, expectedTarget: bundleID, now: now)
        else { return false }
        return true
    }
}
