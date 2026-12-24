import Foundation
import Testing
@testable import Canopy

struct DrivePauseTests {
    @Test func ageAndExplicitConfirmation() {
        let start = ContinuousClock.now
        var pause = DrivePause()
        pause.hold(UUID(), now: start)
        let early = pause.allowsResume(confirmed: false, now: start + .seconds(299))
        #expect(early)
        let boundary = pause.allowsResume(confirmed: false, now: start + .seconds(300))
        #expect(!boundary)
        #expect(pause.reviewing)
        let late = pause.allowsResume(confirmed: false, now: start + .seconds(600))
        #expect(!late)
        let confirmed = pause.allowsResume(confirmed: true, now: start + .seconds(600))
        #expect(confirmed)
    }

    @Test func expiresEvenWhenConfirmed() {
        let start = ContinuousClock.now
        let id = UUID()
        var pause = DrivePause()
        pause.hold(id, now: start)
        let review = pause.allowsResume(confirmed: false, now: start + .seconds(600))
        #expect(!review)
        let expired = pause.allowsResume(confirmed: true, now: start + .seconds(1860))
        #expect(!expired)
        #expect(pause.id == nil && pause.revoked.contains(id))
    }

    @Test func stopDuringReconnectSurvivesStaleAcknowledgment() {
        let first = UUID(), second = UUID()
        var pause = DrivePause()
        pause.hold(first)
        pause.stop()
        let sent = pause.revoked
        #expect(pause.id == nil && sent == [first])
        pause.hold(second)
        pause.beginResume()
        pause.stop()
        pause.acknowledge(sent)
        #expect(pause.revoked == [second])
        let stopped = pause.allowsResume(confirmed: true)
        #expect(!stopped)
    }
}
