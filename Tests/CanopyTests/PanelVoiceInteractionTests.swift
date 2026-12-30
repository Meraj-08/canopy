import CanopyBrainClient
import Foundation
import SwiftUI
import Testing
@testable import Canopy
@testable import CanopySpeech

@MainActor
struct PanelVoiceInteractionTests {
    private func session(_ defaults: UserDefaults) -> LiveSessionController {
        let choice = VoiceChoice(defaults: defaults, environment: [:],
                                 helper: URL(fileURLWithPath: "/fixture"), listMicrophones: { [] })
        return LiveSessionController(defaults: defaults, foreground: { nil }, voiceChoice: choice)
    }

    private func link(_ session: LiveSessionController, talk: PanelTalk) -> PanelConnection {
        PanelConnection(session: session, stopPending: false, mode: .guide, openPip: {}, openHistory: {},
                        openSettings: {}, hidePip: {}, closePanel: {}, holdToTalk: false, talk: talk)
    }

    @Test func preparingAndStoppingAClickNeverClaimCaptureOrLoseTypedText() throws {
        let id = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        let session = session(defaults)
        let talk = PanelTalk()
        let panel = link(session, talk: talk)
        session.draft.editorText.wrappedValue = "Typed draft"
        let voice = session.reviewedVoice
        try #require(talk.begin(voice) { _ in Issue.record("Unexpected transcript") })
        let token = try #require(talk.token)
        #expect(voice.isActive && !talk.listening)
        #expect(panel.state.ownsDictation)
        #expect(panel.state.dictation == .preparing)
        #expect(!panel.state.isListening)
        let presentation = PanelPresentation(state: panel.state, mode: .guide)
        #expect(presentation.composerStopsDictation)
        #expect(!presentation.composerCanSend && !presentation.composerAllowsDefaultAction)
        _ = panel.perform(.submit("Late Return"))
        #expect(session.draft.isTypedSubmission("Typed draft"))
        #expect(presentation.composerSpeakLabel == "Cancel microphone setup")
        #expect(!talk.begin(voice) { _ in Issue.record("Duplicate take") })
        #expect(talk.token == token)
        talk.finish(voice)
        #expect(!voice.isActive && voice.activity == .cancelled)
        voice.endShortcut(token, review: true)
        #expect(session.draft.isTypedSubmission("Typed draft"))
        #expect(!session.isRunning && !session.liveEnabled)
    }

    @Test func activityStopCancelsReviewedDictationAndKeepsTypedDraft() throws {
        let id = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        let session = session(defaults)
        let talk = PanelTalk()
        session.draft.editorText.wrappedValue = "Typed draft"
        try #require(talk.begin(session.reviewedVoice) { _ in Issue.record("Unexpected transcript") })
        #expect(session.pipStopLabel == "Stop recording")
        session.stopPipActivity(on: .workspace)
        #expect(!session.reviewedVoice.isActive && session.reviewedVoice.activity == .cancelled)
        #expect(session.draft.isTypedSubmission("Typed draft"))
    }

    @Test func closingAnOldPanelCannotCancelANewerTake() throws {
        let voice = VoiceSession()
        let original = PanelTalk()
        let replacement = PanelTalk()
        try #require(original.begin(voice) { _ in Issue.record("Unexpected transcript") })
        voice.stop()
        try #require(replacement.begin(voice) { _ in Issue.record("Unexpected transcript") })
        original.cancel(voice)
        #expect(replacement.owns(voice) && voice.activity == .preparing)
        replacement.cancel(voice)
        #expect(!voice.isActive && !replacement.acceptsTake)
    }

