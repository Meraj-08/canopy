import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor struct WindowRestoreSettlementTests {
    enum Outcome: CaseIterable { case complete, stopBeforeWrite, stopAfterRead, wrongFrame, wrongCommand, wrongEvidence }

    @Test(arguments: Outcome.allCases)
    func twoRequests(_ outcome: Outcome) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let broker = try ExecutionBroker(directory: folder)
        let authority = LiveExecutionAuthority(mode: .background)
        try #require(authority.admit(detector: nil))
        var permits = LocalPermitGuard()
        let bundle = "com.apple.TextEdit"
        let window = AXUIElementCreateApplication(100)
        let launch = Date(timeIntervalSince1970: 42)
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let display = WindowDisplay(cocoaBounds: bounds, visible: bounds, primaryTop: 800, id: 101)
        let history = WindowHistory { .init(displays: [display], focusedWindow: window) }
        let start = CGRect(x: 300, y: 0, width: 600, height: 800)
        var frame = start
        var writes = 0

        func run(_ id: String, _ position: String, origin: String? = nil) throws -> DesktopResult {
            var args = ["app": "TextEdit", "position": position]
            args["value"] = origin
            let action = try NativeGateTests().signed("move_window", args: args, bundle: bundle, bound: true, id: id)
            let grant = try broker.local(position)
            defer { broker.finish(grant) }
            let revision = try #require(authority.activeRevision)
            let permit = try #require(action.permit)
            try #require(authority.beginCommand(revision: revision, expiresAt: permit.expiresAt, commandID: id))
            try broker.consumeDesktopAction(grant, action: action, sessionID: "ss", sourceBundle: bundle)
            func authorize() -> Bool {
                permits.authorize(action, ownerToken: "token", sessionID: "ss", bundleID: bundle,
                                  now: Date().timeIntervalSince1970, authority: authority)
            }
            try #require(authorize())
            #expect(!authorize())
            try #require(history.begin())
            let from = frame
            let target: CGRect
            if let origin {
                target = try #require(history.pending(originID: origin, sessionID: "ss", window: window,
                    pid: 100, bundle: bundle, frame: frame, launchedAt: launch, windowID: 51)).original
            } else {
                target = try #require(WindowDisplay.destination(position, window: frame, displays: [display]))
            }
            let last = id == "undo-A"
            if last && outcome == .stopBeforeWrite { authority.revoke() }
            let moved = WindowPlacement.applySteps(from: from, to: target, history: history) { step in
                guard case .move(let point) = step, authority.commitWrite() else { return false }
                writes += 1
                frame.origin = point
                return true
            }
            let receipt: DesktopResult
            if !moved {
                receipt = .failure("Stopped")
            } else if origin != nil {
                let actual = last && outcome == .wrongFrame ? frame.offsetBy(dx: 1, dy: 0) : frame
                receipt = history.verifyRestore(action, sessionID: "ss", actual: actual,
                                                windowID: 51, authority: authority)
                if receipt.verified {
                    #expect(history.hasRecordedPlacement)
                    if last && outcome == .stopAfterRead { authority.revoke() }
                }
            } else {
                try #require(history.record(.init(originID: id, sessionID: "ss", window: window,
                    pid: 100, bundle: bundle, original: from, applied: frame, launchedAt: launch, windowID: 51)))
                receipt = .success("AX position and size matched")
            }
            history.finish()
            var result = authority.endCommand(last && outcome == .wrongEvidence
                ? .success("AX position and size matched") : receipt)
            if origin != nil {
                let returned = last && outcome == .wrongCommand
                    ? try NativeGateTests().signed("move_window", args: args, bundle: bundle, id: "other") : action
                result = history.settleRestore(returned, sessionID: "ss", result: result)
            }
            broker.returned(grant, result: result)
            return result
        }

        try #require(run("A", "left").verified)
        let middle = frame
        try #require(run("B", "right").verified)
        try #require(frame != middle)
        try #require(run("undo-B", "undo", origin: "B").verified)
        #expect(frame == middle && history.hasRecordedPlacement)
        let result = try run("undo-A", "undo", origin: "A")
        #expect(result.verified == (outcome == .complete))
        #expect(history.hasRecordedPlacement == (outcome == .stopBeforeWrite))
        #expect(writes == (outcome == .stopBeforeWrite ? 3 : 4))
        switch outcome {
        case .complete:
            #expect(frame == start && result.dispatchCertainty == .observedEffect)
            #expect(!authority.hasUnresolvedWrite && broker.unresolved.isEmpty)
            let next = try broker.local("next")
            broker.finish(next)
        case .stopBeforeWrite:
            #expect(frame == middle && result.dispatchCertainty == .notSent)
            #expect(!authority.hasUnresolvedWrite && !authority.isActive)
        default:
            #expect(result.dispatchCertainty == .possiblySent && broker.unresolved.count == 1)
            #expect(throws: ExecutionBroker.Failure.unavailable) { try broker.local("next") }
        }
    }
}
