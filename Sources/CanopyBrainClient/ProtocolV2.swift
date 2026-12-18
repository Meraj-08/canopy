import CryptoKit
import Foundation

public enum BrainExecutionMode: String, Codable, CaseIterable, Sendable {
    case dryRun = "dry-run"
    case guide = "guide"
    case background = "background"
    case drive = "drive"
}

public enum MediaFrameKind: UInt8, Sendable {
    case screenFrame = 1 // JPEG client -> brain
    case audioIn = 2     // PCM16 24kHz mono client -> brain
    // Kind 3 (legacy reply audio) is reserved, never encoded or accepted.
}

public struct BinaryMediaFrame: Sendable, Equatable {
    public static let headerByteCount = 13 // uint8 kind + float64 ts + uint32 seq (big-endian)

    public let kind: MediaFrameKind
    public let timestamp: Double
    public let seq: UInt32
    public let payload: Data

    public init(kind: MediaFrameKind, timestamp: Double, seq: UInt32, payload: Data) {
        self.kind = kind
        self.timestamp = timestamp
        self.seq = seq
        self.payload = payload
    }

    public func encode() -> Data {
        var data = Data(capacity: Self.headerByteCount + payload.count)
        data.append(kind.rawValue)
        var tsBits = timestamp.bitPattern.bigEndian
        withUnsafeBytes(of: &tsBits) { data.append(contentsOf: $0) }
        var seqBE = seq.bigEndian
        withUnsafeBytes(of: &seqBE) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }

    public static func decode(_ raw: Data) throws -> BinaryMediaFrame {
        guard raw.count >= headerByteCount else {
            throw BrainProtocolError.truncatedFrame(raw.count)
        }
        guard let kind = MediaFrameKind(rawValue: raw[raw.startIndex]) else {
            throw BrainProtocolError.unknownMediaKind(raw[raw.startIndex])
        }
        let tsStart = raw.index(raw.startIndex, offsetBy: 1)
        let seqStart = raw.index(raw.startIndex, offsetBy: 9)
        let payloadStart = raw.index(raw.startIndex, offsetBy: 13)

        var tsBits: UInt64 = 0
        _ = withUnsafeMutableBytes(of: &tsBits) { raw.copyBytes(to: $0, from: tsStart..<seqStart) }
        let timestamp = Double(bitPattern: UInt64(bigEndian: tsBits))

        var seqBE: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &seqBE) { raw.copyBytes(to: $0, from: seqStart..<payloadStart) }
        let seq = UInt32(bigEndian: seqBE)

        return BinaryMediaFrame(
            kind: kind,
            timestamp: timestamp,
            seq: seq,
            payload: Data(raw[payloadStart...])
        )
    }
}

public enum BrainProtocolError: Error, LocalizedError, Sendable, Equatable {
    case truncatedFrame(Int)
    case unknownMediaKind(UInt8)
    case invalidEnvelope(String)

    public var errorDescription: String? {
        switch self {
        case .truncatedFrame(let count): "Media frame too short (\(count) bytes)."
        case .unknownMediaKind(let raw): "Unknown media frame kind: \(raw)."
        case .invalidEnvelope(let detail): "Invalid protocol envelope: \(detail)"
        }
    }
}

public enum OwnerProof {
    private static let prefix = "canopy owner app\n"

    public static func sign(token: String, nonce: String) -> String {
        let key = SymmetricKey(data: Data(token.utf8))
        let message = Data((prefix + nonce).utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    public static func verify(token: String, nonce: String, proof: String) -> Bool {
        guard !token.isEmpty, !nonce.isEmpty, proof.count == 64 else { return false }
        let expected = sign(token: token, nonce: nonce)
        return expected == proof.lowercased()
    }
}

public struct DispatchPermitToken: Codable, Sendable, Equatable {
    public let permitID: String
    public let sessionID: String
    public let cmdID: String
    public let targetApp: String
    public let frameSeq: Int
    public let issuedAt: Double
    public let expiresAt: Double
    public let signature: String

    enum CodingKeys: String, CodingKey {
        case permitID = "permit_id"
        case sessionID = "session_id"
        case cmdID = "cmd_id"
        case targetApp = "target_app"
        case frameSeq = "frame_seq"
        case issuedAt = "issued_at"
        case expiresAt = "expires_at"
        case signature
    }

    public init(
        permitID: String,
        sessionID: String,
        cmdID: String,
        targetApp: String,
        frameSeq: Int,
        issuedAt: Double,
        expiresAt: Double,
        signature: String
    ) {
        self.permitID = permitID
        self.sessionID = sessionID
        self.cmdID = cmdID
        self.targetApp = targetApp
        self.frameSeq = frameSeq
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.signature = signature
    }
}

public struct AXElementSnapshot: Codable, Sendable, Equatable {
    public let ref: Int
    public let role: String
    public let label: String
    public let frame: [Double] // [x, y, w, h]
    public let enabled: Bool
    public let focused: Bool
    public let secure: Bool
    public let value: String?

    public init(
        ref: Int,
        role: String,
        label: String,
        frame: [Double],
        enabled: Bool = true,
        focused: Bool = false,
        secure: Bool = false,
        value: String? = nil
    ) {
        self.ref = ref
        self.role = role
        self.label = label
        self.frame = frame
        self.enabled = enabled
        self.focused = focused
        self.secure = secure
        // Security invariant: never retain a value for secure text fields.
        self.value = secure ? nil : value
    }
}

public struct BudgetReport: Codable, Sendable, Equatable {
    public let calls: Int
    public let inputTokens: Int
    public let outputTokens: Int
    public let spentUSD: Double
    public let maxUSD: Double
    public let remainingUSD: Double

    enum CodingKeys: String, CodingKey {
        case calls
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case spentUSD = "spent_usd"
        case maxUSD = "max_usd"
        case remainingUSD = "remaining_usd"
    }
}
