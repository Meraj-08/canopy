import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor struct WindowUndoAuthorizationTests {
    @Test func genericRequestCannotSpendTwoOrigins() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let broker = try ExecutionBroker(directory: folder)
        let grant = try broker.local("undo")
        defer { broker.finish(grant) }
        let bundle = "com.apple.TextEdit"
        var accepted = [String]()
        for origin in ["B", "A"] {
            let action = try NativeGateTests().signed("move_window",
                args: ["app": "TextEdit", "position": "undo", "value": origin],
                bundle: bundle, id: "undo-" + origin)
            do {
                try broker.consumeDesktopAction(grant, action: action, sessionID: "ss", sourceBundle: bundle)
                accepted.append(origin)
                broker.returned(grant, verified: true)
            } catch ExecutionBroker.Failure.revoked {}
        }
        #expect(accepted == ["B"])
    }

    enum Restore: CaseIterable { case wrongOrigin, revokedAfterResize, complete }

    @Test(arguments: Restore.allCases)
    func boundRestoreChecksOriginAndEachWrite(_ scenario: Restore) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let broker = try ExecutionBroker(directory: folder)
        let gate = LiveExecutionAuthority(mode: .background)
        try #require(gate.admit(detector: nil))
        let grant = try broker.local("undo")
        defer { broker.finish(grant) }
        let entry = UUID()
        let revision = try #require(gate.activeRevision)
        let bundle = "com.apple.TextEdit"
        try #require(broker.bindUndo(grant, request: .init(entry: entry, origin: "B", session: "ss",
            bundle: bundle, authority: gate, revision: revision, deadline: .now.advanced(by: .seconds(30)))))
        try #require(broker.readyUndo(grant, session: "ss", entry: entry))
        let action = try NativeGateTests().signed("move_window", args: [
            "app": "TextEdit", "position": "undo", "value": scenario == .wrongOrigin ? "A" : "B"
        ], bundle: bundle, id: "restore")
        if scenario == .wrongOrigin {
            // Check admission itself before the executor can independently reject the origin.
            #expect(throws: ExecutionBroker.Failure.revoked) {
                try broker.consumeDesktopAction(grant, action: action, sessionID: "ss", sourceBundle: bundle)
            }
            return
        }

        let permit = try #require(action.permit)
        try #require(gate.beginCommand(revision: revision, expiresAt: permit.expiresAt, commandID: action.id))
        try broker.consumeDesktopAction(grant, action: action, sessionID: "ss", sourceBundle: bundle)
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let display = WindowDisplay(cocoaBounds: bounds, visible: bounds, primaryTop: 800, id: 1)
        let history = WindowHistory { .init(displays: [display], focusedWindow: nil) }
        try #require(history.begin())
        defer { history.finish() }
        var writes = [String]()
        let completed = WindowPlacement.setFrame(from: bounds, to: bounds.insetBy(dx: 100, dy: 50),
            history: history, allowed: {
                broker.undoConsent(grant, command: action.id, entry: entry, authority: gate) == .button
            }) { attribute, _ in
                guard gate.commitWrite() else { return false }
                writes.append(attribute)
                if scenario == .revokedAfterResize && attribute == kAXSizeAttribute {
                    // Stop the grant only. The command authority alone would still permit the move.
                    broker.finish(grant, stopped: true)
                }
                return true
            }
        #expect(gate.isActive)
        #expect(completed == (scenario == .complete))
        #expect(writes == (scenario == .complete ? [kAXSizeAttribute, kAXPositionAttribute] : [kAXSizeAttribute]))
        let result = gate.endCommand(completed ? .success("Synthetic frame matched") : .failure("Interrupted"))
        broker.returned(grant, result: result)
        #expect(gate.hasUnresolvedWrite == (scenario == .revokedAfterResize))
    }

    @Test func expiredReservationNeverBecomesReady() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let broker = try ExecutionBroker(directory: folder)
        let gate = LiveExecutionAuthority(mode: .background)
        try #require(gate.admit(detector: nil))
        let grant = try broker.local("undo")
        defer { broker.finish(grant) }
        let id = UUID()
        let revision = try #require(gate.activeRevision)
        try #require(broker.bindUndo(grant, request: .init(entry: id, origin: "B", session: "ss",
            bundle: "com.apple.TextEdit", authority: gate, revision: revision, deadline: .now)))
        #expect(!broker.readyUndo(grant, session: "ss", entry: id))
    }

    @Test func dedicatedGrantRejectsUnrelatedCommandWhileNormalGrantStillWorks() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let broker = try ExecutionBroker(directory: folder)
        let gate = LiveExecutionAuthority(mode: .background)
        try #require(gate.admit(detector: nil))
        let grant = try broker.local("undo")
        let id = UUID()
        let revision = try #require(gate.activeRevision)
        try #require(broker.bindUndo(grant, request: .init(entry: id, origin: "B", session: "ss",
            bundle: "com.apple.TextEdit", authority: gate, revision: revision, deadline: .now.advanced(by: .seconds(30)))))
        try #require(broker.readyUndo(grant, session: "ss", entry: id))
        #expect(throws: ExecutionBroker.Failure.busy) { try broker.local("next") }
        #expect(throws: ExecutionBroker.Failure.revoked) {
            try broker.consume(grant, command: "inspect", body: Data())
        }
        broker.finish(grant)
        let ordinary = try broker.local("ordinary")
        try broker.consume(ordinary, command: "inspect", body: Data())
        broker.returned(ordinary, verified: true)
        broker.finish(ordinary)
        #expect(broker.unresolved.isEmpty)
    }

    #if DEBUG
    enum Refusal: CaseIterable {
        case decline, staleTarget, replacedEntry, stop, drain, cancel, wrongOrigin, unrelated, otherSession, noReview
    }

    @Test(arguments: Refusal.allCases)
    func refusedBeforeWrite(_ reason: Refusal) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let broker = try ExecutionBroker(directory: folder)
        let gate = LiveExecutionAuthority(mode: .background)
        try #require(gate.admit(detector: nil))
        let executor = DesktopActionExecutor(ownerToken: "token", authority: gate)
        executor.isolatedBroker = broker
        let window = AXUIElementCreateApplication(100)
        let target = try #require(DesktopTarget(pid: 100, bundle: "com.apple.TextEdit", window: window))
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let display = WindowDisplay(cocoaBounds: bounds, visible: bounds, primaryTop: 800, id: 1)
        let frame = CGRect(x: 100, y: 50, width: 400, height: 300)
        let scope = WindowCaptureScope(pid: 100, bundle: target.bundle, windowID: 10, bounds: frame,
            display: DisplayGeometry(id: 1, widthPt: 1200, heightPt: 800, scale: 2))
        let history = WindowHistory { .init(displays: [display], focusedWindow: window) }
        executor.windowHistory = history
        let change = WindowHistory.Change(originID: "B", sessionID: "ss", window: window, pid: 100,
            bundle: target.bundle, original: frame.offsetBy(dx: -100, dy: 0), applied: frame,
            launchedAt: Date(timeIntervalSince1970: 42), windowID: 10)
        try #require(history.begin())
        try #require(history.record(change))
        history.finish()
        var writes = 0
        executor.syntheticWindow = .init(target: target, scope: scope,
            observation: .init(bundleID: target.bundle, elements: []), press: { _ in
                writes += 1
                return .failure("Unexpected write")
            })
        let grant = try broker.local("undo")
        defer { broker.finish(grant) }
        let button = [.wrongOrigin, .unrelated, .otherSession].contains(reason)
        if button {
            try #require(executor.bindUndo(grant, broker: broker, target: target, authority: gate))
            let ready = executor.readyUndo(grant, broker: broker,
                session: reason == .otherSession ? "other" : "ss", target: target)
            #expect(ready == (reason != .otherSession))
        }
        var reviews = 0
        if reason != .noReview {
            executor.confirmAction = { [unowned executor] request, valid in
                reviews += 1
                #expect(valid() && request.mark == frame)
                await Task.yield()
                switch reason {
                case .decline: return false
                case .staleTarget: executor.syntheticWindow = nil
                case .replacedEntry:
                    history.invalidate()
                    if history.begin() { history.record(change); history.finish() }
                case .stop: gate.revoke()
                case .drain: broker.finish(grant, stopped: true)
                case .cancel: withUnsafeCurrentTask { $0?.cancel() }
                default: Issue.record("Unexpected review")
                }
                #expect(!valid())
                return true
            }
        }
        let action = try NativeGateTests().signed("move_window", args: [
            "app": "TextEdit", "position": reason == .unrelated ? "left" : "undo",
            "value": reason == .wrongOrigin ? "A" : "B"], bundle: target.bundle)
        let result = await Task { @MainActor in
            await executor.execute(action, sessionID: "ss", mode: .background, grant: grant)
        }.value
        #expect(!result.ok && result.dispatchCertainty == .notSent)
        #expect(reviews == (button || reason == .noReview ? 0 : 1))
        let retry = try NativeGateTests().signed("move_window", args: [
            "app": "TextEdit", "position": "undo", "value": "B"], bundle: target.bundle, id: "retry")
        let duplicate = await executor.execute(retry, sessionID: "ss", mode: .background, grant: grant)
        #expect(!duplicate.ok && duplicate.dispatchCertainty == .notSent)
        #expect(writes == 0 && !gate.hasUnresolvedWrite)
    }
    #endif
}
