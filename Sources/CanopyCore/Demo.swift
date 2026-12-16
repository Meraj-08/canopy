import Foundation
import CoreGraphics

/// Permission-free fixture. A locked state transition models one semantic press.
public final class Demo: WindowDriver, @unchecked Sendable {
    private let lock = NSLock()
    private var state: Snapshot
    private let noOp: Bool

    public init(targets: [Target], selected: String = "Birch", noOp: Bool = false) {
        self.noOp = noOp
        state = Snapshot(window: "demo", targets: targets, selectedID: "note." + selected.lowercased(),
                         selectedTitle: selected)
    }

    public func observe() -> Snapshot { lock.withLock { state } }

    public func press(_ target: Target, in snapshot: Snapshot, permit: DispatchPermit) throws {
        try lock.withLock {
            guard snapshot == state, state.targets.contains(target), permit.consume() else {
                throw CancellationError()
            }
            if !noOp {
                state = Snapshot(window: snapshot.window, targets: snapshot.targets,
                                 selectedID: target.id, selectedTitle: target.title)
            }
        }
    }
}
