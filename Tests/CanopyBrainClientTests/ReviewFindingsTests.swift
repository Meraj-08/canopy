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

    // 5. The scan hides this field, and the classifier refuses it as well.
    @Test func oneTimeCodeStaysRefusedEndToEnd() {
        for (title, description, placeholder) in [("One-time code", "", ""), ("", "One-time code", ""), ("", "", "One-time code")] {
            let secure = AXTreeCrawler.isSecureField(role: "AXTextField", subrole: "", title: title,
                                                     descriptionText: description, placeholder: placeholder)
            #expect(secure)
            var field = RiskControl(role: "AXTextField", label: "One-time code", bundle: "com.example.browser")
            field.secure = secure
            #expect(ActionRisk.text("482913", into: field, replaces: false) == .refuse("Canopy does not type into secure fields."))
            #expect(ActionRisk.press(field) == .refuse("Canopy does not operate secure fields."))
        }
    }

    // 3. Repeats, tied to the control and to a change right after the input.
    @MainActor private final class Goal {
        let broker: ExecutionBroker, grant: ExecutionBroker.Grant
        private var next = 0
        init() throws {
            broker = try ExecutionBroker(directory: URL.temporaryDirectory.appending(path: UUID().uuidString))
            guard case .accepted(let grant) = try broker.admit(caller: "local", request: "1", body: "goal")
            else { throw ExecutionBroker.Failure.unavailable }
            self.grant = grant
        }
        func command(_ kind: String, element: Int? = nil, args: [String: Any] = [:]) throws -> DesktopAction {
            next += 1
            var wire: [String: Any] = ["cmd_id": "c\(next)", "kind": kind, "args": args]
            wire["element"] = element
            return try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
        }
        func run(_ action: DesktopAction, target: Int?, _ result: DesktopResult, asking: Bool = false, general: Bool = true) throws {
            try broker.consumeDesktopAction(grant, action: action, sessionID: "s", sourceBundle: "x", target: target,
                                            asking: asking, general: general)
            broker.returned(grant, result: result, opensStep: general && ExecutionBroker.opensStep(action, result))
        }
        func repeats(_ action: DesktopAction, target: Int?) -> Bool {
            broker.mayHaveRun(action, sourceBundle: "x", target: target)
        }
    }

    @Test func aNewNumberOrReviewFlagDoesNotMakeARepeatNew() throws {
        let goal = try Goal()
        try goal.run(goal.command("ax_press", element: 5), target: 0, .dispatched("x", changed: false))
        #expect(try goal.repeats(goal.command("ax_press", element: 8), target: 0))
        #expect(try goal.repeats(goal.command("click", element: 5, args: ["review": "required"]), target: 0))
        #expect(try !goal.repeats(goal.command("ax_press", element: 5), target: 1)) // Another control.
        #expect(throws: ExecutionBroker.Failure.revoked) {
            try goal.run(goal.command("ax_press", element: 8), target: 0, .dispatched("x", changed: false))
        }
        try goal.run(goal.command("ax_press", element: 8), target: 0, .dispatched("x", changed: false), asking: true)
        #expect(try goal.repeats(goal.command("ax_press", element: 8), target: 0)) // One answer, one input.
    }

    @Test func approvedSendSurvivesRedraw() throws {
        let goal = try Goal()
        let name = ExecutionBroker.ControlName(role: "AXButton", label: "Send")
        let send = try goal.command("ax_press", element: 1)
        try goal.broker.consumeDesktopAction(goal.grant, action: send, sessionID: "s", sourceBundle: "x",
                                             target: 0, name: name)
        var result = DesktopResult.dispatched("changed", changed: true)
        result.approved = true
        goal.broker.returned(goal.grant, result: result, opensStep: true)
        let next = try goal.command("ax_press", element: 2)
        #expect(goal.broker.mayHaveRun(next, sourceBundle: "x", target: 1, name: name))
        #expect(!goal.broker.mayHaveRun(next, sourceBundle: "y", target: 1, name: name))
    }

    @Test func onlyItsOwnChangeReopensAnInput() throws {
        let goal = try Goal()
        try goal.run(goal.command("ax_press", element: 5), target: 0, .dispatched("x", changed: true))
        #expect(try !goal.repeats(goal.command("ax_press", element: 5), target: 0))
        try goal.run(goal.command("ax_press", element: 6), target: 1, .dispatched("x", changed: true))
        #expect(try goal.repeats(goal.command("ax_press", element: 5), target: 0))
        try goal.run(goal.command("type", args: ["text": "hi"]), target: 2, .dispatched("x", changed: true))
        #expect(try goal.repeats(goal.command("type", args: ["text": "hi"]), target: 2))
        #expect(try !goal.repeats(goal.command("type", args: ["text": "hi"]), target: 3)) // Another field.
    }

    @Test func declineBlocksRedrawButAsksAboutAnotherVisibleRow() throws {
        let goal = try Goal()
        let name = ExecutionBroker.ControlName(role: "AXButton", label: "Reply")
        try goal.broker.consumeDesktopAction(goal.grant, action: goal.command("ax_press", element: 1),
                                             sessionID: "s", sourceBundle: "x", target: 0, name: name)
        goal.broker.returned(goal.grant, result: .refused("Declined"))
        #expect(throws: ExecutionBroker.Failure.self) {
            try goal.broker.consumeDesktopAction(goal.grant, action: goal.command("ax_press", element: 2),
                                                 sessionID: "s", sourceBundle: "x", target: 1, name: name)
        }
        let ask = try goal.broker.consumeDesktopAction(goal.grant, action: goal.command("ax_press", element: 3),
                                                       sessionID: "s", sourceBundle: "x", target: 2, name: name,
                                                       stillVisible: { $0 == 0 })
        #expect(ask)
    }

    @Test func approvedReturnFollowsFocus() throws {
        let goal = try Goal()
        let first = try goal.command("press", args: ["keys": "return", "review": "required"])
        try goal.run(first, target: 0, .dispatched("changed", changed: true))
        #expect(try goal.repeats(goal.command("press", args: ["keys": "enter"]), target: 1))
        #expect(try !goal.repeats(goal.command("press", args: ["keys": "tab"]), target: 1))
    }

    @Test func navigationNeedsVerificationAndPreservesDeclines() throws {
        for kind in ["scroll", "focus"] {
            let goal = try Goal()
            let declined = try goal.command("ax_press", element: 8)
            try goal.run(declined, target: 1, .refused("Declined"))
            let nav = try goal.command(kind)
            try goal.run(nav, target: 0, .success("verified"))
            #expect(throws: ExecutionBroker.Failure.self) {
                try goal.run(goal.command("ax_press", element: 8), target: 1, .success("bad"), asking: true)
            }
            try goal.run(goal.command("ax_press", element: 9), target: 2, .dispatched("x", changed: true))
            #expect(!goal.repeats(nav, target: 0))
            try goal.run(goal.command(kind), target: 0, .dispatched("x", changed: true))
            #expect(goal.repeats(nav, target: 0))
            #expect(try goal.repeats(goal.command("ax_press", element: 9), target: 2))
        }
    }

    @Test func aRefusalReopensOnlyItself() throws {
        let goal = try Goal()
        try goal.run(goal.command("ax_press", element: 5), target: 0, .refused("stale", refresh: true))
        try goal.run(goal.command("ax_press", element: 5), target: 0, .dispatched("x", changed: false))
        try goal.run(goal.command("ax_press", element: 6), target: 1, .refused("You did not approve this step."))
        #expect(throws: ExecutionBroker.Failure.revoked) {
            try goal.run(goal.command("ax_press", element: 6), target: 1, .dispatched("x", changed: true))
        }
        #expect(try goal.repeats(goal.command("ax_press", element: 5), target: 0))
    }

    @Test func olderSessionsNeverRunTheSameBodyTwice() throws {
        let goal = try Goal()
        try goal.run(goal.command("ax_press", element: 5), target: nil, .refused("stale", refresh: true), general: false)
        #expect(throws: ExecutionBroker.Failure.revoked) {
            try goal.run(goal.command("ax_press", element: 5), target: nil, .refused("x"), general: false)
        }
    }

    @Test func aRepeatAlwaysAsksAndSaysWhy() async throws {
        let now = Date().timeIntervalSince1970
        let wire: [String: Any] = ["cmd_id": "c", "kind": "ax_press", "element": 1, "args": [:], "permit": [
            "permit_id": "p", "session_id": "s", "cmd_id": "c", "target_app": "com.example.app",
            "issued_at": now, "expires_at": now + 60, "frame_seq": 0, "signature": String(repeating: "0", count: 64)]]
        let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
        for (risk, expected) in [(ActionRisk.run, "This may already have been sent."),
                                 (.ask("Risky."), "This may already have been sent. Risky.")] {
            let gate = LiveExecutionAuthority(mode: .background)
            try #require(gate.admit(detector: nil))
            try #require(gate.beginCommand(revision: try #require(gate.activeRevision), expiresAt: now + 60))
            var shown: String?, wrote = false
            let result = await GeneralAction.perform(action, authority: gate, risk: risk, repeated: true,
                confirm: { shown = $0; return false }, current: { true }, recheck: { risk },
                write: { wrote = true; return .delivered }, effect: { .none }, evidence: "Pressed.")
            #expect(shown == expected && !wrote && result.dispatchCertainty == .notSent)
        }
    }
}
