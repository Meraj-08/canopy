import Foundation
import Testing
@testable import CanopySpeech

struct VoiceTests {
    @Test func managedModelOverrideRequiresExplicitMatchingHelper() {
        let whisper = VoiceSelection(.whisper, language: .english, revision: "pin")
        let model = URL(fileURLWithPath: "/fixture/ggml-base.bin")
        let helper = URL(fileURLWithPath: "/fixture/Contents/MacOS/whisper-cli")
        var env = ["CANOPY_WHISPER_MODEL": model.path]
        #expect(whisper.conflict(environment: env, helper: helper, model: model))
        #expect(!VoiceSelection(.typing, language: .english).conflict(environment: env, helper: nil, model: nil))
        env["CANOPY_WHISPER_BIN"] = helper.path
        #expect(!whisper.conflict(environment: env, helper: helper, model: model))
        env["CANOPY_WHISPER_BIN"] = "/other"
        #expect(whisper.conflict(environment: env, helper: helper, model: model))
    }

    @Test func recordingMeterUsesHysteresisAndRejectsNonfiniteSamples() {
        #expect(!VoiceMeter.detectsSound(rms: 0, previouslyActive: true))
        #expect(!VoiceMeter.detectsSound(rms: 0.025, previouslyActive: false))
        #expect(VoiceMeter.detectsSound(rms: 0.04, previouslyActive: false))
        #expect(VoiceMeter.detectsSound(rms: 0.025, previouslyActive: true))
        #expect(!VoiceMeter.detectsSound(rms: 0.01, previouslyActive: true))
        #expect(!VoiceMeter.detectsSound(rms: .infinity, previouslyActive: false))
        #expect(!VoiceMeter.detectsSound(rms: .nan, previouslyActive: true))
    }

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

    @Test func stopInvalidatesPermissionCaptureAndTranscriptionCallbacks() throws {
        for phase in [VoiceState.Phase.authorizing, .recording, .transcribing] {
            var state = VoiceState()
            let request = state.begin()
            let token = try #require(request)
            if phase == .recording || phase == .transcribing {
                let started = state.advance(token)
                #expect(started)
            }
            if phase == .transcribing {
                let released = state.advance(token)
                #expect(released)
            }
            #expect(state.phase == phase)
            state.cancel()
            let lateStart = state.advance(token)
            let lateTranscript = state.finish(token, final: "Open Mail")
            #expect(!lateStart)
            #expect(lateTranscript == nil)
            #expect(VoiceControlActivity(phase: state.phase, stopped: .cancelled) == .cancelled)
        }
    }

    @Test func stoppedMicrophoneAndSkippedCaptureTimeAreGaps() {
        var capture = MicrophoneContinuity(startedAt: 100)
        let first = capture.isContinuous(recording: true, position: 0.1, now: 100.1)
        let shortDelay = capture.isContinuous(recording: true, position: 0.2, now: 100.3)
        let stalled = capture.isContinuous(recording: true, position: 0.2, now: 100.7)
        let stopped = capture.isContinuous(recording: false, position: 0.7, now: 100.7)
        let restarted = capture.isContinuous(recording: true, position: 0.1, now: 100.8)
        #expect(first)
        #expect(shortDelay)
        #expect(!stalled)
        #expect(!stopped)
        #expect(!restarted)
    }

    @Test func microphoneGapInvalidatesTheCaptureBeforeReview() throws {
        var state = VoiceState()
        let request = state.begin()
        let token = try #require(request)
        let started = state.advance(token)
        #expect(started)
        var capture = MicrophoneContinuity(startedAt: 100)
        if !capture.isContinuous(recording: true, position: 0.1, now: 101) { state.cancel() }
        let staleRelease = state.advance(token)
        #expect(!staleRelease)
        let nextRequest = state.begin()
        let nextToken = try #require(nextRequest)
        let staleTranscript = state.finish(token, final: "कैलकुलेटर खोलो")
        #expect(staleTranscript == nil)
        #expect(state.id == nextToken)
    }

