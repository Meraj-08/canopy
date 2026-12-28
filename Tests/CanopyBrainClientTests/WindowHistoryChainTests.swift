import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

/// Synthetic window, approvals and readback. No AX queries, live permits or desktop writes.
/// WindowHistory alone determines which inverse exists and its destination.
@MainActor struct WindowHistoryChainTests {
    private static let start = CGRect(x: 300, y: 0, width: 600, height: 800)
    private static let middle = start.offsetBy(dx: -300, dy: 0)
    private static let end = middle.offsetBy(dx: 600, dy: 0)

    private struct Approval {
        let nonce = UUID()
        let action: DesktopAction
        let change: WindowHistory.Change
        let revision: UInt64
        let expires: Double
    }

    @MainActor private final class Fixture {
        let authority = LiveExecutionAuthority(mode: .background)
        var window = AXUIElementCreateApplication(100)
        var pid: pid_t = 100
        var launch = Date(timeIntervalSince1970: 42)
        var windowID: UInt32 = 7
        var session = "owner"
        var frame = start
        var displayID: UInt32 = 1
        var now = 0.0
        var active: UUID?
        var writes = 0
        var beforeWrite: (() -> Void)?
        var afterWrite: (() -> Void)?

        var display: WindowDisplay {
            let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
            return .init(cocoaBounds: bounds, visible: bounds, primaryTop: 800, id: displayID)
        }

        lazy var history = WindowHistory { [unowned self] in
            .init(displays: [self.display], focusedWindow: self.window)
        }

        func read() -> WindowHistory.Snapshot {
            .init(window: window, pid: pid, bundle: "test", frame: frame, launchedAt: launch, windowID: windowID)
        }

        init() throws {
            try #require(authority.admit(detector: nil))
            try move("move-A", position: "left")
            try #require(frame == middle)
            try move("move-B", position: "right")
            try #require(writes == 2 && frame == end)
        }

        func command(_ id: String, position: String, undo origin: String? = nil) throws -> DesktopAction {
            var args = ["app": "test", "position": position]
            args["value"] = origin
            let data = try JSONSerialization.data(withJSONObject: [
                "cmd_id": id, "kind": "move_window", "args": args
            ])
            return try JSONDecoder().decode(DesktopAction.self, from: data)
        }

