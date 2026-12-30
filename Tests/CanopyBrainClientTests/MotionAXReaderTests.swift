import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct MotionAXReaderTests {
    @Test func livePassivePanelOnly() {
        let display = CGRect(x: -1440, y: 0, width: 1440, height: 900)
        let scope = WindowCaptureScope(pid: 100, bundle: "com.example.fixture", windowID: 51,
                                       bounds: display.insetBy(dx: 100, dy: 100))
        let owner = ProcessInfo.processInfo.processIdentifier
        func row(_ id: UInt32, _ pid: pid_t, _ frame: CGRect) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid,
             kCGWindowBounds as String: frame.dictionaryRepresentation]
        }
        @MainActor final class PassivePanel { var id: UInt32? = 72 }
        let panel = PassivePanel()
        var visibility = MotionVisibility { panel.id }
        func visible(_ covers: [[String: Any]]) -> Bool {
            visibility.windows = { covers + [row(scope.windowID, scope.pid, scope.bounds)] }
            return visibility.unobscured(at: CGPoint(x: -410, y: 200), scope: scope)
        }
        let old = row(72, owner, display), replacement = row(73, owner, display)
        #expect(visible([old]))
        panel.id = nil
        #expect(!visible([old]))
        panel.id = 73
        #expect(!visible([old]))
        #expect(visible([replacement]))
        #expect(!visible([replacement, old]))
        #expect(!visible([replacement, row(74, owner + 1, display)]))
        #expect(!visible([row(73, owner + 1, display)]))
    }

    @Test(arguments: ["valid", "stalled", "stop", "parent", "bounds", "unsupported", "canceled"])
    func hitHonorsRemainingBudget(_ scenario: String) async {
        let system = AXUIElementCreateApplication(.max)
        let canvas = AXUIElementCreateApplication(.max - 1)
        let window = AXUIElementCreateApplication(.max - 2)
        let end = ContinuousClock.now + .seconds(1)
        var time = end - .milliseconds(15)
        var stopped = false, reads = 0
        var timeouts = [Float]()
        let reader = MotionAXReader(budget: .init(deadline: end), now: { time }, configure: { _, timeout in
            #expect(!stopped && time < end && timeout > 0 && timeout <= 0.015)
            timeouts.append(timeout)
            return scenario != "unsupported"
        }) { node, key in
            #expect(!stopped && time < end)
            reads += 1
            switch key {
            case kAXPositionAttribute:
                var point = CGPoint.zero
                return (.success, AXValueCreate(.cgPoint, &point))
            case kAXSizeAttribute:
                if scenario == "bounds" { return (.attributeUnsupported, nil) }
                var size = CGSize(width: 100, height: 100)
                return (.success, AXValueCreate(.cgSize, &size))
            case kAXRoleAttribute:
                return (.success, (node == canvas ? "AXCanvas" : "AXWindow") as CFString)
            case kAXParentAttribute:
                if scenario == "parent" { time = end }
                if scenario == "stop" { stopped = true }
                return (.success, window)
            default: return (.attributeUnsupported, nil)
            }
        }
        reader.permitted = { !stopped }
        let bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
        let scope = WindowCaptureScope(pid: 100, bundle: "com.example.fixture", windowID: 51, bounds: bounds)
        let target = ManipulationBoundary.MotionIdentity(element: AnyHashable(canvas), role: "AXCanvas",
                                                        frame: bounds, parents: [AnyHashable(window)])
        let matched = await Task { @MainActor in
            if scenario == "canceled" { withUnsafeCurrentTask { $0?.cancel() } }
            return reader.matchesHit(target, goal: CGPoint(x: 50, y: 50), scope: scope, system: system) { handle in
                #expect(handle == system)
                time += .milliseconds(scenario == "stalled" ? 20 : 10)
                return canvas
            }
        }.value
        #expect(matched == (scenario == "valid"))
        if ["stalled", "unsupported", "canceled"].contains(scenario) {
            #expect(reads == 0)
            #expect(timeouts.count == (scenario == "canceled" ? 0 : 1))
        } else {
            #expect(timeouts.first == 0.015 && timeouts.dropFirst().allSatisfy { $0 == 0.005 })
        }
    }

    @Test(arguments: ["valid", "expired", "missing", "wrongType"])
    func freshBounds(_ scenario: String) {
        let node = AXUIElementCreateApplication(.max)
        let deadline = ContinuousClock.now + .milliseconds(700)
        var time = deadline - .milliseconds(100)
        var keys: [String] = []
        let reader = MotionAXReader(budget: .init(deadline: deadline), now: { time }, configure: { _, _ in true }) {
            _, key in
            keys.append(key)
            var origin = CGPoint(x: 10, y: 20)
            var size = CGSize(width: 30, height: 40)
            if key == kAXPositionAttribute {
                if scenario == "expired" { time = deadline }
                return (.success, AXValueCreate(.cgPoint, &origin))
            }
            if scenario == "missing" { return (.noValue, nil) }
            if scenario == "wrongType" { return (.success, "40" as CFString) }
            return (.success, AXValueCreate(.cgSize, &size))
        }
        let frame = reader.frame(node)
        #expect(frame == (scenario == "valid" ? CGRect(x: 10, y: 20, width: 30, height: 40) : nil))
        #expect(keys == (scenario == "expired" ? [kAXPositionAttribute] : [kAXPositionAttribute, kAXSizeAttribute]))
    }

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
            guard [kAXFocusedUIElementAttribute, kAXFocusedWindowAttribute, kAXParentAttribute].contains(key),
                  let index = nodes.firstIndex(of: node), index + 1 < nodes.count else { return (.noValue, nil) }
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
            #expect(reader.focusedArea(nodes[0], window: nodes[31]) == nil)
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
        let result = refusal.request(text, typed: true, draft: UUID(), authorityCurrent: { true }) { _ in
            comparisons += 1
            #expect(MotionComparison.deadline == end)
            time += .milliseconds(scenario == "comparison" ? 400 : 100)
            return true
        }
        #expect(result == (scenario == "justInTime"))
        #expect(comparisons == (scenario.hasPrefix("initial") ? 0 : 1))
        #expect(checks == (scenario.hasPrefix("initial") || scenario == "comparison" ? 1 : 2))
        #expect(MotionComparison.deadline == nil)
        let reused = refusal.request(text, typed: true, draft: UUID(), authorityCurrent: { true }, compare: { _ in true })
        #expect(!reused)
    }
}

