import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("AX control verification")
struct AXControlPolicyTests {
    @Test func detectHumanChecksWithoutTreatingNormalLabelsAsChallenges() {
        for label in ["Verify you're human", "Confirm  that you are a human", "Checking your browser…",
                      "hCaptcha", "reCAPTCHA", "I’m not a robot", "सत्यापित करें कि आप इंसान हैं"] {
            #expect(AXControlPolicy.humanCheck(in: label))
        }
        for label in ["Human resources", "Verify email", "Robot settings", "Draft"] {
            #expect(!AXControlPolicy.humanCheck(in: label))
        }
    }

    private func element(_ label: String = "Show Grid", role: String = "AXCheckBox", enabled: Bool = true,
                         secure: Bool = false, ref: Int = 7) -> AXElementSnapshot {
        .init(ref: ref, role: role, label: label, frame: [0, 0, 20, 20], enabled: enabled, secure: secure)
    }

    private func command(kind: String = "ax_press", args: String = "{}", ref: String = "7") throws -> DesktopAction {
        let raw = #"{"kind":"\#(kind)","cmd_id":"1","args":\#(args),"element":\#(ref)}"#
        return try JSONDecoder().decode(DesktopAction.self, from: Data(raw.utf8))
    }

    @Test func onlyExactUniqueLabelsQualify() {
        let items = [element(), element("Show Grid", ref: 8)]
        #expect(AXControlPolicy.uniqueRef(matching: "Show Grid", in: [element()]) == 7)
        #expect(AXControlPolicy.uniqueRef(matching: "Grid", in: items) == nil)
        #expect(AXControlPolicy.uniqueRef(matching: "Show Grid", in: items) == nil)
        #expect(AXControlPolicy.uniqueRef(matching: "Show Grid", in: [element(secure: true)]) == nil)
        #expect(AXControlPolicy.uniqueRef(matching: "", in: [element("")]) == nil)
        #expect(AXControlPolicy.uniqueRef(matching: "[REDACTED]", in: [element("[REDACTED]")]) == nil)
    }

    @Test func onlySingleReferencePressCanToggle() throws {
        let item = element()
        let one = try command(kind: "click", args: #"{"button":"left","count":1}"#)
        #expect(AXControlPolicy.expectedState(for: one, snapshot: item, elements: [item], observed: 1, current: 1) == 0)
        for action in try [command(kind: "double"), command(ref: "null"), command(ref: "3"),
                           command(args: #"{"x":123,"y":50}"#), command(args: #"{"count":2}"#),
                           command(args: #"{"button":"right"}"#)] {
            #expect(AXControlPolicy.expectedState(for: action, snapshot: item, elements: [item], observed: 0, current: 0) == nil)
        }
    }

    @Test func requiresObservableSafeTransition() throws {
        let action = try command()
        let radio = element("List View", role: "AXRadioButton")
        #expect(AXControlPolicy.expectedState(for: action, snapshot: radio, elements: [radio], observed: 0, current: 0) == 1)
        #expect(AXControlPolicy.expectedState(for: action, snapshot: radio, elements: [radio], observed: 1, current: 1) == nil)
        let box = element()
        #expect(AXControlPolicy.expectedState(for: action, snapshot: box, elements: [box], observed: 0, current: 1) == nil)
        #expect(AXControlPolicy.expectedState(for: action, snapshot: box, elements: [box], observed: 2, current: 2) == nil)
        for item in [element(role: "AXButton"), element("Allow payments"), element(enabled: false), element(secure: true)] {
            #expect(AXControlPolicy.expectedState(for: action, snapshot: item, elements: [item], observed: 0, current: 0) == nil)
        }
    }
}
