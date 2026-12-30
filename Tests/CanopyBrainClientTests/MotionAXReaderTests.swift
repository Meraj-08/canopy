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

extension MotionAXReaderTests {
    @Test(arguments: ["stable", "empty", "grow", "growEmpty", "limit", "shrink", "short", "failure", "late"])
    func countAndCopy(_ scenario: String) throws {
        let window = AXUIElementCreateApplication(.max)
        let group = AXUIElementCreateApplication(.max - 1)
        let original = AXUIElementCreateApplication(.max - 2)
        let twin = AXUIElementCreateApplication(.max - 3)
        var time = ContinuousClock.now
        let end = time + .milliseconds(700)
        let reader = MotionAXReader(budget: .init(deadline: end), now: { time }, configure: { _, _ in true })
        let empty = ["empty", "growEmpty"].contains(scenario)
        var children = empty ? [] : [original]
        var counts = 0
        let result = reader.children(group, scenario == "limit" ? 1 : empty ? 0 : 2, count: { _, count in
            counts += 1
            count = children.count
            if counts == 1 && ["grow", "growEmpty", "limit"].contains(scenario) { children.append(twin) }
            if counts == 2 && scenario == "failure" { return .cannotComplete }
            if counts == 2 && scenario == "late" { time = end }
            return .success
        }, copy: { _, length, values in
            values = Array(children.prefix(scenario == "short" ? 0 : length)) as CFArray
            if scenario == "shrink" { children.removeAll() }
            return .success
        })
        #expect((result.status == .complete) == ["stable", "empty"].contains(scenario))
        let reference = try #require(MotionReference(.init(element: AnyHashable(original), role: "AXCanvas",
            frame: .zero, parents: [AnyHashable(group), AnyHashable(window)])))
        let match = reference.matches(window: window, limit: 4, current: { true },
            readRole: { $0 == original || $0 == twin ? "AXCanvas" : "AXGroup" },
            parent: { $0 == group ? window : group },
            children: { node, _ in node == group ? result : (node == window ? [group] : [], .complete) })
        #expect(match == (scenario == "stable"))
    }

    @Test(arguments: ["initial", "final", "cumulative", "justInTime", "initialVeto", "finalVeto", "comparison"])
    func consentBudget(_ scenario: String) throws {
        let start = ContinuousClock.now
        let end = start + .milliseconds(700)
        var time = start
        var checks = 0
        var comparisons = 0
        let refusal = MotionRefusal(target: .init(element: 1, role: "AXButton", frame: .zero, parents: [2]),
            session: "ss", command: "move-task_12345678-c", expiry: Date().timeIntervalSince1970 + 10,
            frameDeadline: start + .seconds(2), comparisonNow: { time }, sourceCurrent: {
                checks += 1
                #expect(MotionComparison.deadline == end)
                let cap = MotionComparison.privacyDeadline(at: time)
                #expect(cap == (checks == 1 ? start + .milliseconds(450) : end))
                if checks == 1 {
                    time += .milliseconds(scenario == "initial" ? 701 : 300)
                    return scenario != "initialVeto"
                }
                time += .milliseconds(scenario == "final" ? 451 : scenario == "cumulative" ? 300 : 299)
                return scenario != "finalVeto"
            }) { true }
        let event = try #require(BrainServerEvent.parse(jsonString: MotionReceiptTests.raw, expectedSession: "ss"))
        try #require(refusal.acknowledge(event, draft: UUID()))
        let text = "Move the pointer to that same target"
        let result = refusal.request(text, typed: true, draft: UUID()) { _ in
            comparisons += 1
            #expect(MotionComparison.deadline == end)
            time += .milliseconds(scenario == "comparison" ? 400 : 100)
            return true
        }
        #expect(result == (scenario == "justInTime"))
        #expect(comparisons == (scenario.hasPrefix("initial") ? 0 : 1))
        #expect(checks == (scenario.hasPrefix("initial") || scenario == "comparison" ? 1 : 2))
        #expect(MotionComparison.deadline == nil)
        #expect(!refusal.request(text, typed: true, draft: UUID(), compare: { _ in true }))
    }
}
