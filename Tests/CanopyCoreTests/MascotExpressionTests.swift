import CanopyCore
import Testing

@Suite struct MascotExpressionTests {
    @Test func tracksVoiceStagesOnlyWhenReported() {
        #expect(expression(voice: .idle) == .idle)
        #expect(expression(voice: .preparing) == .thinking)
        #expect(expression(voice: .listening, outcome: "Complete") == .listening)
        #expect(expression(voice: .transcribing) == .thinking)
        #expect(expression(voice: .readyForReview, outcome: "Cancelled") == .waitingApproval)
    }

    @Test func stoppingTakesPrecedenceOverSpeechAndWork() {
        #expect(expression(running: true, outcome: "Guiding") == .working)
        #expect(expression(speaking: true, running: true, outcome: "Guiding") == .working)
        #expect(expression(speaking: true, running: true, outcome: "Stopping") == .thinking)
        #expect(expression(outcome: "Guided") == .done)
    }

    @Test func usesReviewedInspectionKindOnlyWhileTheTaskRuns() {
        #expect(MascotExpression(voice: .idle, isSpeaking: false, isRunning: true,
                                 taskOutcome: "Running", isInspecting: true) == .thinking)
        #expect(MascotExpression(voice: .idle, isSpeaking: false, isRunning: false,
                                 taskOutcome: "Complete", isInspecting: true) == .done)
    }

    @Test func separatesStopFailureAndSuccess() {
        for result in ["Complete", "Verified", "Guided", "Previewed"] {
            #expect(expression(outcome: result) == .done)
        }
        for result in ["Blocked", "Incomplete", "Permission required", "Unavailable", "Guide ended"] {
            #expect(expression(outcome: result) == .blocked)
        }
        for result in ["Cancelled", "Stopped"] {
            #expect(expression(outcome: result) == .stopped)
        }
        #expect(expression(voice: .blocked) == .blocked)
        #expect(expression(voice: .cancelled) == .stopped)
        #expect(expression(running: true, outcome: "Complete") == .working)
    }

    @Test func supportsAnAccessibleDescriptionForEveryFace() {
        let labels = MascotExpression.allCases.map(\.label)
        #expect(labels.allSatisfy { !$0.isEmpty })
        #expect(Set(labels).count == labels.count)
        #expect(labels.count == 11)
    }

    private func expression(voice: MascotExpression.VoiceActivity = .idle, speaking: Bool = false,
                            running: Bool = false, outcome: String = "Ready") -> MascotExpression {
        MascotExpression(voice: voice, isSpeaking: speaking, isRunning: running, taskOutcome: outcome)
    }
}
