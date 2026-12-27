import CanopyOverlay
import CanopySpeech
import Testing
@testable import Canopy

struct HUDActivityTests {
    @Test func localCaptureReplacesOldReplyAndOnlyReactsToSoundDuringRecording() {
        var model = CompanionModel()
        model.displayReply("An earlier reply", listening: false)
        #expect(HUDActivity.resolve(companion: model) == .reply)
        #expect(HUDActivity.resolve(companion: model, voice: .preparing, hasSound: true) == .preparing)
        let quiet = HUDActivity.resolve(companion: model, voice: .listening)
        let active = HUDActivity.resolve(companion: model, voice: .listening, hasSound: true)
        #expect(quiet.expression == .listening && active.expression == .micActivity)
        #expect(quiet.label.title == "Listening" && active.label.title == quiet.label.title)
        #expect(quiet.hidesSessionDetails && active.hidesSessionDetails)
        #expect(HUDActivity.resolve(companion: model, voice: .listening, hasSound: true, reduceMotion: true) == quiet)
        #expect(HUDActivity.resolve(companion: model, voice: .transcribing, hasSound: true) == .transcribing)
        #expect(HUDActivity.resolve(companion: model, voice: .readyForReview, reviewing: true) == .reviewing)
        #expect(HUDActivity.resolve(companion: model, voice: .cancelled) == .stopped)
        #expect(HUDActivity.resolve(companion: model, voice: .blocked) == .blocked)
    }

    @Test func activeLiveMicGatesReactionAndReplyStaysSilent() {
        var model = CompanionModel()
        model.transition(to: .listening)
        model.updateAudioLevel(0.5)
        #expect(HUDActivity.resolve(companion: model, sharing: true) == .sharing)
        #expect(HUDActivity.resolve(companion: model, liveMic: true) == .microphone)
        #expect(HUDActivity.resolve(companion: model, liveMic: true, reduceMotion: true) == .listening)
        model.updateAudioLevel(0)
        model.displayReply("Done", listening: true)
        #expect(HUDActivity.resolve(companion: model, liveMic: true).expression == .reply)
        #expect(model.state == .listening)
        model.updateAudioLevel(0.2)
        #expect(HUDActivity.resolve(companion: model, liveMic: true) == .microphone)
        model.updateAudioLevel(0)
        #expect(HUDActivity.resolve(companion: model, liveMic: true) == .listening)
    }

    @Test func localVoicePhasesSuppressCompletedBubbleButAllowCurrentStreamingText() {
        var model = CompanionModel()
        model.displayReply("An earlier reply", listening: false)
        for voice: VoiceControlActivity in [.preparing, .listening, .transcribing, .readyForReview] {
            let phase = HUDActivity.resolve(companion: model, voice: voice, hasSound: true,
                                            reviewing: voice == .readyForReview)
            #expect(phase.hidesConversationBubble(isStreaming: false, voice: voice, localVoiceAvailable: true))
            #expect(!phase.hidesConversationBubble(isStreaming: true, voice: voice, localVoiceAvailable: true))
        }
        #expect(!HUDActivity.resolve(companion: model)
            .hidesConversationBubble(isStreaming: false, voice: .idle, localVoiceAvailable: true))
    }

    @Test(arguments: [VoiceControlActivity.cancelled, .blocked])
    func stoppedOrBlockedLocalVoiceKeepsCompletedBubbleHidden(voice: VoiceControlActivity) {
        var model = CompanionModel()
        model.displayReply("An earlier reply", listening: false)
        let phase = HUDActivity.resolve(companion: model, voice: voice)
        #expect(phase == (voice == .cancelled ? .stopped : .blocked))
        #expect(voice.hidesHUDSessionDetails(localVoiceAvailable: true))
        #expect(phase.hidesConversationBubble(isStreaming: false, voice: voice, localVoiceAvailable: true))
        #expect(!phase.hidesConversationBubble(isStreaming: false, voice: voice, localVoiceAvailable: false))
        #expect(!phase.hidesConversationBubble(isStreaming: true, voice: voice, localVoiceAvailable: true))
    }

    @Test func newMicrophoneSamplesDoNotHideWrittenVoiceFeedback() {
        var model = CompanionModel()
        model.finishTask(status: "completed", text: "Previous task", listening: true)
        let clarification = "Repeat after Canopy or type your request."
        model.displayVoiceFeedback(clarification)
        #expect(model.outcome == .finished)
        model.updateAudioLevel(0.5)
        #expect(HUDActivity.resolve(companion: model, liveMic: true) == .reply)
        #expect(model.statusText == clarification && model.state == .listening)
        model.transition(to: .thinking, text: "Working…")
        #expect(HUDActivity.resolve(companion: model, running: true, liveMic: true) == .thinking)
    }

    @Test func taskPhasesAndReceiptsUseStructuredStateOnly() {
        var model = CompanionModel()
        model.statusText = "Listening… Written reply. Finished."
        #expect(HUDActivity.resolve(companion: model) == .idle)
        for (state, phase): (CompanionState, HUDActivity) in [
            (.thinking, .thinking), (.acting, .working), (.confirming, .waiting), (.guiding, .guiding)
        ] {
            model.transition(to: state, text: "Stopped")
            #expect(HUDActivity.resolve(companion: model, running: true) == phase)
        }
        #expect(HUDActivity.thinking.expression == .working && HUDActivity.working.expression == .working)
        for (status, phase): (String, HUDActivity) in [
            ("completed", .finished), ("stopped", .stopped), ("denied", .blocked),
            ("failed", .blocked), ("stale", .blocked), ("blocked", .blocked),
            ("unverified", .unverified), ("preview", .idle), ("response", .idle), ("unknown", .idle)
        ] {
            model.finishTask(status: status, text: "Successful reply", listening: false)
            #expect(HUDActivity.resolve(companion: model) == phase)
            #expect(model.expression == .neutral)
        }
        model.transition(to: .stopped)
        #expect(HUDActivity.resolve(companion: model) == .stopped)
        model.transition(to: .idle)
        #expect(HUDActivity.resolve(companion: model) == .idle)
    }
}
