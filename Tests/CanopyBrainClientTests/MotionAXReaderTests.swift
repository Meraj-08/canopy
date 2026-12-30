import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct MotionAXReaderTests {
    @Test(arguments: ["AXHidden", kAXModalAttribute], ["unsupported", "absent", "false", "true", "error", "malformed"])
    func ancestorEvidence(_ key: String, _ scenario: String) throws {
        let window = AXUIElementCreateApplication(.max)
        let group = AXUIElementCreateApplication(.max - 1)
        let canvas = AXUIElementCreateApplication(.max - 2)
        let reference = try #require(MotionReference(.init(element: AnyHashable(canvas), role: "AXCanvas",
            frame: .zero, parents: [AnyHashable(group), AnyHashable(window)])))
        let reader = MotionAXReader(budget: .init(deadline: .now + .milliseconds(700)), configure: { _, _ in true }) {
            node, attribute in
            if attribute == kAXRoleAttribute {
                return (.success, (node == canvas ? "AXCanvas" : node == group ? "AXGroup" : "AXWindow") as CFString)
            }
            guard node == group, attribute == key else { return (.attributeUnsupported, nil) }
            switch scenario {
            case "error": return (.cannotComplete, nil)
            case "malformed": return (.success, "unknown" as CFString)
            case "absent": return (.noValue, nil)
            case "unsupported": return (.attributeUnsupported, nil)
            default: return (.success, NSNumber(value: scenario == "true"))
            }
        }
        let matched = reference.matches(window: window, limit: 3, current: { true },
            readRole: { reader.safeRole($0, bundle: "com.example.canvas") },
            parent: { $0 == canvas ? group : window },
            children: { node, _ in (node == window ? [group] : node == group ? [canvas] : [], .complete) })
        #expect(matched == ["unsupported", "absent", "false"].contains(scenario))
    }

    @Test(arguments: ["focus", "roles", "tabs", "final"])
    func sharedDeadline(_ scenario: String) {
        let nodes = (0..<32).map { AXUIElementCreateApplication(pid_t.max - pid_t($0)) }
        let deadline = ContinuousClock.now + .milliseconds(700)
        var time = deadline - .milliseconds(700)
        var calls = 0
        var timeouts: [Float] = []
        let reader = MotionAXReader(budget: .init(deadline: deadline), now: { time }, configure: { _, timeout in
            timeouts.append(timeout)
            return true
        }) { node, key in
            calls += 1
            #expect(time < deadline)
            if scenario == "tabs" || (scenario == "roles" && key == kAXRoleAttribute) ||
                (scenario != "roles" && key == kAXParentAttribute) { time += .milliseconds(30) }
            if key == kAXRoleAttribute { return (.success, "AXTab" as CFString) }
            if key == kAXSelectedAttribute { return (.success, kCFBooleanTrue) }
            guard let index = nodes.firstIndex(of: node), index + 1 < nodes.count else { return (.noValue, nil) }
            return (.success, nodes[index + 1])
        }
        if scenario == "final" {
            #expect(reader.element(nodes[0], kAXFocusedWindowAttribute) == nodes[1])
            #expect(timeouts == [0.04])
            time += .milliseconds(690)
            #expect(reader.available)
        }
        if scenario == "tabs" {
            #expect(!reader.tabsMatch(Dictionary(uniqueKeysWithValues: nodes.map { ($0, true) })))
        } else {
            #expect(reader.focusedArea(nodes[0]) == nil)
        }
        #expect(!reader.available)
        #expect(timeouts.last == 0.01)
        let stopped = calls
        #expect(reader.element(nodes[0], kAXFocusedWindowAttribute) == nil)
        #expect(!reader.tabsMatch([nodes[1]: true]))
        #expect(calls == stopped && timeouts.count == stopped)
    }
}
