import Foundation
import Testing
@testable import CanopyBrainClient

/// A literal command may arrive without a Brain review flag. The Mac must
/// still decide from the destination. No AX calls, input events or monitors.
@MainActor
struct LiteralTypingTests {
    private enum Expected { case run, ask, refuse }

    private func check(_ field: RiskControl, _ expected: Expected) async throws {
        for mode in [BrainExecutionMode.drive, .background] {
            for text in ["Canopy test", "password"] {
                let gate = LiveExecutionAuthority(mode: mode)
                let admitted = gate.admit(startMonitor: { { true } })
                try #require(admitted)
                let revision = try #require(gate.activeRevision)
                let now = Date().timeIntervalSince1970
                let wire: [String: Any] = ["cmd_id": "c", "kind": "type", "args": ["text": text], "permit": [
                    "permit_id": "p", "session_id": "s", "cmd_id": "c", "target_app": field.bundle,
                    "issued_at": now, "expires_at": now + 20, "frame_seq": 0, "signature": String(repeating: "0", count: 64)
                ]]
                let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
                let literal = try #require(action.args.text)
                #expect(action.args.review == nil)
                try #require(gate.beginCommand(revision: revision, expiresAt: now + 20))
                var questions = 0, writes = 0
                func risk() -> ActionRisk {
                    GeneralAction.recheck(field, field) { .text(literal, into: $0, replaces: false) }
                }
                let result = await GeneralAction.perform(action, authority: gate, risk: risk(),
                    confirm: { _ in questions += 1; return false }, current: { true }, recheck: risk,
                    write: { writes += 1; return .delivered }, effect: { .verified("Fixture") }, evidence: "Fixture")
                let context = "\(mode) \(field.bundle) [\(field.label)] \(text)"
                #expect(questions == (expected == .ask ? 1 : 0), "\(context)")
                #expect(writes == (expected == .run ? 1 : 0), "\(context)")
                #expect(gate.endCommand(result).ok == (expected == .run), "\(context)")
            }
        }
    }

    @Test func nativeDecisionWithoutBrainReview() async throws {
        for app in ["com.apple.mail", "com.apple.AddressBook", "com.apple.reminders", "com.apple.iCal"] {
            try await check(RiskControl(role: "AXTextArea", label: "Body", bundle: app), .ask)
        }
        for label in ["Code", "Username", "Credential", ""] {
            try await check(RiskControl(role: "AXTextField", label: label, bundle: "com.example.app"), .ask)
        }
        for (subrole, label) in [("AXSecureTextField", "Draft"), ("", "Password"), ("", "OTP")] {
            let secure = AXTreeCrawler.isSecureField(role: "AXTextField", subrole: subrole, title: label, descriptionText: "")
            try #require(secure)
            try await check(RiskControl(role: "AXTextField", subrole: subrole, label: label,
                                        bundle: "com.apple.mail", secure: secure), .refuse)
        }
        try await check(RiskControl(role: "AXTextField", label: "Draft", bundle: "com.example.app"), .run)
        try await check(RiskControl(role: "AXTextArea", bundle: "com.apple.TextEdit"), .run)
    }

    @Test func developmentEditorsWithoutBrainReview() async throws {
        for app in ["com.microsoft.VSCode", "com.jetbrains.intellij", "com.apple.dt.Xcode"] {
            try await check(RiskControl(role: "AXTextArea", label: "Source", bundle: app), .ask)
        }
    }
}
