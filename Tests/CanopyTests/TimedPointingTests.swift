import Foundation
import Testing
import CanopySpeech
import CanopyBrainClient
@testable import Canopy

@MainActor
struct TimedPointingTests {
    private let first = VoicePointer(point: CGPoint(x: 15, y: 22), display: 1, window: 2, pid: 3)
    private let second = VoicePointer(point: CGPoint(x: 90, y: 33), display: 4, window: 5, pid: 6)

    @Test(arguments: [false, true])
    func slowIdentificationCannotCreateAnInCueSample(moved: Bool) {
        let session = VoiceSession()
        var time = 0.050
        var position = first
        session.identifyPointer = { _ in
            time = 0.110
            if moved { position = second }
            return nil
        }
        let sample = session.currentPointer(read: { position }, now: { time })
        #expect(sample.time == 0.050)
        #expect(sample.pointer == (moved ? nil : first))
        var recording = VoiceTake(id: UUID(), baseline: first, at: 0)
        recording.sample(sample.pointer, at: sample.time)
        recording.sample(position, at: 0.160)
        let cue = VoiceSegment(text: "that", start: 0.070, end: 0.150)
        recording.revise("click that", origin: 0, segments: [cue])
        #expect(recording.pointer(during: cue) == nil)
    }

    private func take() -> VoiceTake {
        var take = VoiceTake(id: UUID(), baseline: first, at: 100)
        for index in 1...20 {
            take.sample(index < 8 ? first : second, at: 100 + Double(index) / 20)
        }
        return take
    }

    @Test func submissionNeverFallsBackToAnUnboundClick() throws {
        for text in ["click that", "इसको क्लिक करो", "isko click karo"] {
            let draft = GoalDraft()
            var recording = take()
            recording.revise(text, origin: 100, segments: [.init(text: text, start: 0.1, end: 0.2)])
            draft.reviewShortcut(text, take: recording)
            #expect(draft.spokenRequest?.points?.first?.point == first.point)
            _ = draft.voiceHints.current(at: .now + .seconds(61))
            #expect(draft.spokenRequest != nil && draft.spokenRequest?.points == nil)
            draft.editorText.wrappedValue = ""
            draft.editorText.wrappedValue = text
            #expect(draft.spokenRequest == nil)
            draft.text = ""
            recording.revise(text, origin: nil, segments: [])
            draft.reviewShortcut(text, take: recording)
            #expect(draft.spokenRequest != nil && draft.spokenRequest?.points == nil)
        }
    }

