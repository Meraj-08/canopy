import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct ReviewFindingsTests {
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
}