    @Test func competingTranscriptNeedsAnExplicitDecisionBeforeSending() throws {
        let id = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        let session = session(defaults)
        let panel = link(session, talk: PanelTalk())
        session.draft.editorText.wrappedValue = "Typed draft"
        session.draft.reviewShortcut("Dictated text")
        let waiting = PanelPresentation(state: panel.state, mode: .guide)
        #expect(waiting.showsComposer && !waiting.composerCanSend)
        _ = panel.perform(.submit("Stale text"))
        #expect(session.draft.pendingTranscript == "Dictated text")
        #expect(session.draft.text == "Typed draft")
        #expect(!session.isRunning && !session.liveEnabled)
        session.draft.pendingTranscript = nil
        #expect(session.draft.isTypedSubmission("Typed draft"))
        #expect(PanelPresentation(state: panel.state, mode: .guide).composerCanSend)

        session.draft.reviewShortcut("Another draft")
        let pending = try #require(session.draft.pendingTranscript)
        session.draft.loadTranscript(pending)
        #expect(session.draft.text == "Another draft")
        #expect(session.draft.reviewingVoice && session.draft.pendingTranscript == nil)
        #expect(!session.draft.isTypedSubmission("Another draft"))
        #expect(!session.draft.notice.isEmpty && !session.isRunning && !session.liveEnabled)
        #expect(PanelPresentation(state: panel.state, mode: .guide).composerCanSend)
    }

    @Test func missingRouteOffersSettingsWithoutStartingOrReplaying() async throws {
        let id = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        let session = session(defaults)
        let voice = session.reviewedVoice
        let talk = PanelTalk()
        voice.contextGuard = {
            Issue.record("An unavailable route must not start target monitoring")
            return { false }
        }
        session.draft.editorText.wrappedValue = "Keep typing"
        try #require(talk.begin(voice) { _ in Issue.record("Unexpected transcript") })
        for _ in 0..<100 where voice.isActive { await Task.yield() }
        try #require(voice.activity == .blocked)
        let line = VoiceFailureLine(voice: voice, draft: session.draft, openVoiceSettings: session.requestVoiceSettings)
        #expect(line.message?.contains("Voice settings") == true)
        #expect(session.requestedSettingsPage == nil)
        #expect(!link(session, talk: talk).state.isListening)
        line.openVoiceSettings()
        #expect(session.requestedSettingsPage == .voice)
        #expect(voice.activity == .idle && line.message == nil)
        #expect(session.draft.isTypedSubmission("Keep typing"))
        #expect(!session.isRunning && !voice.isActive && !session.liveEnabled)
    }

    @Test func actualPhaseAndTakeOwnerDetermineStopOrReview() throws {
        var panel = PanelState()
        panel.canSpeak = true
        var state = VoiceState()
        let started = state.begin()
        let token = try #require(started)
        for phase in [VoiceControlActivity.preparing, .listening, .transcribing] {
            panel.dictation = VoiceControlActivity(phase: state.phase, stopped: .idle)
            #expect(panel.dictation == phase)
            #expect(panel.isListening == (phase == .listening))
            for owner in [false, true] {
                panel.ownsDictation = owner
                let view = PanelPresentation(state: panel, mode: .guide)
                #expect(view.composerStopsDictation)
                let label = try #require(view.composerSpeakLabel)
                #expect(label.contains("review") == (owner && phase == .listening))
                #expect(view.controlLabels.contains(label))
            }
            if phase != .transcribing {
                let advanced = state.advance(token)
                try #require(advanced)
            }
        }
        let result = state.finish(token, final: "Draft")
        #expect(result == "Draft")
        panel.dictation = VoiceControlActivity(phase: state.phase, stopped: .readyForReview)
        #expect(!PanelPresentation(state: panel, mode: .guide).composerStopsDictation)
        #expect(!panel.isListening)
    }

