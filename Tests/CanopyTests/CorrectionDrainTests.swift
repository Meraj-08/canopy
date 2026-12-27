import CanopyBrainClient
import Foundation
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct CorrectionDrainTests {
    @Test(arguments: [false, true])
    func spokenPreviewCorrectionCannotBecomeTyped(beforePause: Bool) throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        defer { session.emergencyStop() }
        session.activeMode = .drive
        session.isLiveStreaming = true
        session.correctionPhase = .draining
        let text = "show markup toolbar"
        if !beforePause {
            session.completeLiveCorrectionPause(resumeID: nil, uncertain: false)
            try #require(session.correctionPhase == .parked)
        }
        let result = session.handleLiveCorrection("Canopy, actually, " + text, mode: .drive, spoken: true)
        #expect(result == (beforePause ? .handled : .reviewDraft))
        if beforePause { session.completeLiveCorrectionPause(resumeID: nil, uncertain: false) }
        #expect(session.correctionPhase == .idle && !session.isLiveStreaming)
        #expect(session.pendingCorrection == nil && session.draft.text == text)
        #expect(session.draft.reviewingVoice && !session.draft.isTypedSubmission(text))

        // Submit unchanged without opening a writer journal or a transport.
        session.enterPlanOnly()
        try #require(session.submitDraft())
        #expect(session.activeRequest == text && session.connection == nil)
        session.emergencyStop()
        session.draft.editorText.wrappedValue = text
        #expect(session.draft.isTypedSubmission(text))
    }

    @Test func latestCorrectionKeepsItsOwnOriginAndProtectsAnExistingDraft() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        defer { session.emergencyStop() }
        session.activeMode = .drive
        session.correctionPhase = .draining
        let typed = "hide markup toolbar"
        let spoken = "Canopy, actually, show markup toolbar"
        _ = session.handleLiveCorrection("Actually, " + typed, mode: .drive)
        _ = session.handleLiveCorrection(spoken, mode: .drive, spoken: true)
        session.completeLiveCorrectionPause(resumeID: nil, uncertain: true)
        #expect(session.draft.reviewingVoice && session.draft.text == "show markup toolbar")
        session.draft.editorText.wrappedValue = ""
        session.draft.editorText.wrappedValue = typed
        session.correctionPhase = .parked
        _ = session.handleLiveCorrection(spoken, mode: .drive, spoken: true)
        #expect(session.draft.isTypedSubmission(typed))
    }

    @Test(arguments: [false, true])
    func rejectedResumeRestoresCorrectionOrigin(spoken: Bool) throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        defer { session.emergencyStop() }
        session.activeMode = .drive
        session.correctionPhase = .draining
        let correction = "Actually, hide markup toolbar"
        _ = session.handleLiveCorrection(correction, mode: .drive, spoken: spoken)
        session.awaitingCorrection = true
        session.settleCorrection(accepted: false)
        #expect(session.pendingCorrection == nil && session.draft.text == correction)
        #expect(session.draft.reviewingVoice == spoken)
        // Even a previously typed correction is now a restored request.
        #expect(!session.draft.isTypedSubmission(correction))
    }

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
