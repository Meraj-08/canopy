import Foundation
import Testing
@testable import Canopy

struct EditReviewAdmissionTests {
    private let now = ContinuousClock.now

    private func ticket(_ id: String = "review-1", generation: Int = 1,
                        revision: UInt64 = 1) -> EditReviewAdmission.Ticket {
        .init(reviewID: id, taskID: "task-1", generation: generation, revision: revision,
              deadline: now + .seconds(30))
    }

    @Test func approvalDeclineAndExpiryEachConsumeOneDecision() {
        for decision in [EditReviewAdmission.Decision.approve, .decline, .expired] {
            var admission = EditReviewAdmission()
            let review = ticket()
            let offered = admission.offer(review)
            #expect(offered)
            let duplicate = admission.offer(review)
            #expect(!duplicate)
            let time = decision == .expired ? review.deadline : now
            #expect(admission.resolve(review, allow: decision != .decline, generation: 1, revision: 1,
                                      now: time) == decision)
            #expect(admission.resolve(review, allow: true, generation: 1, revision: 1, now: time) == nil)
            let replayed = admission.offer(review)
            #expect(!replayed)
        }
    }

    @Test func stopAndReplacementFenceOldCallbacks() {
        var admission = EditReviewAdmission()
        let original = ticket()
        let offered = admission.offer(original)
        #expect(offered)
        #expect(admission.resolve(original, allow: true, generation: 1, revision: nil, now: now) == nil)
        #expect(admission.resolve(original, allow: true, generation: 2, revision: 1, now: now) == nil)
        #expect(admission.resolve(original, allow: true, generation: 1, revision: 2, now: now) == nil)
        admission.invalidate()
        #expect(admission.resolve(original, allow: true, generation: 1, revision: 1, now: now) == nil)
        let replacement = ticket("review-2", generation: 2, revision: 2)
        let replacementOffered = admission.offer(replacement)
        #expect(replacementOffered)
        #expect(admission.resolve(original, allow: true, generation: 2, revision: 2, now: now) == nil)
        #expect(admission.resolve(replacement, allow: false, generation: 2, revision: 2, now: now) == .decline)
    }
}
