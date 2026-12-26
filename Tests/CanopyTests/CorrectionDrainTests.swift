import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct CorrectionDrainTests {
    @Test func queuedProgressSurvivesPauseButStaleCompletionCannotFinishIt() async throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.activeMode = .drive
        session.taskStarted = true
        session.isRunning = true
        session.correctionPhase = .draining
        session.pendingCorrection = "Instead, use Friday"
        session.awaitingCorrection = true
        let handling = session.handleLiveCorrection("Instead, use Saturday", mode: .drive)
        #expect(handling == .handled)
        #expect(!session.awaitingCorrection)
        let id = UUID()
        let raw = #"{"type":"task.progress","data":{"id":"\#(id)","steps":[{"request":"First","condition":"","state":"verified","done":true}]}}"#
        await session.handleServerEvent(try #require(BrainServerEvent.parse(jsonString: raw)))
        await session.handleServerEvent(.taskProgress(UUID(), []))
        await session.handleServerEvent(.taskUpdated(status: "completed", summary: "Late"))
        #expect(session.progressID == id && session.taskSteps.count == 1)
        #expect(session.pendingCorrection == "Instead, use Saturday")
        #expect(session.isRunning && session.correctionPhase == .draining)
    }
}
