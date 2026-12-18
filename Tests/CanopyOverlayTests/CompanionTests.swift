import CoreGraphics
import Testing
@testable import CanopyOverlay

struct CompanionTests {
    @Test func companionStateTransitionsAndAudioClamping() {
        var buddy = CompanionModel()
        #expect(buddy.state == .idle)

        buddy.transition(to: .listening, text: "Listening in Hindi", target: CGPoint(x: 320, y: 180))
        buddy.updateAudioLevel(1.8)
        #expect(buddy.state == .listening)
        #expect(buddy.audioLevel == 1.0)
        #expect(buddy.guidanceTarget == CGPoint(x: 320, y: 180))

        buddy.updateAudioLevel(-0.5)
        #expect(buddy.audioLevel == 0.0)

        buddy.transition(to: .acting, text: "Clicking Search")
        #expect(buddy.state == .acting)
        #expect(buddy.audioLevel == 0.0)
    }

    @Test func micActivityNeedsListeningAndResetsAcrossWork() {
        var buddy = CompanionModel()
        buddy.transition(to: .listening)
        for (level, expected) in [(0.09, PipExpression.listening), (0.1, .micActivity),
                                  (0.07, .micActivity), (0.04, .listening), (1, .micActivity),
                                  (.nan, .listening)] {
            buddy.updateAudioLevel(level)
            #expect(buddy.expression == expected)
        }
        buddy.reduceMotion = true
        buddy.updateAudioLevel(1)
        #expect(buddy.expression == .listening)
        buddy.reduceMotion = false
        for state in CompanionState.allCases where state != .listening {
            buddy.transition(to: state)
            buddy.updateAudioLevel(1)
            let working = state == .thinking || state == .acting
            #expect(buddy.expression == (working ? .working : .neutral))
            buddy.transition(to: .listening)
            #expect(buddy.expression == .listening)
        }
    }

    @Test func replyKeepsMicDisclosureAndClearsOnSoundOrInterruption() {
        var buddy = CompanionModel()
        buddy.transition(to: .acting)
        buddy.displayReply("  ", listening: true)
        #expect(buddy.expression == .working)
        buddy.displayReply("Minimized Notes.", listening: true)
        #expect(buddy.badge.contains("Listening"))
        #expect(buddy.symbol == "waveform")
        buddy.updateAudioLevel(0.01)
        #expect(buddy.expression == .reply)
        buddy.updateAudioLevel(0.5)
        #expect(buddy.expression == .micActivity)
        buddy.updateAudioLevel(0)
        #expect(buddy.expression == .listening)
        buddy.displayReply("Hello", listening: false)
        #expect(buddy.expression == .reply)
        #expect(buddy.badge == "Reply")
        #expect(buddy.symbol == "text.bubble.fill")
        #expect(buddy.statusText == "Hello")
        buddy.transition(to: .stopped, text: "Interrupted")
        #expect(buddy.expression == .neutral)
        #expect(buddy.badge == "Stopped")
    }
}
