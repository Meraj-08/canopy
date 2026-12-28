import AppKit
import Testing
@testable import CanopyBrainClient

@MainActor
struct PreviewThumbnailEvidenceTests {
    @Test func positiveMarkOnly() {
        #expect(PreviewThumbnails.selection(status: .success, mark: "✓") == .selected)
        #expect(PreviewThumbnails.selection(status: .success, mark: "") == .unselected)
        #expect(PreviewThumbnails.selection(status: .noValue, mark: nil) == .unselected)
        for mark in ["-", "•", "✓✓", " ", nil] {
            #expect(PreviewThumbnails.selection(status: .success, mark: mark) == nil)
        }
        #expect(PreviewThumbnails.selection(status: .cannotComplete, mark: "✓") == nil)
        #expect(PreviewThumbnails.selection(status: .attributeUnsupported, mark: nil) == nil)
    }

    @Test func exactUniqueItem() {
        #expect(PreviewThumbnails.uniqueItem(["Hide Sidebar", "Thumbnails"], index: 1))
        for titles in [[], ["Table of Contents"], ["Thumbnails", "Thumbnails"], ["Thumbnails", "thumbnails…"]] {
            #expect(!PreviewThumbnails.uniqueItem(titles, index: 0))
        }
    }

    @Test func staleBeforeOrDuringReadCannotVerify() {
        for validity in [[false, true], [true, false]] {
            var checks = validity
            let read = PreviewThumbnails.read(current: { checks.removeFirst() }, sample: { .selected })
            #expect(read == nil)
            #expect(PreviewThumbnails.precommit(read)?.ok == false)
            #expect(PreviewThumbnails.effect(read) == .none)
        }
    }

    @Test func alreadyCheckedNeverPressesAndOnlyFreshSelectionVerifies() {
        let already = PreviewThumbnails.precommit(.selected)
        #expect(already?.dispatchCertainty == .notSent)
        #expect(already?.verified == true)
        #expect(already?.evidence == "AX Preview Thumbnails already checked")
        #expect(PreviewThumbnails.precommit(.unselected) == nil)
        #expect(PreviewThumbnails.effect(.unselected) == .none)
        #expect(PreviewThumbnails.effect(.selected) == .verified("AX Preview Thumbnails checked"))
    }

    @Test func menuDeliveryAndWireProof() async throws {
        typealias State = PreviewThumbnails.Selection
        let cases: [(State?, State?, Int, String?)] = [
            (.selected, nil, 0, "AX Preview Thumbnails already checked"),
            (.unselected, .selected, 1, "AX Preview Thumbnails checked"),
            (.unselected, .unselected, 1, nil),
            (.unselected, nil, 1, nil),
            (nil, .selected, 0, nil)
        ]
        for (before, after, expectedWrites, proof) in cases {
            let now = Date().timeIntervalSince1970
            let wire: [String: Any] = [
                "cmd_id": "c", "kind": "menu", "args": ["target": "View", "value": "Thumbnails"],
                "permit": ["permit_id": "p", "session_id": "s", "cmd_id": "c", "target_app": "com.apple.Preview",
                           "window_id": 51, "issued_at": now, "expires_at": now + 60, "frame_seq": 0,
                           "signature": String(repeating: "0", count: 64)]
            ]
            let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
            let gate = LiveExecutionAuthority(mode: .background)
            try #require(gate.admit(detector: nil))
            let revision = try #require(gate.activeRevision)
            try #require(gate.beginCommand(revision: revision, expiresAt: now + 60))
            var writes = 0
            let result = await GeneralAction.perform(action, authority: gate, risk: .run, confirm: nil,
                current: { true }, recheck: { .run }, requireVerification: true,
                precommit: { PreviewThumbnails.precommit(before) },
                write: { writes += 1; return .delivered },
                effect: { PreviewThumbnails.effect(after) }, evidence: "Menu pressed.", timing: .init(settle: .zero))
            let receipt = gate.endCommand(result).wire(id: action.id)
            #expect(writes == expectedWrites)
            #expect(receipt["verified"] as? Bool == (proof != nil))
            if let proof {
                #expect(receipt["evidence"] as? String == proof)
                #expect(receipt["dispatch_certainty"] as? String == (writes == 0 ? "not_sent" : "observed_effect"))
            }
        }
    }
}
