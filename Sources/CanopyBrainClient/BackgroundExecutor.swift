import CoreGraphics
import Foundation

/// Tracks double-Esc within 1.0s to trigger an immediate hardware-priority kill-switch.
public struct KillSwitchMonitor: Sendable {
    public let windowSeconds: Double
    private var lastEscapeTime: Double?

    public init(windowSeconds: Double = 1.0) {
        self.windowSeconds = windowSeconds
    }

    /// Returns true when the second Escape press arrives inside `windowSeconds`.
    public mutating func registerEscape(at timestamp: Double) -> Bool {
        defer { lastEscapeTime = timestamp }
        guard let prev = lastEscapeTime else { return false }
        if (timestamp - prev) <= windowSeconds {
            lastEscapeTime = nil
            return true
        }
        return false
    }

    public mutating func reset() {
        lastEscapeTime = nil
    }
}

/// Client-side single-use permit verifier ensuring no command can execute twice or after expiry.
public struct LocalPermitGuard: Sendable {
    private var consumed: Set<String> = []
    private var revokedSessions: Set<String> = []

    public init() {}

    public mutating func revokeSession(_ sessionID: String) {
        revokedSessions.insert(sessionID)
    }

    public mutating func verifyAndConsume(_ permit: DispatchPermitToken, expectedTarget: String, now: Double) -> Result<Void, LocalPermitError> {
        if revokedSessions.contains(permit.sessionID) {
            return .failure(.sessionRevoked)
        }
        if consumed.contains(permit.permitID) {
            return .failure(.replayed)
        }
        if now > permit.expiresAt {
            return .failure(.expired)
        }
        if permit.targetApp != "*" && permit.targetApp.lowercased() != expectedTarget.lowercased() {
            return .failure(.targetMismatch(expected: expectedTarget, got: permit.targetApp))
        }
        consumed.insert(permit.permitID)
        return .success(())
    }
}

public enum LocalPermitError: Error, Sendable, Equatable {
    case sessionRevoked
    case replayed
    case expired
    case targetMismatch(expected: String, got: String)
}

/// Snapshot of a window's previous frame for instant reversible `undo`.
public struct WindowUndoSnapshot: Sendable, Equatable {
    public let appName: String
    public let previousFrame: CGRect
    public let timestamp: Double

    public init(appName: String, previousFrame: CGRect, timestamp: Double) {
        self.appName = appName
        self.previousFrame = previousFrame
        self.timestamp = timestamp
    }
}

public struct WindowUndoStack: Sendable {
    public let maxDepth: Int
    private var items: [WindowUndoSnapshot] = []

    public init(maxDepth: Int = 32) {
        self.maxDepth = maxDepth
    }

    public var count: Int { items.count }

    public mutating func push(_ snapshot: WindowUndoSnapshot) {
        items.append(snapshot)
        if items.count > maxDepth {
            items.removeFirst(items.count - maxDepth)
        }
    }

    public mutating func pop() -> WindowUndoSnapshot? {
        items.popLast()
    }

    public mutating func clear() {
        items.removeAll()
    }
}
