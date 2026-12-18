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

    // A typed CodingKeys container silently discards unknown targeting fields.
    private struct WireKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        kind = try fields.decode(String.self, forKey: .kind)
        element = try fields.decodeIfPresent(Int.self, forKey: .element)
        permit = try fields.decodeIfPresent(DispatchPermitToken.self, forKey: .permit)
        actionProof = try fields.decodeIfPresent(String.self, forKey: .actionProof)
        args = try fields.decode(Arguments.self, forKey: .args)
        if kind == "drag" {
            // Arguments ignores unknown keys, including unsigned x1/y1/x2/y2.
            let raw = try fields.decode([String: String].self, forKey: .args)
            let wire = try decoder.container(keyedBy: WireKey.self)
            let keys = Set(wire.allKeys.map(\.stringValue))
            let allowed = ["cmd_id", "kind", "element", "args", "permit", "action_proof", "line"]
            guard keys.isSubset(of: allowed), let element, (1...99999).contains(element),
                  raw.count == 1, let percent = args.value, let n = Int(percent),
                  (0...100).contains(n), String(n) == percent else {
                throw DecodingError.dataCorruptedError(forKey: .args, in: fields,
                                                       debugDescription: "Expected a slider reference and value only")
            }
            if keys.contains("line") {
                let line = try wire.decode(String.self, forKey: WireKey(stringValue: "line"))
                let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard parts.count == 3, parts[0].lowercased() == "drag", parts[1] == "#\(element)",
                      parts[2] == percent || parts[2] == percent + "%" else {
                    throw DecodingError.dataCorruptedError(forKey: .args, in: fields,
                                                           debugDescription: "Conflicting slider command")
                }
            }
            if permit != nil {
                let nested = try fields.nestedContainer(keyedBy: WireKey.self, forKey: .permit)
                guard nested.allKeys.allSatisfy({ DispatchPermitToken.CodingKeys(rawValue: $0.stringValue) != nil })
                else {
                    throw DecodingError.dataCorruptedError(forKey: .permit, in: fields,
                                                           debugDescription: "Unexpected slider permit field")
                }
            }
        }
    }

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

public struct DesktopResult: Sendable, Equatable {
    public let ok: Bool
    public let verified: Bool
    public let message: String
    public let evidence: String
    public let retryable: Bool
    public let partialChange: Bool
    var editEffect: String?
    // Opaque window identity and locally verified placement facts only.
    var windows: [String: [String]] = [:]

    init(ok: Bool, verified: Bool, message: String, evidence: String, retryable: Bool,
         partialChange: Bool = false) {
        self.ok = ok
        self.verified = verified
        self.message = message
        self.evidence = evidence
        self.retryable = retryable
        self.partialChange = partialChange
    }

    public static let interrupted = failure("Execution interrupted")

    static func failure(_ message: String, retryable: Bool = false) -> Self {
        .init(ok: false, verified: false, message: message, evidence: "", retryable: retryable, partialChange: false)
    }

    static func success(_ evidence: String) -> Self {
        .init(ok: true, verified: true, message: "Verified", evidence: evidence, retryable: false, partialChange: false)
    }

    /// Only after the native history retains a verified inverse of a partial placement.
    static func partialPlacement(_ message: String) -> Self {
        .init(ok: false, verified: false, message: message, evidence: "", retryable: false, partialChange: true)
    }

    func wire(id: String) -> [String: Any] {
        var data: [String: Any] = ["cmd_id": id, "ok": ok, "verified": verified, "message": message,
         "evidence": evidence, "retryable": retryable, "partial_change": partialChange]
        if let editEffect { data["edit_effect"] = editEffect }
        if !windows.isEmpty { data["windows"] = windows }
        return data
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
        let proof = HMAC<SHA256>.authenticationCode(for: action.signedContent(signature: permit.signature), using: key)
        guard proof.map({ String(format: "%02x", $0) }).joined() == action.actionProof,
              expected.map({ String(format: "%02x", $0) }).joined() == permit.signature,
              case .success = verifyAndConsume(permit, expectedTarget: bundleID, now: now)
        else { return false }
        return true
    }
}