    @Test(arguments: [
        "Please stop now!", "Hey Canopy, cancel the current task.", "I’ll take over.",
        "Canopy, please, halt.", "I will take it from here.", "Stop voice capture.",
        "stop it", "stop karo", "abort karo",
        "कैनोपी, कृपया रुको।", "रद्द करो।", "रद करो।", "मैं संभाल लूँगी।",
        "बन्द करो", "बंद कीजिए", "छोड़ो", "मत करो", "स्टॉप", "कैंसल करो", "सुनना बन्द करो",
        "Canopy, ruko abhi!", "Cancel karo", "main sambhal lunga.",
        "bandh karo", "bandh kar do", "ruk ja", "roko roko", "rokiye", "mat karo", "nahi, band karo"
    ])
    func standaloneMultilingualInterrupts(_ transcript: String) {
        #expect(SpokenInterrupt.matches(transcript))
    }

    @Test(arguments: [
        "Stop by the store.", "Do not stop.", "She said stop.", "Dictate stop.",
        "Please type the word stop.", "Tell them I will take it from here.", "I'll take it from here tomorrow.",
        "रुको मत।", "लिखो रुको।", "लिखो बंद करो।", "लिखो नहीं, कल वाला।",
        "Ruko mat.", "Band mat karo.", "Likho band karo aur ruko.", "Likho nahi, kal wala.",
        "She said ruko.", "He wrote band karo.", "Actually I like band karo.",
        "Canopy", "Open Safari"
    ])
    func surroundingSpeechDoesNotBecomeAnInterrupt(_ transcript: String) {
        #expect(!SpokenInterrupt.matches(transcript))
    }

    @Test func conversationalTakeoverWaitsForTheFinalTranscript() {
        #expect(SpokenInterrupt.matches("Stop.", isFinal: false))
        #expect(!SpokenInterrupt.matches("I will take it from here", isFinal: false))
        #expect(SpokenInterrupt.matches("I will take it from here", isFinal: true))
        #expect(!SpokenInterrupt.matches("I will take it from here tomorrow", isFinal: true))
    }

    @Test func wakeAddressMustStartTheRequestAndPreservesThePayload() {
        #expect(SpokenInterrupt.addressedText("Hey Canopy, Open Mail.") == "Open Mail.")
        #expect(SpokenInterrupt.addressedText("कैनोपी, सफ़ारी खोलो।") == "सफ़ारी खोलो।")
        #expect(SpokenInterrupt.addressedText("Canopy, Safari kholo.") == "Safari kholo.")
        #expect(SpokenInterrupt.addressedText("Canopy,") == nil)
        #expect(SpokenInterrupt.addressedText("We can ask Canopy, open Mail.") == nil)
        #expect(SpokenInterrupt.addressedText("Canopying is a word.") == nil)
    }

    @Test func reviewedTranscriptsYieldOnlyWrittenDraftsAfterTheWakeGate() {
        #expect(ReviewedTranscript.interpret(" \n ", requiresWake: true) == .empty)
        #expect(ReviewedTranscript.interpret("Open Mail.", requiresWake: true) == .needsWake)
        #expect(ReviewedTranscript.interpret("Canopy", requiresWake: true) == .needsWake)
        #expect(ReviewedTranscript.interpret("कैनोपी, सफ़ारी खोलो।", requiresWake: true) == .draft("सफ़ारी खोलो।"))
        #expect(ReviewedTranscript.interpret("  Safari kholo. ", requiresWake: false) == .draft("Safari kholo."))
        #expect(ReviewedTranscript.interpret("Canopy, dictate stop.", requiresWake: true) == .draft("dictate stop."))
        for phrase in [
            "Stop!", "कैनोपी, रुको।", "Canopy, ruko abhi.",
            "Canopy, sunna band karo.", "Canopy, stop stop.",
            "Canopy, rukiye.", "Canopy, मैं संभालता हूं।",
            "Canopy, no stop.", "Canopy, band karo, Safari kholo.",
        ] {
            #expect(ReviewedTranscript.interpret(phrase, requiresWake: true) == .stop)
        }
        #expect(ReviewedTranscript.interpret("Canopy, stop by the store.", requiresWake: true) == .draft("stop by the store."))
        #expect(ReviewedTranscript.interpret("Canopy, band karo aur Safari kholo.", requiresWake: true) == .draft("band karo aur Safari kholo."))
        #expect(ReviewedTranscript.interpret("Stop, I said, is the word to type.", requiresWake: false) == .draft("Stop, I said, is the word to type."))
        #expect(ReviewedTranscript.interpret("Stop, unlike save, is a short word.", requiresWake: false) == .draft("Stop, unlike save, is a short word."))
        #expect(ReviewedTranscript.interpret("Stop, open and close are the three labels.", requiresWake: false) == .draft("Stop, open and close are the three labels."))
        #expect(ReviewedTranscript.interpret("Stop, open wide.", requiresWake: false) == .draft("Stop, open wide."))
        #expect(ReviewedTranscript.interpret("band karo, Safari kholo.", requiresWake: false) == .draft("band karo, Safari kholo."))
    }

