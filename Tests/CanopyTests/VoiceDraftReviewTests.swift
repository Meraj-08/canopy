import ApplicationServices
import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

struct VoiceDraftReviewTests {
    @Test func offerNeedsExplicitRevealAndExpires() {
        let now = ContinuousClock.now
        var review = VoiceDraftReview()
        #expect(review.reveal(now: now) == nil)
        review.offer(.calculator, now: now)
        #expect(review.stage == .available)
        #expect(review.reveal(now: now.advanced(by: .seconds(20))) == nil)
        #expect(review.reveal(now: now.advanced(by: .seconds(19))) == "Open Calculator")
        #expect(review.stage == .editing)
        review.offer(.safari, now: now)
        #expect(review.reveal(now: now) == nil)
        review = VoiceDraftReview()
        #expect(review.reveal(now: now) == nil)
    }

    @Test func recordingGenerationAndWindowMustStillMatch() throws {
        let pid: pid_t = 12345
        let first = DesktopTarget(pid: pid, bundle: "com.apple.TextEdit", window: AXUIElementCreateApplication(pid))
        let original = try #require(first)
        let changed = DesktopTarget(pid: pid, bundle: "com.apple.TextEdit", window: nil)
        let id = UUID()
        let binding = VoiceDraftBinding(recording: id, captureGeneration: 7, screenGeneration: 4, target: original)
        #expect(binding.matches(recording: id, generation: 7, screenGeneration: 4, target: original))
        #expect(!binding.matches(recording: id, generation: 8, screenGeneration: 4, target: original))
        #expect(!binding.matches(recording: UUID(), generation: 7, screenGeneration: 4, target: original))
        #expect(!binding.matches(recording: id, generation: 7, screenGeneration: 5, target: original))
        #expect(!binding.matches(recording: id, generation: 7, screenGeneration: 4, target: changed))
        #expect(!binding.matches(recording: id, generation: 7, screenGeneration: 4, target: nil))
    }

    @Test func editsStayOnTheSupportedLocalCommandPath() {
        #expect(VoiceDraftCommand(draft: "  open SAFARI ") == .safari)
        #expect(VoiceDraftCommand(draft: "Scroll down") == .scrollDown)
        for text in ["Open Safari; post it", "Open Passwords", "Scroll down\nScroll up", "  "] {
            #expect(VoiceDraftCommand(draft: text) == nil)
        }
    }
}