        func move(_ id: String, position: String) throws {
            let action = try command(id, position: position)
            let target = try #require(WindowDisplay.resolveDestination(
                action.args.position ?? "", window: frame, displays: [display], pixelAligned: true
            )).frame
            let revision = try #require(authority.activeRevision)
            try #require(history.begin())
            defer { history.finish() }
            let before = read()
            try #require(apply(action, from: before, to: target, revision: revision))
            try #require(history.record(.init(originID: action.id, sessionID: session,
                                              before: before, after: read())))
        }

        func select(_ action: DesktopAction) -> WindowHistory.Change? {
            history.pending(originID: action.args.value, sessionID: session, window: window,
                            pid: pid, bundle: "test", frame: frame, launchedAt: launch, windowID: windowID)
        }

        func approve(_ origin: String) throws -> Approval? {
            let action = try command(UUID().uuidString, position: "undo", undo: origin)
            guard history.begin() else { return nil }
            defer { history.finish() }
            guard let revision = authority.activeRevision, !authority.hasUnresolvedWrite,
                  let change = select(action) else { return nil }
            let approval = Approval(action: action, change: change, revision: revision, expires: now + 30)
            active = approval.nonce
            return approval
        }

        func undo(_ approval: Approval) -> Bool {
            guard active == approval.nonce else { return false }
            active = nil
            guard now < approval.expires, history.begin() else { return false }
            defer { history.finish() }
            guard let change = select(approval.action),
                  change.after.identifies(approval.change.after),
                  change.applied == approval.change.applied, change.original == approval.change.original,
                  let approvedContext = approval.change.context,
                  change.context?.hasDisplays(approvedContext) == true else { return false }
            let previousWrites = writes
            guard apply(approval.action, from: change.after, to: change.original,
                        revision: approval.revision, expires: approval.expires) else {
                if writes != previousWrites { history.invalidate() }
                return false
            }
            history.restored()
            return true
        }

        // These same-size placements each have exactly one native move step.
        func apply(_ action: DesktopAction, from before: WindowHistory.Snapshot, to target: CGRect,
                   revision: UInt64, expires: Double = .infinity) -> Bool {
            let screen = display
            guard !authority.hasUnresolvedWrite,
                  authority.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 30,
                                         commandID: action.id) else { return false }
            let count = writes
            let completed = WindowPlacement.applySteps(from: before.frame, to: target, history: history) { step in
                beforeWrite?()
                let current = read()
                guard case .move(let point) = step, now < expires, before.identifies(current),
                      current.frame == before.frame, history.displaysUnchanged(),
                      !authority.hasUnresolvedWrite, authority.commitWrite() else { return false }
                writes += 1
                frame.origin = point
                afterWrite?()
                return true
            }
            let actual = read()
            let verified = completed && authority.isActive && history.displaysUnchanged()
                && before.identifies(actual) && actual.frame == target
                && WindowPlacement.verifyMove(requested: target, actual: actual.frame, original: before.frame,
                                              targetDisplay: screen, displays: [display]).isVerified
            let result = authority.endCommand(verified ? .success("verified") :
                (count == writes ? .refused("not sent") : .failure("uncertain")))
            return result.verified && !authority.hasUnresolvedWrite
        }
    }

    @Test func latestFirstWithSeparateApprovals() throws {
        let f = try Fixture()
        #expect(try f.approve("move-A") == nil)
        #expect(try f.approve("opaque-journal-id") == nil)
        let second = try #require(try f.approve("move-B"))
        #expect(second.action.id != second.change.originID)
        try #require(f.undo(second))
        #expect(f.frame == Self.middle && f.writes == 3 && f.history.hasRecordedPlacement)
        #expect(try f.approve("move-B") == nil)
        let first = try #require(try f.approve("move-A"))
        #expect(first.nonce != second.nonce && first.action.id != second.action.id)
        #expect(!f.undo(second))
        try #require(f.undo(first))
        #expect(f.frame == Self.start && f.writes == 4 && !f.history.hasRecordedPlacement)
        #expect(!f.undo(first))
    }

    @Test func interveningWriteInvalidatesBothEvenWithUnchangedGeometry() throws {
        let f = try Fixture()
        let approval = try #require(try f.approve("move-B"))
        // Model the owner's invalidation signal explicitly. No executor is attached.
        f.history.invalidate()
        #expect(!f.undo(approval))
        #expect(!f.history.hasRecordedPlacement && f.writes == 2)
        #expect(try f.approve("move-B") == nil)
        f.frame = Self.middle
        #expect(try f.approve("move-A") == nil)
    }

    enum Drift: CaseIterable { case expired, session, window, pid, launch, windowID, manual, display, stop, fence }

    @Test(arguments: Drift.allCases)
    func changedSinceApproval(_ drift: Drift) throws {
        let f = try Fixture()
        let approval = try #require(try f.approve("move-B"))
        switch drift {
        case .session: f.session = "other"
        case .fence: try #require(f.authority.commitWrite())
        default:
            f.beforeWrite = { [unowned f] in
                switch drift {
                case .expired: f.now += 30
                case .window: f.window = AXUIElementCreateApplication(101)
                case .pid: f.pid += 1
                case .launch: f.launch.addTimeInterval(1)
                case .windowID: f.windowID += 1
                case .manual: f.frame.origin.x += 1
                case .display: f.displayID += 1
                case .stop: f.authority.revoke()
                case .session, .fence: break
                }
            }
        }
        #expect(!f.undo(approval))
        #expect(f.writes == 2)
        #expect(!f.undo(approval))
        #expect(try f.approve("move-A") == nil)
    }

    @Test func partialFailureOnEarlierMoveCannotReportCompletion() throws {
        let f = try Fixture()
        let second = try #require(try f.approve("move-B"))
        try #require(f.undo(second))
        let first = try #require(try f.approve("move-A"))
        f.afterWrite = { [unowned f] in f.frame.origin.x += 1 }
        #expect(!f.undo(first))
        #expect(f.frame != Self.start && f.writes == 4)
        #expect(f.authority.hasUnresolvedWrite && !f.history.hasRecordedPlacement)
        #expect(!f.undo(first))
    }

    @Test(arguments: [false, true])
    func unverifiedReadbackFencesRemainingMove(stop: Bool) throws {
        let f = try Fixture()
        let approval = try #require(try f.approve("move-B"))
        f.afterWrite = { [unowned f] in
            if stop { f.authority.revoke() }
            else { f.frame.origin.x += 1 } // Inside normal placement tolerance, never exact Undo.
        }
        #expect(!f.undo(approval))
        #expect(f.writes == 3 && f.authority.hasUnresolvedWrite)
        #expect(!f.history.hasRecordedPlacement)
        #expect(try f.approve("move-A") == nil)
    }
}
