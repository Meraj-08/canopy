import Foundation
import Testing
@testable import CanopySpeech

struct VoiceTests {
    @Test func activityFollowsActualCaptureAndTranscriptionPhases() throws {
        var state = VoiceState()
        #expect(VoiceControlActivity(phase: state.phase, stopped: .idle) == .idle)
        let request = state.begin()
        let token = try #require(request)
        #expect(VoiceControlActivity(phase: state.phase, stopped: .idle) == .preparing)
        let recorded = state.advance(token)
        #expect(recorded)
        #expect(VoiceControlActivity(phase: state.phase, stopped: .idle) == .listening)
        let transcribing = state.advance(token)
        #expect(transcribing)
        #expect(VoiceControlActivity(phase: state.phase, stopped: .idle) == .transcribing)
        state.cancel()
        #expect(VoiceControlActivity(phase: state.phase, stopped: .cancelled) == .cancelled)
        #expect(VoiceControlActivity(phase: state.phase, stopped: .blocked) == .blocked)
    }

    @Test func cancelledRecordingRejectsLateResult() throws {
        var state = VoiceState()
        let firstRequest = state.begin()
        let previous = try #require(firstRequest)
        let started = state.advance(previous)
        #expect(started)
        let stopped = state.advance(previous)
        #expect(stopped)
        state.cancel()
        let retry = state.begin()
        let current = try #require(retry)
        let rejected = !state.advance(previous)
        #expect(rejected)
        let dropped = state.finish(previous, final: "Open Mail") == nil
        #expect(dropped)
        #expect(state.id == current)
        #expect(state.phase == .authorizing)
    }

    @Test func onlyOneFinalTranscript() throws {
        var state = VoiceState()
        let request = state.begin()
        let token = try #require(request)
        let secondRequestDenied = state.begin() == nil
        #expect(secondRequestDenied)
        let started = state.advance(token)
        #expect(started)
        #expect(state.phase == .recording)
        let ignoredPartial = state.finish(token, final: "Partial") == nil
        #expect(ignoredPartial)
        let stopped = state.advance(token)
        #expect(stopped)
        #expect(state.phase == .transcribing)
        let preservedHindi = state.finish(token, final: "  सफ़ारी खोलो\n") == "सफ़ारी खोलो"
        #expect(preservedHindi)
        #expect(state.phase == .idle)
        let ignoredDuplicate = state.finish(token, final: "Open Safari") == nil
        #expect(ignoredDuplicate)
    }

    @Test func silenceProducesNoCommand() throws {
        var state = VoiceState()
        let request = state.begin()
        let token = try #require(request)
        let started = state.advance(token)
        #expect(started)
        let stopped = state.advance(token)
        #expect(stopped)
        let ignoredSilence = state.finish(token, final: "\n ") == nil
        #expect(ignoredSilence)
        #expect(state.id == nil)
    }

    @Test func hindiPrefersLocalWhisper() {
        let language = VoiceLanguage.hindi
        #expect(language.backend(appleListed: true, localReady: true, allowNetwork: false) == .whisper)
        #expect(language.backend(appleListed: true, localReady: true, allowNetwork: true) == .apple)
        #expect(language.backend(appleListed: false, localReady: true, allowNetwork: false) == .whisper)
        #expect(language.backend(appleListed: false, localReady: false, allowNetwork: false) == .unavailable)
        #expect(VoiceLanguage.english.backend(appleListed: true, localReady: true, allowNetwork: false) == .apple)
    }

    @Test func localeProbe() {
        for language in VoiceLanguage.allCases {
            print("Apple Speech", language.rawValue, language.supported ? "listed" : "not listed")
        }
        #expect(VoiceLanguage.hindi.whisperCode == "hi")
    }
}
