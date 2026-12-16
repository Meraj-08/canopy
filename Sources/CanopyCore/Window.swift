import CoreGraphics
import Foundation

public struct Target: Equatable, Sendable {
    public let id: String
    public let title: String
    public let frame: CGRect

    public init(id: String, title: String, frame: CGRect) {
        self.id = id
        self.title = title
        self.frame = frame
    }
}

public struct Snapshot: Equatable, Sendable {
    public let window: String
    public let targets: [Target]
    public let selectedID: String
    public let selectedTitle: String

    public init(window: String, targets: [Target], selectedID: String, selectedTitle: String) {
        self.window = window
        self.targets = targets
        self.selectedID = selectedID
        self.selectedTitle = selectedTitle
    }
}

public protocol WindowDriver: Sendable {
    func observe() throws -> Snapshot
    func press(_ target: Target, in snapshot: Snapshot, permit: DispatchPermit) throws
}

/// The successful consume is the point of dispatch. Stop cannot retract an OS call.
public final class DispatchPermit: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var consumed = false
    private let expiry = ContinuousClock.now.advanced(by: .seconds(60))

    public init() {}
    public func cancel() { lock.withLock { cancelled = true } }
    public var isCancelled: Bool { lock.withLock { cancelled || .now >= expiry } }
    public var dispatched: Bool { lock.withLock { consumed } }
    public func consume() -> Bool {
        lock.withLock {
            guard !cancelled, !consumed, .now < expiry else { return false }
            consumed = true
            return true
        }
    }
}