extension MotionAXReaderTests {
    @Test(arguments: ["clear", "absent", "rootMenu", "windowMenu", "focusMenu", "sheet", "dialog", "modal",
                      "menuError", "sheetsError", "malformedSheets", "focusError", "modalError", "late"])
    func attachedLayers(_ scenario: String) throws {
        let root = AXUIElementCreateApplication(.max)
        let window = AXUIElementCreateApplication(.max - 1)
        let target = AXUIElementCreateApplication(.max - 2)
        let focus = AXUIElementCreateApplication(.max - 3)
        let ancestor = AXUIElementCreateApplication(.max - 4)
        let layer = AXUIElementCreateApplication(.max - 5)
        let reference = try #require(MotionReference(.init(element: AnyHashable(target), role: "AXCanvas",
            frame: .zero, parents: [AnyHashable(window)])))
        var time = ContinuousClock.now
        let end = time + .milliseconds(700)
        var changed = false
        let reader = MotionAXReader(budget: .init(deadline: end), now: { time }, configure: { _, _ in true }) { node, key in
            #expect(time < end)
            if key == kAXFocusedWindowAttribute { return (.success, window) }
            if key == kAXFocusedUIElementAttribute { return (.success, focus) }
            if key == kAXParentAttribute {
                if node == focus { return (.success, ancestor) }
                if node == ancestor { return (.success, window) }
            }
            if key == kAXRoleAttribute {
                if changed && node == ancestor {
                    if scenario == "dialog" { return (.success, "AXDialog" as CFString) }
                    if scenario == "focusError" { return (.cannotComplete, nil) }
                }
                return (.success, (node == window ? "AXWindow" : "AXGroup") as CFString)
            }
            if changed && key == kAXModalAttribute && node == ancestor {
                if scenario == "modal" { return (.success, kCFBooleanTrue) }
                if scenario == "modalError" { return (.cannotComplete, nil) }
            }
            if changed && key == "AXShownMenuUIElement" {
                if scenario == "menuError" && node == root { return (.cannotComplete, nil) }
                if (scenario == "rootMenu" && node == root) || (scenario == "windowMenu" && node == window) ||
                    (scenario == "focusMenu" && node == ancestor) { return (.success, layer) }
            }
            if key == "AXSheets" && node == window && scenario != "absent" {
                if changed {
                    if scenario == "late" { time = end }
                    if scenario == "sheetsError" { return (.cannotComplete, nil) }
                    if scenario == "malformedSheets" { return (.success, "unknown" as CFString) }
                    if scenario == "sheet" { return (.success, [layer] as CFArray) }
                }
                return (.success, [] as CFArray)
            }
            return (.attributeUnsupported, nil)
        }
        @MainActor func sameWindow() -> Bool {
            guard reader.element(root, kAXFocusedWindowAttribute) == window,
                  reader.focusedArea(root, window: window) == nil else { return false }
            return reader.clearAttachments(root: root, window: window)
        }
        try #require(sameWindow())
        let matched = reference.matches(window: window, limit: 2, current: { reader.available },
            readRole: { $0 == target ? "AXCanvas" : "AXWindow" }, parent: { _ in window },
            children: { node, _ in (node == window ? [target] : [], .complete) })
        try #require(matched)
        changed = true
        #expect(sameWindow() == ["clear", "absent"].contains(scenario))
    }
}

