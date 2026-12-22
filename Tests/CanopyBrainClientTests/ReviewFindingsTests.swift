import Foundation
import Testing
@testable import CanopyBrainClient

/// Findings 7, 8 and 9 of the safety review at 0e39cbb. Each failed there first.
@MainActor
struct ReviewFindingsTests {
    // 7. A cut-short scan may hide a password field, a dialog or a twin.
    @Test(arguments: ["ax_press", "click", "select", "focus", "type", "ax_set", "press", "menu", "pixel_click", "scroll"])
    func incompleteScansRefuse(kind: String) {
        for general in [true, false] {
            #expect(DesktopActionExecutor.scanAllows(kind, scan: .complete, layer: .complete, general: general))
            for scan in [AXScanStatus.truncated, .unavailable, .ambiguous] {
                #expect(!DesktopActionExecutor.scanAllows(kind, scan: scan, layer: .complete, general: general))
            }
        }
    }

    // 8. The answer is about one address.
    @Test func linkAddressIsShownAndMustNotChange() {
        var link = RiskControl(role: "AXLink", label: "Here", bundle: "com.example.browser")
        link.web = true
        link.url = "https://a.example/one?x=1"
        #expect(ActionConfirmation.detail(window: "News", control: link).contains("https://a.example/one?x=1"))
        #expect(GeneralAction.same(link, link))
        var moved = link
        moved.url = "https://evil.example/two?x=1"
        #expect(!GeneralAction.same(link, moved))
        var renamed = link
        renamed.label = "There"
        #expect(!GeneralAction.same(link, renamed))
    }

    // 9. A clock or spinner proves nothing about an input that timed out.
    @Test func anUnrelatedChangeCannotSettleATimedOutSend() async throws {
        let now = Date().timeIntervalSince1970
        let wire: [String: Any] = ["cmd_id": "c", "kind": "ax_press", "element": 1, "args": [:], "permit": [
            "permit_id": "p", "session_id": "s", "cmd_id": "c", "target_app": "com.example.app",
            "issued_at": now, "expires_at": now + 60, "frame_seq": 0, "signature": String(repeating: "0", count: 64)]]
        let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
        for risk in [ActionRisk.ask("This may send or publish something."), .run] {
            let gate = LiveExecutionAuthority(mode: .background)
            try #require(gate.admit(detector: nil))
            try #require(gate.beginCommand(revision: try #require(gate.activeRevision), expiresAt: now + 60))
            let result = await GeneralAction.perform(action, authority: gate, risk: risk, confirm: { _ in true },
                current: { true }, recheck: { risk }, write: { .unknown }, effect: { .changed }, evidence: "Pressed.",
                timing: .init(settle: .milliseconds(40), interval: .milliseconds(10)))
            #expect(result.dispatchCertainty == .possiblySent && !result.ok)
        }
    }
}
