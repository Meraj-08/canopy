import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Correction dispatch fence")
struct CorrectionFenceTests {
    @Test(arguments: [0, 1, 2])
    func pauseBetweenNativeCalls(writes: Int) throws {
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        let action = try JSONDecoder().decode(DesktopAction.self, from: Data(
            #"{"cmd_id":"edit","kind":"type","args":{"text":"Friday"}}"#.utf8))
        gate.received(.execute(action))
        let revision = try #require(gate.activeRevision)
        try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 30))
        for _ in 0..<writes { try #require(gate.commitWrite()) }
        #expect(gate.takeUnsentCorrectionCommand() == nil)
        let start = ContinuousClock.now
        gate.received(.taskPausing)
        #expect(start.duration(to: .now) < .milliseconds(500))
        #expect(!gate.commitWrite())
        let late = gate.endCommand(.success("Stale completion"))
        #expect(!late.verified)
        #expect(gate.hasUnresolvedWrite == (writes > 0))
        gate.received(.execute(action))
        #expect(gate.takeUnsentCorrectionCommand() == (writes == 0 ? "edit" : nil))
        #expect(gate.takeUnsentCorrectionCommand() == nil)
    }

    enum PausePoint: CaseIterable { case afterAX, beforeFallback, afterFallback }

    @Test(arguments: PausePoint.allCases)
    @MainActor func pauseDuringShortcutActivation(at point: PausePoint) throws {
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        let action = try JSONDecoder().decode(DesktopAction.self, from: Data(
            #"{"cmd_id":"shortcut","kind":"press","args":{"keys":"cmd+f"}}"#.utf8))
        gate.received(.execute(action))
        let revision = try #require(gate.activeRevision)
        try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 30))

        var fallbackCalled = false
        let attempted = DesktopActionExecutor.requestForeground(authority: gate, setFrontmost: {
            #expect(gate.hasUnresolvedWrite)
            if point == .beforeFallback { gate.received(.taskPausing) }
            return point == .afterAX
        }, activate: { fallbackCalled = true })
        if point != .beforeFallback { gate.received(.taskPausing) }
        #expect(attempted == (point != .beforeFallback))
        #expect(fallbackCalled == (point == .afterFallback))
        #expect(!gate.commitWrite()) // Shortcut must stay fenced.
        #expect(gate.endCommand(.refused("Interrupted")).dispatchCertainty == .possiblySent)
        #expect(gate.hasUnresolvedWrite)
        #expect(gate.takeUnsentCorrectionCommand() == nil)
        #expect(gate.stopTimingSnapshot().postStopWrites == 0)
    }

    @Test func stopWinsOverQueuedCorrection() throws {
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        let start = ContinuousClock.now
        gate.received(.voiceStopped(message: "Stop"))
        #expect(start.duration(to: .now) < .milliseconds(100))
        gate.received(.taskPausing)
        #expect(!gate.allowsLiveAudio)
        #expect(!gate.commitWrite())
        #expect(gate.stopTimingSnapshot().postStopWrites == 0)
    }
}
