import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

struct DrivePauseTests {
    @Test func correctedPlacementNeedsContinueForThisWindowAndRevision() throws {
        let checkpoint = UUID()
        let json = """
        [
          {"request":"open TextEdit","condition":"frontmost","state":"verified","done":true},
          {"request":"move TextEdit left","condition":"position","state":"pending","done":false,
           "placement":{"app":"TextEdit","window":22,"redirected":false}}
        ]
        """
        func review(_ correction: String?, window: Int = 22) throws -> DrivePause.PlacementReview? {
            let payload = json.replacingOccurrences(of: "22", with: String(window))
            let steps = try JSONDecoder().decode([TaskStep].self, from: Data(payload.utf8))
            return DrivePause.PlacementReview(checkpoint: checkpoint, steps: steps, correction: correction)
        }
        let normal = try review(nil)
        #expect(normal == nil)
        let right = try #require(try review("Actually, move TextEdit right"))
        let center = try #require(try review("Actually, move TextEdit center"))
        let changed = try #require(try review(right.request, window: 23))
        var pause = DrivePause()
        pause.hold(checkpoint)
        let immediate = pause.allowsResume(confirmed: false, placement: right)
        #expect(!immediate && pause.reviewing && pause.placementReview == right)
        #expect(!pause.acceptsSpokenResume)
        var cancelled = pause
        cancelled.stop()
        let afterStop = cancelled.allowsResume(confirmed: true, placement: right)
        #expect(!afterStop && cancelled.placementReview == nil && cancelled.revoked.contains(checkpoint))
        var expired = pause
        let tooLate = expired.allowsResume(confirmed: true, placement: right, now: .now + DrivePause.lifetime)
        #expect(!tooLate && expired.placementReview == nil && expired.revoked.contains(checkpoint))
        let stale = pause.allowsResume(confirmed: true, placement: changed)
        #expect(!stale)
        let replaced = pause.allowsResume(confirmed: true, placement: center)
        #expect(!replaced)
        let repeated = pause.allowsResume(confirmed: false, placement: center)
        #expect(!repeated)
        let approved = pause.allowsResume(confirmed: true, placement: center)
        #expect(approved)
        pause.beginResume()
        #expect(pause.placementReview == nil)
        let replay = pause.allowsResume(confirmed: true, placement: center)
        #expect(!replay)
        pause.hold(UUID())
        let otherTask = pause.allowsResume(confirmed: true, placement: center)
        #expect(!otherTask)
    }

    @Test func legacyProgressHasNoPlacementMetadata() throws {
        let json = """
        [{"request":"open TextEdit","condition":"frontmost","state":"verified","done":true},
         {"request":"move TextEdit left","condition":"position","state":"pending","done":false}]
        """
        let steps = try JSONDecoder().decode([TaskStep].self, from: Data(json.utf8))
        #expect(steps[1].placement == nil)
        let checkpoint = UUID()
        let review = DrivePause.PlacementReview(checkpoint: checkpoint, steps: steps, correction: "Actually, right")
        #expect(review == nil)
    }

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
