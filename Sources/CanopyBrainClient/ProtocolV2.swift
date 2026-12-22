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
    case voiceOut = 3    // PCM16 24kHz mono brain -> client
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

public enum MediaRequirement: String, Codable, Sendable, Equatable {
    case axSufficient = "ax_sufficient"
    case imageRequired = "image_required"
    case unavailable = "unavailable"
}

public enum CaptureInvalidationReason: String, Codable, Sendable, Equatable {
    case captureHeld = "capture_held"
    case scopeRevoked = "scope_revoked"
    case windowMoved = "window_moved"
    case displayScaleChanged = "display_scale_changed"
    case secureControlDetected = "secure_control_detected"
    case permissionDenied = "permission_denied"
    case windowAmbiguousOrMissing = "window_ambiguous_or_missing"
    case staleGeneration = "stale_generation"
}

public struct CaptureGrantBinding: Codable, Sendable, Equatable {
    public let captureGeneration: UInt64
    public let windowID: UInt32?
    public let displayID: UInt32?
    public let displayScale: Double?
    public let windowBounds: [Double]?
    public let isHeld: Bool
    public let isRevoked: Bool
    public let hasSecureControl: Bool
    public let mediaRequirement: MediaRequirement
    public let omissionReason: CaptureInvalidationReason?

    enum CodingKeys: String, CodingKey {
        case captureGeneration = "capture_generation"
        case windowID = "window_id"
        case displayID = "display_id"
        case displayScale = "display_scale"
        case windowBounds = "window_bounds"
        case isHeld = "is_held"
        case isRevoked = "is_revoked"
        case hasSecureControl = "has_secure_control"
        case mediaRequirement = "media_requirement"
        case omissionReason = "omission_reason"
    }

    public init(
        captureGeneration: UInt64,
        windowID: UInt32? = nil,
        displayID: UInt32? = nil,
        displayScale: Double? = nil,
        windowBounds: [Double]? = nil,
        isHeld: Bool = false,
        isRevoked: Bool = false,
        hasSecureControl: Bool = false,
        mediaRequirement: MediaRequirement = .axSufficient,
        omissionReason: CaptureInvalidationReason? = nil
    ) {
        self.captureGeneration = captureGeneration
        self.windowID = windowID
        self.displayID = displayID
        self.displayScale = displayScale
        self.windowBounds = windowBounds
        self.isHeld = isHeld
        self.isRevoked = isRevoked
        self.hasSecureControl = hasSecureControl
        self.mediaRequirement = mediaRequirement
        self.omissionReason = omissionReason
    }

    public var isActionable: Bool {
        !isHeld && !isRevoked && !hasSecureControl && mediaRequirement != .unavailable && omissionReason == nil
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
    public let captureGeneration: UInt64?
    public let windowID: UInt32?
    public let displayID: UInt32?
    public let displayScale: Double?

    enum CodingKeys: String, CodingKey {
        case permitID = "permit_id"
        case sessionID = "session_id"
        case cmdID = "cmd_id"
        case targetApp = "target_app"
        case frameSeq = "frame_seq"
        case issuedAt = "issued_at"
        case expiresAt = "expires_at"
        case signature
        case captureGeneration = "capture_generation"
        case windowID = "window_id"
        case displayID = "display_id"
        case displayScale = "display_scale"
    }

    public init(
        permitID: String,
        sessionID: String,
        cmdID: String,
        targetApp: String,
        frameSeq: Int,
        issuedAt: Double,
        expiresAt: Double,
        signature: String,
        captureGeneration: UInt64? = nil,
        windowID: UInt32? = nil,
        displayID: UInt32? = nil,
        displayScale: Double? = nil
    ) {
        self.permitID = permitID
        self.sessionID = sessionID
        self.cmdID = cmdID
        self.targetApp = targetApp
        self.frameSeq = frameSeq
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.signature = signature
        self.captureGeneration = captureGeneration
        self.windowID = windowID
        self.displayID = displayID
        self.displayScale = displayScale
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
    public let ambiguous: Bool?
    /// Set only in general sessions, next to `ambiguous`.
    public var sameLabel: AXSameLabel?

    enum CodingKeys: String, CodingKey {
        case ref, role, label, frame, enabled, focused, secure, value, ambiguous
        case sameLabel = "same_label"
    }

    public init(
        ref: Int,
        role: String,
        label: String,
        frame: [Double],
        enabled: Bool = true,
        focused: Bool = false,
        secure: Bool = false,
        value: String? = nil,
        ambiguous: Bool? = nil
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
        self.ambiguous = ambiguous
    }
}

public struct BudgetReport: Codable, Sendable, Equatable {
    public enum CostBasis: String, Codable, Sendable {
        case estimate, unknown
        case included = "included in your plan"
        case managed = "plan, extra charges possible"
    }

    public let costBasis: CostBasis?
    var isValid: Bool {
        calls >= 0 && inputTokens >= 0 && outputTokens >= 0 &&
        spentUSD.isFinite && spentUSD >= 0 && maxUSD.isFinite && maxUSD >= 0 &&
        remainingUSD.isFinite && remainingUSD <= maxUSD + 0.000001
    }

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
        case costBasis = "cost_basis"
    }
}