    @Test func liveRequiresCaptureAndAppleRemainsReviewOnly() throws {
        let id = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        let selection = VoiceSelection(.apple, language: .english)
        defaults.set(try JSONEncoder().encode(selection), forKey: VoiceChoice.key)
        let session = session(defaults)
        let panel = link(session, talk: PanelTalk())
        session.setMicrophoneEnabled(true)
        #expect(session.voiceStartIssue == .reviewOnly)
        #expect(!session.micEnabled && !panel.state.isListening)
        session.requestedVoice = VoiceRoute(selection: UUID(), recording: UUID(), language: "en", modelID: WhisperModel.base.id)
        session.micEnabled = true
        #expect(!panel.state.isListening && !panel.state.canSpeak)
        session.isLiveStreaming = true
        #expect(panel.state.isListening && !panel.state.canSpeak)
        session.isLiveStreaming = false
        session.micEnabled = false
        session.requestedVoice = nil
        #expect(!panel.state.isListening)
    }

    @Test func liveControlExplainsSetupAndEndsOnlyConfirmedCapture() throws {
        let id = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        let session = session(defaults)
        var opened = 0
        let pip = PipLiveVoiceControl(session: session) { opened += 1 }
        session.draft.editorText.wrappedValue = "Keep typing"
        #expect(pip.issue == .whisper && opened == 0)
        let image = try RenderSupport.image(of: pip.frame(width: 300))
        #expect(image.pixelsHigh > 0 && opened == 0 && !session.micEnabled)
        pip.recover(try #require(pip.issue?.settings))
        #expect(opened == 1 && session.requestedSettingsPage == .voice)
        #expect(!session.liveEnabled && !session.reviewedVoice.isActive)

        session.requestedVoice = VoiceRoute(selection: UUID(), language: "en")
        session.micEnabled = true
        #expect(pip.label == "Cancel voice startup" && !pip.detail.contains("Listening"))
        session.isLiveStreaming = true
        #expect(pip.label == "End live voice")
        #expect(pip.detail.contains("Listening") && pip.detail.contains("Canopy"))
        session.screenCaptureEnabled = true
        #expect(pip.detail.contains("whole session"))
        let end = pip.microphoneAction
        end()
        end()
        #expect(!session.liveEnabled && session.confirmedVoice == nil && session.requestedVoice == nil)
        #expect(session.canRecord && session.draft.isTypedSubmission("Keep typing"))
        #expect(!session.isRunning && opened == 1)
    }

    @Test func pipOwnsItsClickAcrossComposerRecreationAndHideCancels() throws {
        let id = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        let session = session(defaults)
        session.setHUDVisible(true)
        let talk = PanelTalk()
        let pip = PipLiveVoiceControl(session: session, openSettings: {})
        try #require(talk.begin(session.reviewedVoice) { _ in Issue.record("Unexpected delivery") })
        let token = try #require(talk.token)
        #expect(link(session, talk: talk).state.ownsDictation)
        #expect(pip.issue == .reviewing)
        pip.microphoneAction()
        #expect(!session.micEnabled && session.reviewedVoice.ownsShortcut(token))
        talk.hudDidDisappear(session)
        #expect(talk.acceptsTake && session.reviewedVoice.ownsShortcut(token))
        talk.attach()
        #expect(link(session, talk: talk).state.ownsDictation && talk.token == token)
        session.setHUDVisible(false)
        talk.hudDidDisappear(session)
        talk.hudDidDisappear(session)
        #expect(!talk.acceptsTake && talk.token == nil)
        #expect(!session.reviewedVoice.isActive && !talk.owns(session.reviewedVoice))
        session.setHUDVisible(true)
        session.reviewedVoice.endShortcut(token, review: true)
        #expect(!session.liveEnabled && session.draft.text.isEmpty && !session.isRunning)
    }

    @Test func instructionsMatchTheActualRecordingGesture() {
        #expect(VoiceSession.recordingInstruction(requiresWake: true, held: false).contains("Canopy"))
        #expect(VoiceSession.recordingInstruction(requiresWake: false, held: true).contains("Release"))
        let click = VoiceSession.recordingInstruction(requiresWake: false, held: false)
        #expect(click.contains("Click") && !click.contains("Release"))
    }
}