    @Test @MainActor func deviceMonitorRejectsMissingAndReplacementInput() {
        var current: UInt32?
        let monitor = VoiceInputDeviceMonitor(currentInput: { current })
        let missing = monitor.start { Issue.record("Missing hardware must not start a watch.") }
        #expect(!missing)
        current = 4
        let started = monitor.start { Issue.record("A stopped watch must not interrupt.") }
        #expect(started)
        #expect(monitor.isCurrent)
        current = 5
        #expect(!monitor.isCurrent)
        current = nil
        #expect(!monitor.isCurrent)
        monitor.stop()
        current = 4
        #expect(!monitor.isCurrent)
    }

    @Test @MainActor func deviceMonitorStopsOnUnplugAndRequiresASeparateStart() async {
        var current: UInt32? = 4
        let monitor = VoiceInputDeviceMonitor(currentInput: { current })
        await confirmation("One interruption") { interrupted in
            var count = 0
            let started = monitor.start {
                count += 1
                interrupted()
            }
            #expect(started)
            current = nil
            for _ in 0..<40 where count == 0 {
                try? await Task.sleep(for: .milliseconds(50))
            }
            current = 5
            #expect(!monitor.isCurrent)
            #expect(count == 1)
        }
        monitor.stop()
    }

    @Test func explicitSelectionNeverFallsBack() throws {
        for language in VoiceLanguage.allCases {
            let whisper = VoiceSelection(.whisper, language: language, revision: "pin")
            let apple = VoiceSelection(.apple, language: language)
            for live in [true, false] {
                #expect(whisper.available(continuous: live, appleOnDevice: true, verifiedRevision: "pin"))
                #expect(!whisper.available(continuous: live, appleOnDevice: true, verifiedRevision: "other"))
                #expect(apple.available(continuous: live, appleOnDevice: true, verifiedRevision: "pin") == (!live && language != .hinglish))
                #expect(!apple.available(continuous: live, appleOnDevice: false, verifiedRevision: "pin"))
            }
            #expect(whisper.conflict(environment: ["CANOPY_STT": "openai"], helper: nil, model: nil))
            #expect(whisper.conflict(environment: ["CANOPY_WHISPER_MODEL": "/other"], helper: nil, model: nil))
            #expect(!whisper.conflict(environment: ["CANOPY_STT": "local"], helper: nil, model: nil))
            #expect(try JSONDecoder().decode(VoiceSelection.self, from: JSONEncoder().encode(whisper)) == whisper)
        }
    }

    @Test @MainActor func deviceMonitorTracksSelectedDeviceAndRejectsMissingOrUnplugged() async {
        var selectedID: UInt32?
        let monitor = VoiceInputDeviceMonitor()
        // Missing selected microphone fails closed instead of falling back to system default.
        let missing = monitor.start(targetDevice: { selectedID }) {
            Issue.record("Missing selected device must not start a watch.")
        }
        #expect(!missing)
        selectedID = 42
        await confirmation("Selected device unplug triggers one interruption") { interrupted in
            var count = 0
            let started = monitor.start(targetDevice: { selectedID }) {
                count += 1
                interrupted()
            }
            #expect(started)
            #expect(monitor.isCurrent)
            selectedID = nil
            for _ in 0..<40 where count == 0 {
                try? await Task.sleep(for: .milliseconds(50))
            }
            // Replugging with a new device ID still requires an explicit new start.
            selectedID = 43
            #expect(!monitor.isCurrent)
            #expect(count == 1)
        }
        monitor.stop()
    }

