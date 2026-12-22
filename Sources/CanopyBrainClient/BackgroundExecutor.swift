import AppKit
import ApplicationServices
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

public struct BackgroundMenuNode: Sendable, Equatable {
    public let id: String
    public let title: String
    public let role: String
    public let enabled: Bool
    public let isSecure: Bool
    public let inverseTitle: String?
    public let children: [BackgroundMenuNode]

    public init(
        id: String,
        title: String,
        role: String = "AXMenuItem",
        enabled: Bool = true,
        isSecure: Bool = false,
        inverseTitle: String? = nil,
        children: [BackgroundMenuNode] = []
    ) {
        self.id = id
        self.title = title
        self.role = role
        self.enabled = enabled
        self.isSecure = isSecure
        self.inverseTitle = inverseTitle
        self.children = children
    }
}

public enum BackgroundMenuNavigator {
    public static let maxSiblingsPerLevel = 128

    /// Traverses a menu tree along `path` with strict depth bounds, cycle detection,
    /// sibling ambiguity rejection, and enabled/security checks.
    public static func resolve(
        path: [String],
        in root: BackgroundMenuNode,
        requireEnabled: Bool = true
    ) -> Result<BackgroundMenuNode, NativeInputError> {
        guard (MenuPathRequest.minDepth...MenuPathRequest.maxDepth).contains(path.count) else {
            return .failure(.invalidBounds("Menu path depth out of bounds."))
        }
        var current = root
        var visited: Set<String> = [root.id]

        for (levelIndex, segment) in path.enumerated() {
            // Unwrap transparent AXMenu container when present between AXMenuBarItem / AXMenuItem levels.
            let containerChildren: [BackgroundMenuNode]
            if current.children.count == 1 && current.children[0].role == "AXMenu" {
                let menuNode = current.children[0]
                guard visited.insert(menuNode.id).inserted else {
                    return .failure(.invalidBounds("Cycle detected in menu hierarchy."))
                }
                containerChildren = menuNode.children
            } else {
                containerChildren = current.children
            }

            guard containerChildren.count <= maxSiblingsPerLevel else {
                return .failure(.invalidBounds("Menu level '\(current.title)' exceeds \(maxSiblingsPerLevel) entries."))
            }

            let matches = containerChildren.filter { $0.title == segment }
            guard let next = matches.first else {
                return .failure(.unsupportedControl("Menu item '\(segment)' not found under '\(current.title)'."))
            }
            guard matches.count == 1 else {
                return .failure(.ambiguousControl("Multiple menu entries match '\(segment)' at depth \(levelIndex)."))
            }
            guard visited.insert(next.id).inserted else {
                return .failure(.invalidBounds("Cycle detected at menu item '\(segment)'."))
            }
            guard !next.isSecure else {
                return .failure(.modalOrSecureBlocked("Refusing secure menu item '\(segment)'."))
            }
            if requireEnabled && !next.enabled {
                return .failure(.unsupportedControl("Menu item '\(segment)' is disabled."))
            }
            current = next
        }
        return .success(current)
    }
}
