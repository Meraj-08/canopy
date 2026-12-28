import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct WindowHistoryInvalidationTests {
    // Seed the executor's own private history without adding a production setter or
    // executing a live placement. No begin() here: its default capture reads AX.
    private func seededMail() throws -> SyntheticMail {
        let app = try SyntheticMail()
        let history = try #require(Mirror(reflecting: app.executor)
            .descendant("windowHistory") as? WindowHistory)
        let window = AXUIElementCreateApplication(100)
        var frame = CGRect(x: 10, y: 10, width: 400, height: 300)
        for id in ["move-A", "move-B"] {
            let moved = frame.offsetBy(dx: 100, dy: 0)
            try #require(history.record(.init(originID: id, sessionID: "ss", window: window,
                pid: 100, bundle: "com.apple.mail", original: frame, applied: moved)))
            frame = moved
        }
        try #require(app.executor.hasRecordedWindowPlacement)
        return app
    }

    @Test func verifiedUnrelatedWriteClearsEntireOffer() async throws {
        let app = try seededMail()
        let result = try await app.execute("prepare", keep: 5)
        try #require(result.verified && result.dispatchCertainty == .observedEffect)
        #expect(!app.writes.isEmpty && !app.authority.hasUnresolvedWrite)
        #expect(!app.executor.hasRecordedWindowPlacement)
    }

    @Test(arguments: [false, true])
    func uncertainOrStoppedWriteClearsOffer(stop: Bool) async throws {
        let app = try seededMail()
        app.onWrite = { [unowned app] in
            if stop { app.authority.revoke() }
            else { app.selected = [] }
        }
        let result = try await app.execute("prepare", keep: 5)
        try #require(!app.writes.isEmpty && result.dispatchCertainty == .possiblySent)
        #expect(app.authority.hasUnresolvedWrite)
        #expect(!app.executor.hasRecordedWindowPlacement)
    }

    @Test func readOnlyAndDeclinedCommandsKeepOffer() async throws {
        let app = try seededMail()
        let search = try await app.execute("search", live: ("", ""))
        try #require(search.verified && search.dispatchCertainty == .notSent)
        #expect(app.executor.hasRecordedWindowPlacement)
        app.onReview = { _ in false }
        let declined = try await app.execute("prepare", keep: 5, live: ("", ""))
        #expect(!declined.ok && declined.dispatchCertainty == .notSent)
        #expect(app.writes.isEmpty && app.executor.hasRecordedWindowPlacement)
    }

    #if DEBUG
    enum Placement: CaseIterable { case verified, partial, undo }

    @Test(arguments: Placement.allCases)
    func retainsExactInverseAfterSettlement(_ placement: Placement) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let broker = try ExecutionBroker(directory: folder)
        let grant = try broker.local("placement")
        defer { broker.finish(grant) }
        let gate = LiveExecutionAuthority(mode: .background)
        try #require(gate.admit(detector: nil))
        let executor = DesktopActionExecutor(ownerToken: "token", authority: gate)
        executor.isolatedBroker = broker
        let window = AXUIElementCreateApplication(100)
        let target = try #require(DesktopTarget(pid: 100, bundle: "com.apple.TextEdit", window: window))
        let start = CGRect(x: 300, y: 0, width: 600, height: 800)
        let middle = start.offsetBy(dx: -300, dy: 0)
        let end = middle.offsetBy(dx: placement == .partial ? 580 : 600, dy: 0)
        let scope = WindowCaptureScope(pid: 100, bundle: target.bundle, windowID: 7,
            bounds: placement == .undo ? end : middle,
            display: DisplayGeometry(id: 1, widthPt: 1200, heightPt: 800, scale: 2))
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let display = WindowDisplay(cocoaBounds: bounds, visible: bounds, primaryTop: 800, id: 1)
        let history = WindowHistory { .init(displays: [display], focusedWindow: window) }
        executor.windowHistory = history
        let launch = Date(timeIntervalSince1970: 42)
        func record(_ id: String, _ from: CGRect, _ to: CGRect) -> Bool {
            guard history.begin() else { return false }
            defer { history.finish() }
            return history.record(.init(originID: id, sessionID: "ss", window: window, pid: 100,
                bundle: target.bundle, original: from, applied: to, launchedAt: launch, windowID: 7))
        }
        try #require(record("A", start, middle))
        executor.syntheticWindow = .init(target: target, scope: scope,
            observation: .init(bundleID: target.bundle, elements: []))
        if placement == .undo {
            try #require(record("B", middle, end))
            try #require(executor.bindUndo(grant, broker: broker, target: target, authority: gate))
            try #require(executor.readyUndo(grant, broker: broker, session: "ss", target: target))
            executor.syntheticWindow?.press = { action in
                guard history.begin() else { return .refused("Busy") }
                defer { history.finish() }
                guard history.pending(originID: action.args.value, sessionID: "ss", window: window,
                    pid: 100, bundle: target.bundle, frame: end, launchedAt: launch, windowID: 7)?.original == middle,
                    gate.commitWrite() else { return .refused("Wrong inverse") }
                return history.verifyRestore(action, sessionID: "ss", actual: middle, windowID: 7, authority: gate)
            }
        } else {
            executor.syntheticWindow?.place = { action, stack in
                guard stack === history, record(action.id, middle, end) else { return .failure("No inverse") }
                return placement == .partial ? .partialPlacement("Constrained") : .success("AX position and size matched")
            }
        }
        var args = ["app": "TextEdit", "position": "right"]
        if placement == .undo { args["position"] = "undo"; args["value"] = "B" }
        let action = try NativeGateTests().signed("move_window", args: args, bundle: target.bundle,
                                                  id: placement == .undo ? "restore-B" : "B")
        let result = await executor.execute(action, sessionID: "ss", mode: .background, grant: grant)
        try #require(gate.lastWriteTimestamp != nil && !gate.hasUnresolvedWrite)
        try #require(placement == .partial ? result.settledPartial :
            result.verified && result.dispatchCertainty == .observedEffect)
        if placement == .undo {
            #expect(!executor.hasRecordedWindowPlacement)
            executor.finishWindowRestore(grant: grant, status: "verified", command: action.id)
        }
        #expect(executor.hasRecordedWindowPlacement)
        try #require(history.begin())
        defer { history.finish() }
        let remaining = history.pending(originID: placement == .undo ? "A" : "B", sessionID: "ss",
            window: window, pid: 100, bundle: target.bundle, frame: placement == .undo ? middle : end,
            launchedAt: launch, windowID: 7)
        #expect(remaining?.original == (placement == .undo ? start : middle))
    }
    #endif
}