    @Test @MainActor func partialTranscriptUpdatesPreviewOnlyAndClearsOnStop() throws {
        let voice = VoiceSession()
        var delivered: [String] = []
        let token = try #require(voice.beginShortcut(stillHeld: { true }) { delivered.append($0) })
        // Partial updates are ignored while still authorizing.
        voice.applyPartialTranscript("Open Safari", token: token, isFinal: false)
        #expect(voice.liveTranscript.isEmpty)
        #expect(delivered.isEmpty)
        // Final clears live words without delivering from the partial path.
        voice.applyPartialTranscript("Open Safari", token: token, isFinal: true)
        #expect(voice.liveTranscript.isEmpty)
        #expect(delivered.isEmpty)
        // Stop on a partial cancels immediately without delivering anything.
        voice.stop()
        #expect(voice.liveTranscript.isEmpty)
        #expect(delivered.isEmpty)
    }

    @Test @MainActor func microphoneResolutionSequenceCoversUsbToDefaultAndUnplugged() {
        let builtIn = VoiceInputDevice(id: "built-in-uid", name: "MacBook Pro Microphone", audioDeviceID: 10)
        let usb = VoiceInputDevice(id: "usb-uid", name: "USB Desk Mic", audioDeviceID: 42)

        // 1. USB mic selected while connected -> exact USB device.
        #expect(VoiceInputDeviceMonitor.resolve(selectedUID: "usb-uid", available: [builtIn, usb]) == .selected(usb))
        #expect(VoiceInputDeviceMonitor.confirmBinding(expected: usb.audioDeviceID, actual: 42) == nil)
        // Mismatched CoreAudio readback fails closed instead of recording from the wrong mic.
        #expect(VoiceInputDeviceMonitor.confirmBinding(expected: usb.audioDeviceID, actual: 10) == VoiceInputDeviceMonitor.bindingFailedMessage)

        // 2. Stop, switch to System default (nil) -> systemDefault (never retains USB 42).
        #expect(VoiceInputDeviceMonitor.resolve(selectedUID: nil, available: [builtIn, usb]) == .systemDefault)
        // 3. USB unplugged, System default selected -> still allowed on default.
        #expect(VoiceInputDeviceMonitor.resolve(selectedUID: nil, available: [builtIn]) == .systemDefault)
        // 4. USB unplugged, USB still selected -> fails closed with plain message.
        #expect(VoiceInputDeviceMonitor.resolve(selectedUID: "usb-uid", available: [builtIn]) == .unavailable(VoiceInputDeviceMonitor.selectedUnavailableMessage))
    }

    @Test func codesUsedByLocalRecognition() {
        #expect(VoiceLanguage.english.whisperCode == "en")
        #expect(VoiceLanguage.hindi.whisperCode == "hi")
        #expect(VoiceLanguage.hinglish.whisperCode == "auto")
    }

    @Test func whisperPartialPreviewStabilizesAndAllowsHindiHinglishCorrections() {
        // Monotonic growth and shorter-window flicker suppression.
        #expect(WhisperPartialPreview.stabilize(previous: "", candidate: "Open") == "Open")
        #expect(WhisperPartialPreview.stabilize(previous: "Open", candidate: "Open Safari") == "Open Safari")
        #expect(WhisperPartialPreview.stabilize(previous: "Open Safari", candidate: "Open") == "Open Safari")
        // Rejects replacement/control characters while preserving previous preview.
        #expect(WhisperPartialPreview.stabilize(previous: "Open", candidate: "bad\u{FFFD}text") == "Open")
        #expect(WhisperPartialPreview.stabilize(previous: "Open", candidate: "bad\u{0000}text") == "Open")
        // Preserves Devanagari combining marks and allows substantive Hindi/Hinglish corrections.
        #expect(WhisperPartialPreview.stabilize(previous: "Kal meeting", candidate: "कल मीटिंग") == "कल मीटिंग")
        #expect(WhisperPartialPreview.stabilize(previous: "कैनोपी नोट्स", candidate: "कैनोपी") == "कैनोपी नोट्स")
        #expect(WhisperPartialPreview.stabilize(previous: "खोलो", candidate: "खेलो") == "खेलो")
    }

