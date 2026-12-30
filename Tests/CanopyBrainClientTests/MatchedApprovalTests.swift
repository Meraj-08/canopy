import Foundation
import Testing
@testable import CanopyBrainClient

/// Drive has no trusted binding to the paired benchmark's fixture pages.
@MainActor
struct MatchedApprovalTests {
    private let chrome = "com.google.Chrome"

    @Test(arguments: ["Red", "Circle", "Green", "Square", "Blue", "Launch", "File"])
    func matchingPageLabelsAloneGrantNoAuthority(label: String) {
        var button = RiskControl(role: "AXButton", label: label, bundle: chrome, web: true)
        #expect(ActionRisk.drivePress(button).asks)
        button.hints = ["Delete account"]
        #expect(ActionRisk.drivePress(button) != .run)
        button.secure = true
        guard case .refuse = ActionRisk.drivePress(button) else {
            Issue.record("A secure control must be refused even with a familiar label")
            return
        }
    }

    @Test func carryFactDoesNotGrantBlanketWriteAccess() {
        var field = RiskControl(role: "AXTextField", label: "Reference", bundle: chrome, web: true)
        #expect(GeneralAction.reviewedText("KT-4821", into: field, replaces: false).asks)
        #expect(GeneralAction.reviewedText("KT-4821", into: field, replaces: true, approvedDestination: true).asks)
        field.secure = true
        guard case .refuse = GeneralAction.reviewedText("KT-4821", into: field, replaces: false, approvedDestination: true) else {
            Issue.record("A previous edit cannot authorize secure input")
            return
        }
    }

    enum Attempt: CaseIterable {
        case stale, refreshed, declined, stopped, movedDuringApproval, changedAtCommit, repeated, flagged
        case replacedDuringCoverCheck, windowChanged, documentChanged
    }

    @Test(arguments: Attempt.allCases)
    func targetMovesAndReviewBoundaries(_ attempt: Attempt) async throws {
        let gate = LiveExecutionAuthority(mode: .background)
        try #require(gate.admit(detector: nil))
        let now = Date().timeIntervalSince1970
        let wire: [String: Any] = ["cmd_id": "c", "kind": "ax_press", "element": 1,
            "args": attempt == .flagged ? ["review": "required"] : [:], "permit": [
                "permit_id": "p", "session_id": "s", "cmd_id": "c", "target_app": chrome,
                "issued_at": now, "expires_at": now + 60, "frame_seq": 1, "signature": String(repeating: "0", count: 64)
            ]]
        let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
        try #require(gate.beginCommand(revision: #require(gate.activeRevision), expiresAt: now + 60))
        let circle = RiskControl(role: "AXButton", label: "Circle", bundle: chrome, web: true)
        // Explicit review and repeat warnings must survive even a quiet base decision.
        let risk: ActionRisk = [.flagged, .repeated].contains(attempt) ? .run : .drivePress(circle)
        var current = attempt != .stale
        var window = 1
        var document = "A"
        var latest = risk
        var questions = 0
        var writes = 0
        let result = await GeneralAction.perform(action, authority: gate, risk: risk, repeated: attempt == .repeated,
            confirm: { _ in
                questions += 1
                if attempt == .stopped { gate.revoke() }
                if attempt == .movedDuringApproval { current = false }
                return ![.declined, .flagged, .repeated].contains(attempt)
            }, current: { current }, recheck: { latest }, ready: {
                if attempt == .changedAtCommit { latest = .refuse("Secure field") }
                return true
            }, grounded: {
                GeneralAction.matchesWindow(1, windows: [window], focused: window, main: window,
                    behind: false, owner: 42, pid: 42, document: document, observedDocument: "A")
            }, precommit: {
                if attempt == .replacedDuringCoverCheck { current = false }
                if attempt == .windowChanged { window = 2 }
                if attempt == .documentChanged { document = "B" }
                return nil
            }, write: { writes += 1; return .delivered }, effect: { .verified("Circle added") }, evidence: "")
        let outcome = gate.endCommand(result)
        #expect(questions == (attempt == .stale ? 0 : 1))
        #expect(writes == (attempt == .refreshed ? 1 : 0))
        #expect(outcome.verified == (attempt == .refreshed))
        if attempt != .refreshed { #expect(outcome.dispatchCertainty == .notSent) }
    }
}
