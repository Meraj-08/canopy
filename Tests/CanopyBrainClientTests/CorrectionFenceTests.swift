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