    @Test func whisperPartialPreviewWindowGatingAndArguments() {
        #expect(!WhisperPartialPreview.shouldRunWindow(byteCount: 8_000, lastByteCount: 0))
        #expect(WhisperPartialPreview.shouldRunWindow(byteCount: 19_200, lastByteCount: 0))
        #expect(!WhisperPartialPreview.shouldRunWindow(byteCount: 25_000, lastByteCount: 19_200))
        #expect(WhisperPartialPreview.shouldRunWindow(byteCount: 38_400, lastByteCount: 19_200))
        #expect(WhisperPartialPreview.runArguments(
            modelPath: "/models/base.bin",
            languageCode: "hi",
            audioPath: "/tmp/partial.wav",
            outputPrefix: "/tmp/partial"
        ) == ["-m", "/models/base.bin", "-l", "hi", "-f", "/tmp/partial.wav", "-otxt", "-of", "/tmp/partial", "-nt", "-np"])
    }

    @Test func whisperPartialPreviewSnapshotPatchesWavSizesIncludingPaddingChunk() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appendingPathComponent("command.wav")
        let dst = dir.appendingPathComponent("partial.wav")
        let pcm = Data(repeating: 0x01, count: 16_000)

        // Build a RIFF/WAVE header with zeroed sizes plus an intermediate FLLR chunk.
        var wav = Data("RIFF".utf8)
        wav.append(Data(count: 4)) // placeholder RIFF size
        wav.append(Data("WAVE".utf8))
        wav.append(Data("fmt ".utf8))
        var fmtSize = UInt32(16).littleEndian
        withUnsafeBytes(of: &fmtSize) { wav.append(contentsOf: $0) }
        wav.append(Data(count: 16))
        wav.append(Data("FLLR".utf8))
        var fllrSize = UInt32(4).littleEndian
        withUnsafeBytes(of: &fllrSize) { wav.append(contentsOf: $0) }
        wav.append(Data(count: 4))
        let dataChunkOffset = wav.count
        wav.append(Data("data".utf8))
        wav.append(Data(count: 4)) // placeholder data size
        wav.append(pcm)
        try wav.write(to: src)

        let bytes = WhisperPartialPreview.snapshotWav(from: src, to: dst)
        #expect(bytes == pcm.count)
        let patched = try Data(contentsOf: dst)
        let riffSize = patched.subdata(in: 4..<8).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        let dataSize = patched.subdata(in: (dataChunkOffset + 4)..<(dataChunkOffset + 8)).withUnsafeBytes {
            $0.loadUnaligned(as: UInt32.self).littleEndian
        }
        #expect(Int(riffSize) == patched.count - 8)
        #expect(Int(dataSize) == pcm.count)

        // Non-WAV input fails closed cleanly.
        let invalid = dir.appendingPathComponent("invalid.wav")
        try Data("not a wav".utf8).write(to: invalid)
        #expect(WhisperPartialPreview.snapshotWav(from: invalid, to: dst) == nil)
    }

    @Test func earlyStopMatchesEnglishHindiAndHinglishPartials() {
        #expect(SpokenInterrupt.matches("Stop", isFinal: false))
        #expect(SpokenInterrupt.matches("रुको", isFinal: false))
        #expect(SpokenInterrupt.matches("ruko", isFinal: false))
        #expect(SpokenInterrupt.matches("band karo", isFinal: false))
    }
}

struct ShortcutVoiceTests {
    @MainActor @Test func releaseDuringPreparationAndStaleCancellation() throws {
        // No suspension before cancellation, so no audio or permission APIs run.
        let voice = VoiceSession()
        let first = voice.beginShortcut(stillHeld: { false }) { _ in Issue.record("Unexpected draft") }
        let token = try #require(first)
        #expect(voice.activity == .preparing)
        voice.endShortcut(token, review: true)
        #expect(voice.activity == .cancelled)
        let second = voice.beginShortcut(stillHeld: { false }) { _ in Issue.record("Unexpected draft") }
        let next = try #require(second)
        voice.endShortcut(token, review: false)
        #expect(voice.ownsShortcut(next))
        voice.stop()
        voice.endShortcut(next, review: true)
        #expect(!voice.isActive)
    }
}
