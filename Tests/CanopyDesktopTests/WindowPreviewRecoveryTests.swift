import Foundation
import Testing
@testable import CanopyDesktop

struct WindowPreviewRecoveryTests {
    private let initial = CGRect(x: 20, y: 40, width: 800, height: 500)
    private let moved = CGRect(x: 520, y: 40, width: 900, height: 500)

    @Test func usesTheSameDocumentsNewGeometryForPlacement() throws {
        let start = try WindowPreviewRecovery.startFrame(
            live: moved, secondRead: moved,
            matchingDocuments: 1, includesReviewedWindow: true
        )
        let goal = CGRect(x: 520, y: 40, width: 600, height: 500)
        #expect(WindowStep.plan(from: start, to: goal) == [.resize(goal.size)])
    }

    @Test func rejectsMissingDuplicateOrReplacementTargets() {
        for (count, same) in [(0, false), (2, true), (1, false)] {
            #expect(throws: DesktopError.self) {
                try WindowPreviewRecovery.startFrame(
                    live: moved, secondRead: moved,
                    matchingDocuments: count, includesReviewedWindow: same
                )
            }
        }
    }

    @Test func rejectsALookalikeInTheOriginalGeometry() {
        #expect(throws: DesktopError.self) {
            try WindowPreviewRecovery.startFrame(
                live: initial, secondRead: initial,
                matchingDocuments: 1, includesReviewedWindow: false
            )
        }
    }

    @Test func rejectsUnstableOrInvalidGeometry() {
        for (liveFrame, secondRead) in [(moved, initial), (CGRect.zero, CGRect.zero)] {
            #expect(throws: DesktopError.self) {
                try WindowPreviewRecovery.startFrame(
                    live: liveFrame, secondRead: secondRead,
                    matchingDocuments: 1, includesReviewedWindow: true
                )
            }
        }
    }

    @Test func requiresALocalFileIdentity() {
        #expect(WindowPreviewRecovery.documentPath(nil) == nil)
        #expect(WindowPreviewRecovery.documentPath("Untitled") == nil)
        #expect(WindowPreviewRecovery.documentPath("https://example.com/draft.txt") == nil)
        #expect(WindowPreviewRecovery.documentPath("file://example.com/draft.txt") == nil)
        #expect(WindowPreviewRecovery.documentPath("file:///tmp/canopy%20draft.txt")?.hasSuffix("/canopy draft.txt") == true)
    }
}
