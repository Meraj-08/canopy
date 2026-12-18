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
}
