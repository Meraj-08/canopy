@testable import CanopyBrainClient
import Foundation
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct InterruptRedirectTests {
    @Test func waitIsAnExplicitControl() {
        func parse(_ text: String) -> LiveCorrectionCommand? {
            LiveCorrectionCommand(text, recognizesCorrection: LiveSessionController.isMidTaskCorrection)
        }
        #expect(parse("WAIT!") == .pause)
        #expect(parse("Wait, stop") == .stop)
        #expect(parse("Wait, resume") == .pause)
        #expect(parse("Canopy, wait keep the newest 5") == .revise("Instead, keep the newest 5"))
        #expect(parse("Wait, actually keep the latest five") == .revise("Instead, keep the latest five"))
        #expect(parse("Canopy wait actually keep the latest five") == .revise("Instead, keep the latest five"))
        #expect(parse("Wait — open Notes") == .revise("Instead, open Notes"))
        #expect(parse("Wait, actually use Friday") == .revise("actually use Friday"))
        #expect(parse("Wait for the download") == nil)
        #expect(parse("Type Wait, keep the latest five") == nil)
    }

    private func running(_ body: (LiveSessionController, LiveExecutionAuthority, UUID) async throws -> Void) async throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        defer { session.emergencyStop() }
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        session.activeMode = .drive
        session.authority = gate
        session.connection = BrainConnection(authority: gate)
        session.isRunning = true
        session.taskStarted = true
        session.progressConversation = session.conversations.selectedID
        session.progressPrivate = session.conversations.isPrivate
        let id = UUID()
        let raw = #"{"type":"task.progress","data":{"id":"\#(id)","steps":[{"request":"Archive matches","condition":"","state":"pending","done":false}]}}"#
        await session.handleServerEvent(try #require(BrainServerEvent.parse(jsonString: raw)))
        try #require(session.showsTaskSteps)
        try await body(session, gate, id)
    }

    @Test func typedRedirectFencesWritesAndStagesOnlyTheLastChange() async throws {
        try await running { session, gate, id in
            session.nativeActionPending = true
            session.draft.editorText.wrappedValue = "Wait, keep the latest three"
            try #require(session.submitDraft())
            #expect(!gate.commitWrite())
            #expect(session.correctionPhase == .draining)
            #expect(session.sendCommand("Resume", mode: .drive))
            #expect(session.pausedTask == nil)
            session.nativeActionPending = false
            #expect(session.sendCommand("Wait, keep the latest five", mode: .drive))
            session.completeLiveCorrectionPause(resumeID: id, uncertain: false)
            #expect(session.pendingCorrection == "Instead, keep the latest five")
            #expect(session.pendingCorrectionDraft?.voiceDerived == false)
            #expect(session.pausedTask == id && !session.isRunning && session.connection == nil)
            #expect(!gate.commitWrite())
        }
    }

    @Test func addressedFinalAfterPauseCannotRestartOrOverrideTypedInput() async throws {
        try await running { session, gate, id in
            session.isLiveStreaming = true
            await session.handleServerEvent(.taskPausing)
            #expect(!gate.commitWrite())
            await session.handleServerEvent(.taskPaused(resumeID: id, uncertain: false))
            await session.handleServerEvent(.liveCorrection("Wait, keep the latest two"))
            #expect(session.pendingCorrection == nil)
            let wire = #"{"type":"live.correction","session":"current","data":{"text":"Canopy, wait, keep the latest five"}}"#
            #expect(BrainServerEvent.parse(jsonString: wire, expectedSession: "old") == nil)
            let event = try #require(BrainServerEvent.parse(jsonString: wire, expectedSession: "current"))
            await session.handleServerEvent(event)
            #expect(session.pendingCorrection == "Instead, keep the latest five")
            #expect(session.pendingCorrectionDraft?.voiceDerived == true)
            #expect(session.pausedTask == id && !session.isRunning)
            #expect(session.sendCommand("Wait, keep the latest six", mode: .drive))
            await session.handleServerEvent(event)
            #expect(session.pendingCorrection == "Instead, keep the latest six")
            #expect(session.sendCommand("Stop", mode: .drive))
            #expect(session.pendingCorrection == nil && session.pausedTask == nil)
        }
    }

    @Test func privateInterruptionStopsWithoutHoldingTheChange() async throws {
        try await running { session, gate, _ in
            session.progressPrivate = true
            #expect(session.sendCommand("Wait, keep the latest five", mode: .drive))
            #expect(!gate.isActive && !session.isRunning)
            #expect(session.pendingCorrection == nil && session.pausedTask == nil && session.draft.text.isEmpty)
        }
    }

    @Test func interruptBeforeConnectionReturnsDraftForReview() async throws {
        try await running { session, gate, _ in
            session.connection = nil
            session.draft.editorText.wrappedValue = "Wait, open Notes"
            #expect(!session.submitDraft())
            #expect(!gate.isActive && session.pausedTask == nil)
            #expect(session.draft.text == "open Notes" && !session.draft.notice.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func eitherSideCanVetoResume(nativeWrite: Bool) async throws {
        try await running { session, gate, id in
            if nativeWrite { try #require(gate.commitWrite()) }
            #expect(session.sendCommand("Wait, keep the latest five", mode: .drive))
            session.completeLiveCorrectionPause(resumeID: id, uncertain: !nativeWrite)
            #expect(session.pausedTask == nil && session.pendingCorrection == nil)
            #expect(!gate.commitWrite() && !session.isRunning)
            #expect(session.draft.text == "keep the latest five")
            let history = session.conversations.selectedConversation?.entries
            // Restart recovery can consume Resume with a local reply even without a checkpoint.
            if session.sendCommand("Resume", mode: .drive) {
                #expect(session.taskState == .ended(.reply(session.statusLine)))
            }
            #expect(!session.isRunning && session.currentTurn == nil && session.connection == nil)
            #expect(session.grant == nil && session.authority == nil && !gate.commitWrite())
            #expect(session.pausedTask == nil && session.pendingCorrection == nil)
            #expect(session.draft.text == "keep the latest five")
            #expect(session.conversations.selectedConversation?.entries == history)
        }
    }
}