extension MotionAXReaderTests {
    @Test(arguments: ["AXToolbar", "AXTable", "AXOutline", "AXUnknown", "AXCustomContainer", "AXStaticText"],
          ["noValue", "unsupported", "zero"])
    func missingChildCount(_ role: String, _ scenario: String) throws {
        let window = AXUIElementCreateApplication(.max)
        let button = AXUIElementCreateApplication(.max - 1)
        let sibling = AXUIElementCreateApplication(.max - 2)
        let reference = try #require(MotionReference(.init(element: AnyHashable(button), role: "AXButton",
            frame: .zero, parents: [AnyHashable(window)])))
        let reader = MotionAXReader(budget: .init(deadline: .now + .milliseconds(700)), configure: { _, _ in true }) {
            _, key in key == kAXRoleAttribute ? (.success, role as CFString) : (.attributeUnsupported, nil)
        }
        let matched = reference.matches(window: window, limit: 4, current: { reader.available },
            readRole: { $0 == button ? "AXButton" : $0 == window ? "AXWindow" : role },
            parent: { _ in window }, children: { node, limit in
                if node == window { return ([button, sibling], .complete) }
                if node == button { return ([], .complete) }
                return reader.children(node, limit, count: { _, count in
                    count = 0
                    switch scenario {
                    case "zero": return .success
                    case "unsupported": return .attributeUnsupported
                    default: return .noValue
                    }
                }, copy: { _, _, _ in Issue.record("Unexpected child copy"); return .cannotComplete })
            })
        #expect(matched == (scenario == "zero" || role == "AXStaticText"))
    }
}

extension MotionAXReaderTests {
    @Test(arguments: ["native", "web", "absent", "otherWindow", "nestedWindow", "missingParent", "unsupportedParent",
                      "failedParent", "webOrphan", "cycle", "application"], [false, true])
    func focusedWindowAncestry(_ scenario: String, finalCheck: Bool) throws {
        let root = AXUIElementCreateApplication(.max)
        let window = AXUIElementCreateApplication(.max - 1)
        let other = AXUIElementCreateApplication(.max - 2)
        let focus = AXUIElementCreateApplication(.max - 3)
        let group = AXUIElementCreateApplication(.max - 4)
        var changed = !finalCheck
        var windowParentReads = 0
        var reads = 0
        let reader = MotionAXReader(budget: .init(deadline: .now + .milliseconds(700)), configure: { _, _ in true }) {
            node, key in
            reads += 1
            if key == kAXFocusedWindowAttribute { return (.success, window) }
            if key == kAXFocusedUIElementAttribute {
                return changed && scenario == "absent" ? (.noValue, nil) : (.success, focus)
            }
            if key == kAXRoleAttribute {
                if node == window || node == other { return (.success, "AXWindow" as CFString) }
                if node == root { return (.success, "AXApplication" as CFString) }
                if node == group && ["web", "webOrphan"].contains(scenario) { return (.success, "AXWebArea" as CFString) }
                return (.success, "AXGroup" as CFString)
            }
            if key == kAXParentAttribute {
                if node == window || node == other { windowParentReads += 1 }
                if node == focus { return (.success, group) }
                if node == other && scenario == "nestedWindow" { return (.success, window) }
                if node == group {
                    if changed {
                        switch scenario {
                        case "otherWindow", "nestedWindow": return (.success, other)
                        case "missingParent", "webOrphan": return (.noValue, nil)
                        case "unsupportedParent": return (.attributeUnsupported, nil)
                        case "failedParent": return (.cannotComplete, nil)
                        case "cycle": return (.success, focus)
                        case "application": return (.success, root)
                        default: break
                        }
                    }
                    return (.success, window)
                }
            }
            return (.attributeUnsupported, nil)
        }
        @MainActor func sameWindow() -> Bool {
            guard reader.element(root, kAXFocusedWindowAttribute) == window else { return false }
            let area = reader.focusedArea(root, window: window)
            let expected = ["web", "webOrphan"].contains(scenario) ? group : nil
            return area == expected && reader.tabsMatch([:]) && reader.clearAttachments(root: root, window: window)
        }
        if finalCheck {
            try #require(sameWindow())
            changed = true
        }
        let valid = ["native", "web", "absent"].contains(scenario)
        #expect(sameWindow() == valid)
        #expect(windowParentReads == 0)
        if !valid {
            let stopped = reads
            #expect(!reader.available)
            #expect(!sameWindow())
            #expect(reads == stopped)
        }
    }
}