    @Test func realSubmissionRefusesMissingTimingAndStopClearsDraftEvidence() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.activeMode = .guide
        session.setHUDVisible(true)
        var recording = take()
        recording.revise("click that", origin: nil, segments: [])
        session.draft.reviewShortcut("click that", take: recording)
        #expect(!session.submitDraft())
        #expect(session.draft.notice == LiveSessionController.pointAgain)
        #expect(!session.isRunning && session.currentTurn == nil)
        session.draft.text = ""
        recording.revise("click that", origin: 100, segments: [.init(text: "that", start: 0.1, end: 0.2)])
        session.draft.reviewShortcut("click that", take: recording)
        session.pendingSpokenPoints = try #require(session.draft.spokenRequest?.points)
        session.emergencyStop()
        #expect(session.pendingSpokenPoints == nil && session.draft.voiceHint == nil)
    }

    @Test func orderedMovesAndPreviousAppAlias() {
        for (start, end) in [("move this", "here"), ("इसको", "यहाँ रख दो"), ("isko", "yahan move karo")] {
            let text = start + " " + end
            var recording = take()
            recording.revise(text, origin: 100, segments: [
                .init(text: start, start: 0.1, end: 0.2), .init(text: end, start: 0.6, end: 0.7)])
            let draft = GoalDraft()
            draft.reviewShortcut(text, take: recording)
            #expect(draft.spokenRequest?.points?.map(\.point) == [first.point, second.point])
        }
        #expect(SpokenRequest(text: "इसको", hint: nil) == nil)
        #expect(SpokenRequest(text: "don't click that", hint: nil) == nil)
    }

    @Test func zeroOffsetWithDelayedSampling() {
        var recording = VoiceTake(id: UUID(), baseline: first, at: 99.99)
        for index in 0...17 {
            recording.sample(first, at: 100.02 + Double(index) / 20)
        }
        recording.revise("that", origin: 100, segments: [.init(text: "that", start: 0, end: 0.9)])
        #expect(VoiceHint("that", take: recording)?.points == [first])
    }

    @Test func betweenSamplesCannotUseEarlierPoint() {
        var recording = VoiceTake(id: UUID(), baseline: first, at: 100)
        recording.sample(second, at: 100.05)
        recording.revise("that", origin: 100, segments: [.init(text: "that", start: 0.01, end: 0.04)])
        #expect(VoiceHint("that", take: recording)?.points == nil)
    }

    @Test func whisperOffsets() throws {
        let json = #"{"transcription":[{"text":" यहाँ","offsets":{"from":120,"to":460}}]}"#
        let segment = try #require(VoiceSegment.whisper(Data(json.utf8)).first)
        #expect(segment.start == 0.12 && segment.end == 0.46)
        #expect(VoiceSegment.whisper(Data("{}".utf8)).isEmpty)
        var recording = take()
        recording.revise("यहाँ", origin: 100, segments: [segment])
        recording.revise("यहाँ", origin: 100, segments: [])
        #expect(VoiceHint("यहाँ", take: recording)?.timing == .unavailable)
    }

    @Test func orderedLanguages() {
        for word in ["that", "this", "यह", "इसे", "इसको", "yeh", "ise", "isko"] {
            for destination in ["here", "यहाँ", "yahan"] {
                #expect(PointingReference.cues(in: "Move \(word), \(destination)!") == [word == "that" ? .that : .thisOne, .moveItHere])
            }
        }
        #expect(PointingReference.cues(in: "other thesis somewhere otherwise").isEmpty)
    }

    @Test func revisedBeforeDelivery() throws {
        var recording = take()
        recording.revise("here", origin: 100, segments: [.init(text: "here", start: 0.6, end: 0.7)])
        let partial = recording.revision
        recording.revise("move this here", origin: 100, segments: [
            .init(text: "move this", start: 0.1, end: 0.2),
            .init(text: "here", start: 0.6, end: 0.7)
        ])
        let hint = try #require(VoiceHint("move this here", take: recording))
        #expect(hint.revision != partial)
        #expect(hint.points == [first, second])
        #expect(VoiceHint("copy this here", take: recording)?.points == nil)
        #expect(VoiceHint("move that here", take: recording)?.points == nil)
        recording.revise("इसको", origin: 100, segments: [.init(text: "इसको", start: 0.1, end: 0.2)])
        #expect(VoiceHint("इसको", take: recording)?.points == [first])
        recording.revise("इसको", origin: nil, segments: [])
        #expect(VoiceHint("इसको", take: recording)?.timing == .unavailable)
        #expect(VoiceHint("इसको", take: recording)?.points == nil)
    }

    @Test func stagingAndExpiry() throws {
        var recording = take()
        recording.revise("isko", origin: 100, segments: [.init(text: "isko", start: 0.1, end: 0.2)])
        let draft = GoalDraft()
        draft.text = "existing"
        draft.reviewShortcut("isko", take: recording)
        #expect(draft.voiceHint == nil)
        draft.loadTranscript("isko")
        #expect(draft.voiceHint?.points == [first])
        draft.editorText.wrappedValue = "open Mail"
        draft.editorText.wrappedValue = "isko"
        #expect(draft.voiceHint == nil)
        draft.text = ""
        draft.reviewShortcut("isko", take: recording)
        draft.resetVoiceReview()
        #expect(draft.voiceHint == nil)
        draft.text = ""
        draft.reviewShortcut("isko", take: recording)
        #expect(draft.voiceHints.current(at: .now + .seconds(61)) == nil)
        #expect(draft.voiceHint == nil)
        draft.text = ""
        draft.reviewShortcut("isko", take: recording)
        let submitted = PanelDraftGate.submit("isko", draft: draft, isPrivate: false) {
            #expect(draft.voiceHint?.points == [first])
            draft.text = ""
            return true
        }
        #expect(submitted)
        #expect(draft.voiceHint == nil)
    }

    @Test func missingSamplesAndPendingDiscard() {
        var recording = take()
        recording.revise("that", origin: 100, segments: [.init(text: "that", start: 0.1, end: 0.2)])
        let draft = GoalDraft()
        draft.text = "typed"
        draft.reviewShortcut("that", take: recording)
        draft.pendingTranscript = nil
        draft.loadTranscript("that")
        #expect(draft.voiceHint == nil)
        for index in 1...650 {
            recording.sample(second, at: 101 + Double(index) / 20)
        }
        #expect(VoiceHint("that", take: recording)?.points == nil)
        recording.revise("that", origin: 100, segments: [.init(text: "that", start: 1, end: 0)])
        #expect(VoiceHint("that", take: recording)?.timing == .unavailable)
    }

    @Test func uncertainSegmentAndOwnWindow() {
        var recording = take()
        recording.revise("move this here", origin: 100, segments: [.init(text: "move this here", start: 0.1, end: 0.7)])
        #expect(VoiceHint("move this here", take: recording)?.points == nil)
        recording.sample(VoicePointer(point: .zero, display: 1, window: 2, pid: getpid()), at: 101.05)
        recording.revise("yeh", origin: 100, segments: [.init(text: "yeh", start: 1.06, end: 1.07)])
        #expect(VoiceHint("yeh", take: recording)?.points == nil)
    }
}
