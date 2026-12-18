import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Native presentation controls")
struct AXPresentationPolicyTests {
    typealias Policy = AXPresentationPolicy

    private func sectionTarget(_ label: String, role: String = "AXDisclosureTriangle", subrole: String = "",
                               observed: Bool = false, current: Bool = false, secure: Bool = false,
                               enabled: Bool = true, duplicate: Bool = false, args: String = "{}",
                               kind: String = "ax_press") throws -> Bool? {
        let wire = #"{"kind":"\#(kind)","cmd_id":"test","element":7,"args":\#(args)}"#
        let action = try JSONDecoder().decode(DesktopAction.self, from: Data(wire.utf8))
        let control = AXElementSnapshot(ref: 7, role: role, label: label, frame: [0,0,28,20],
                                        enabled: enabled, secure: secure)
        return Policy.Section(role: role, subrole: subrole)?.target(
            for: action, snapshot: control, elements: duplicate ? [control, control] : [control],
            observed: observed, current: current
        )
    }

    @Test func disclosureReadsBothDirections() throws {
        #expect(try sectionTarget("Details") == true)
        #expect(try sectionTarget("Options", observed: true, current: true, kind: "click") == false)
        #expect(try sectionTarget("Details", current: true) == nil)
        #expect(try sectionTarget("Details", observed: true) == nil)
    }

    @Test func tabSelectionRequiresAChangeAndExactRole() throws {
        #expect(try sectionTarget("Editor", role: "AXTab", kind: "click") == true)
        #expect(try sectionTarget("General", role: "AXRadioButton", subrole: "AXTabButton") == true)
        #expect(try sectionTarget("Editor", role: "AXTab", observed: true, current: true) == nil)
        #expect(try sectionTarget("Editor", role: "AXRadioButton") == nil)
        #expect(try sectionTarget("Editor", role: "AXButton") == nil)
    }

    @Test func sectionsRejectSensitiveAmbiguousAndNonsemanticTargets() throws {
        for role in ["AXDisclosureTriangle", "AXTab"] {
            #expect(try sectionTarget("General", role: role, secure: true) == nil)
            #expect(try sectionTarget("General", role: role, enabled: false) == nil)
            #expect(try sectionTarget("General", role: role, duplicate: true) == nil)
            #expect(try sectionTarget("General", role: role, args: #"{"x": 1, "y": 2}"#) == nil)
            #expect(try sectionTarget("General", role: role, args: #"{"count": 2}"#) == nil)
            for label in ["Reveal Password", "Delete", "Billing", "General\nSend", ""] {
                #expect(try sectionTarget(label, role: role) == nil)
            }
        }
    }

    @Test func reversibleMenuPathsOnly() {
        for name in ["Sidebar", "Line Numbers", "Ruler", "Toolbar", "Grid", "Status Bar"] {
            #expect(Policy.inverseMenu(section: "View", item: "Show " + name) == "Hide " + name)
            #expect(Policy.inverseMenu(section: "View", item: "Hide " + name) == "Show " + name)
        }
        for denied in ["Delete", "Send", "Hide Password", "Show Password", "Allow", "Show Toolbar…", "Show Sidebar\n"] {
            #expect(Policy.inverseTitle(denied) == nil)
        }
        #expect(Policy.inverseMenu(section: "File", item: "Hide Toolbar") == nil)
    }

    @Test func pressRequiresExactSafeTargetAndSingleClick() throws {
        func press(_ args: String, label: String = "Show Grid", duplicate: Bool = false,
                   enabled: Bool = true, secure: Bool = false) throws -> Bool {
            let data = #"{"kind":"click","cmd_id":"1","args":\#(args),"element":17}"#
            let action = try JSONDecoder().decode(DesktopAction.self, from: Data(data.utf8))
            let control = AXElementSnapshot(ref: 17, role: "AXButton", label: label,
                                            frame: [0,0,50,20], enabled: enabled, secure: secure)
            return Policy.acceptsPress(action, snapshot: control, elements: duplicate ? [control, control] : [control])
        }
        #expect(try press(#"{"button":"left","count":1}"#))
        #expect(try !press("{}", label: "Send"))
        #expect(try !press("{}", duplicate: true))
        #expect(try !press("{}", enabled: false))
        #expect(try !press("{}", secure: true))
        #expect(try !press(#"{"button":"right"}"#))
        #expect(try !press(#"{"count":2}"#))
        #expect(try !press(#"{"x":20,"y":50}"#))
    }

    @Test func selectionsRequireKnownCurrentAndRequestedValues() {
        #expect(Policy.acceptsSelection(label: "Zoom", current: "100%", requested: "125%"))
        #expect(Policy.acceptsSelection(label: "Appearance", current: "Dark", requested: "Light"))
        #expect(!Policy.acceptsSelection(label: "Zoom", current: "100%", requested: "100%"))
        #expect(!Policy.acceptsSelection(label: "Zoom", current: "100%", requested: "Erase"))
        #expect(!Policy.acceptsSelection(label: "Zoom", current: "Unknown", requested: "100%"))
        #expect(!Policy.acceptsSelection(label: "Billing", current: "Small", requested: "Large"))
        #expect(!Policy.acceptsSelection(label: "Icon Size", current: "Small", requested: "Light"))
    }

    @Test func boundSliderUsesNativeRange() {
        let slider = Policy.Slider(minimum: 20, maximum: 220, value: 80)
        #expect(slider.destination(label: "Zoom", percent: "75") == 170)
        #expect(slider.destination(label: "Icon Size", percent: "0") == 20)
        #expect(slider.destination(label: "Font Size", percent: "100") == 220)
        #expect(slider.destination(label: "Volume", percent: "100") == nil)
        for invalid in ["-1", "101", "30", "NaN", "+15", "01", "50%", "2e1", "75\n"] {
            #expect(slider.destination(label: "Zoom", percent: invalid) == nil)
        }
    }

    @Test func malformedOrImpossibleSlidersNeverProduceInput() {
        let invalid: [Policy.Slider] = [
            .init(minimum: 0, maximum: 0, value: 0), .init(minimum: 1, maximum: 0, value: 0),
            .init(minimum: 1, maximum: 2, value: 3), .init(minimum: 0, maximum: .infinity, value: 0),
            .init(minimum: 0, maximum: 1, value: .nan),
            .init(minimum: -.greatestFiniteMagnitude, maximum: .greatestFiniteMagnitude, value: 0)
        ]
        for slider in invalid {
            #expect(slider.destination(label: "Zoom", percent: "50") == nil)
        }
    }

    @Test func selectAllAndCollapseWithoutKeystrokes() {
        let value = "Canopyनमस्ते"
        let end = NSRange(location: value.utf16.count, length: 0)
        let all = NSRange(location: 0, length: value.utf16.count)
        #expect(Policy.selection(keys: "cmd+a", value: value, current: end) == all)
        #expect(Policy.selection(keys: "cmd+a", value: value, current: all) == nil)
        #expect(Policy.selection(keys: "left", value: value, current: all) == NSRange(location: 0, length: 0))
        #expect(Policy.selection(keys: "right", value: value, current: all) == end)
    }

    @Test func selectionExtendsByGrapheme() throws {
        for suffix in ["🇮🇳", "👩🏽‍💻", "🖼️", "स्ते", "e\u{301}"] {
            let value = "A" + suffix
            let end = NSRange(location: value.utf16.count, length: 0)
            let last = NSRange(value.index(before: value.endIndex)..<value.endIndex, in: value)
            let selected = try #require(Policy.selection(keys: "shift+left", value: value, current: end))
            #expect(selected == last)
            #expect(Policy.selection(keys: "shift+right", value: value,
                                     current: NSRange(location: last.location, length: 0)) == last)
        }
    }

    @Test func lineAndDocumentMovement() {
        let value = "a\r\nbcd\ne"
        let caret = NSRange(location: 4, length: 0)
        let expected = ["cmd+left": 3, "cmd+right": 6, "cmd+up": 0, "cmd+down": 8]
        for (keys, index) in expected {
            #expect(Policy.selection(keys: keys, value: value, current: caret) == NSRange(location: index, length: 0))
        }
        #expect(Policy.selection(keys: "cmd+shift+right", value: value, current: caret) == NSRange(location: 4, length: 2))
        #expect(Policy.selection(keys: "cmd+shift+up", value: value, current: caret) == NSRange(location: 0, length: 4))
    }

    @Test func wordsAcrossPunctuationAndScripts() {
        let value = "नमस्ते,  duniya! Café"
        let start = NSRange(location: 0, length: 0)
        let end = NSRange(location: value.utf16.count, length: 0)
        let first = ("नमस्ते" as NSString).length
        #expect(Policy.selection(keys: "option+right", value: value, current: start) ==
                NSRange(location: first, length: 0))
        #expect(Policy.selection(keys: "shift+opt+right x2", value: value, current: start) ==
                NSRange(location: 0, length: "नमस्ते,  duniya".utf16.count))
        #expect(Policy.selection(keys: "alt+shift+left x2", value: value, current: end) ==
                (value as NSString).range(of: "duniya! Café"))
        #expect(Policy.selection(keys: "option+left x4", value: value, current: end) == nil)
    }

    @Test func repeatedArrowsPreserveGraphemesAndCollapseOnce() {
        let value = "A👩🏽‍💻स्तेB"
        let caret = NSRange(location: 0, length: 0)
        let prefix = NSRange(location: 0, length: value.prefix(3).utf16.count)
        #expect(Policy.selection(keys: "shift+right x3", value: value, current: caret) == prefix)
        #expect(Policy.selection(keys: "right x2", value: value, current: prefix) ==
                NSRange(location: value.utf16.count, length: 0))
        #expect(Policy.selection(keys: "shift+left x2", value: value, current: caret) == nil)
    }

    @Test func repeatedVerticalMovementPreservesPreferredColumnThroughShortRows() {
        let value = "ab👩🏽‍💻cd\r\nx\n12345"
        let first = NSRange(location: "ab👩🏽‍💻".utf16.count, length: 0)
        let last = NSRange(location: value.utf16.count - 2, length: 0)
        #expect(Policy.selection(keys: "down x2", value: value, current: first) == last)
        #expect(Policy.selection(keys: "up x2", value: value, current: last) == first)
        #expect(Policy.selection(keys: "shift+up x2", value: value, current: last) ==
                NSRange(location: first.location, length: last.location - first.location))
        #expect(Policy.selection(keys: "down x3", value: value, current: first) == nil)
    }

    @Test func paragraphAndLogicalLineBoundariesDiffer() {
        let value = "abc\u{2028}de\r\nfg\u{2029}hi"
        let first = NSRange(location: 1, length: 0)
        #expect(Policy.selection(keys: "command+right", value: value, current: first) ==
                NSRange(location: 3, length: 0))
        #expect(Policy.selection(keys: "option+down", value: value, current: first) ==
                NSRange(location: 6, length: 0))
        #expect(Policy.selection(keys: "option+shift+down x2", value: value, current: first) ==
                NSRange(location: 1, length: 9))
        #expect(Policy.selection(keys: "option+up x2", value: value,
                                 current: NSRange(location: 10, length: 0)) ==
                NSRange(location: 0, length: 0))
    }

    @Test func rejectMalformedOrOutOfBoundsRepeats() {
        let value = String(repeating: "a", count: 20)
        let start = NSRange(location: 0, length: 0)
        #expect(Policy.selection(keys: "right x20", value: value, current: start) ==
                NSRange(location: 20, length: 0))
        for keys in ["cmd+a x2", "right x0", "left x1", "right x01", "right x21", "right x+2",
                     "option+cmd+up", "shift+right x2 x3", "return x2", "shift+shift+up",
                     "down x2\ncmd+w", "shift+right  x2", "right x999999999999999999999"] {
            #expect(Policy.selection(keys: keys, value: value, current: start) == nil)
        }
    }

    @Test func noGlobalInputOrInvalidRanges() {
        let caret = NSRange(location: 0, length: 0)
        for keys in ["cmd+q", "cmd+v", "cmd+c", "cmd+w", "cmd+tab", "cmd+a+return", "cmd+z", "return", "left"] {
            #expect(Policy.selection(keys: keys, value: "Hello", current: caret) == nil)
        }
        for range in [NSRange(location: NSNotFound, length: 0), NSRange(location: 1, length: Int.max),
                      NSRange(location: 1, length: 0), NSRange(location: 3, length: 0)] {
            #expect(Policy.selection(keys: "cmd+a", value: "👋", current: range) == nil)
        }
    }

    @Test @MainActor func noInsertionInsideGrapheme() {
        let range = NSRange(location: 1, length: 0)
        #expect(DesktopActionExecutor.inserting("test", into: "👋", selection: range) == nil)
        #expect(DesktopActionExecutor.inserting("test", into: "e\u{301}", selection: range) == nil)
    }
}

@Suite("Slider-only drag")
@MainActor
struct SliderDragTests {
    typealias Slider = AXPresentationPolicy.Slider
    let observed = Slider(minimum: 0, maximum: 100, value: 10)

    @Test func rejectsPointerAndDisplayArgumentsBeforeExecution() throws {
        func decode(_ args: String, element: String = "7") throws -> DesktopAction {
            let wire = #"{"kind":"drag","cmd_id":"test","element":\#(element),"args":\#(args)}"#
            return try JSONDecoder().decode(DesktopAction.self, from: Data(wire.utf8))
        }
        #expect(try decode(#"{"value":"50"}"#).element == 7)
        #expect(throws: DecodingError.self) { try decode(#"{"value":"50"}"#, element: "null") }
        for args in [#"{"x1":0,"y1":0,"x2":1,"y2":1}"#, #"{"value":"50","display":"2"}"#,
                     #"{"value":"50","x1":-10}"#, #"{"value":"50","button":"left"}"#] {
            #expect(throws: DecodingError.self) { try decode(args) }
        }
    }

    @Test func staleOrInterruptedSliderCannotVerify() async {
        for scenario in ["missing", "changed", "lostWindow", "interrupted", "success"] {
            var writes: [Double] = []
            let result = await AXPresentationControls.adjustSlider(
                observed, label: "Zoom", percent: "50",
                stillCurrent: { scenario != "lostWindow" && (scenario != "interrupted" || writes.isEmpty) },
                unique: { true }, read: {
                    if scenario == "missing" { return nil }
                    return Slider(minimum: 0, maximum: 100, value: writes.last ?? (scenario == "changed" ? 20 : 10))
                }, write: { writes.append($0); return true })
            #expect(result.verified == (scenario == "success"))
            #expect(writes == (["interrupted", "success"].contains(scenario) ? [50] : []))
        }
    }

    @Test func finalSliderReadbackMustStillMatch() async {
        for drift in ["control", "window", "value", "range"] {
            var scans = 0
            var writes = 0
            let result = await AXPresentationControls.adjustSlider(
                observed, label: "Zoom", percent: "50",
                stillCurrent: { drift != "window" || scans < 3 },
                unique: {
                    scans += 1
                    return drift != "control" || scans < 3
                }, read: {
                    if writes == 0 { return observed }
                    // The first poll succeeds. Only the final scan/readback changes.
                    return Slider(minimum: 0, maximum: scans == 3 && drift == "range" ? 200 : 100,
                                  value: scans == 3 && drift == "value" ? 49 : 50)
                }, write: { _ in writes += 1; return true })
            #expect(scans == 3 && writes == 1)
            #expect(!result.verified && !result.retryable && !result.partialChange)
            #expect(result.message.contains("may have changed"))
        }
    }

    @Test func cancellationBeforeAndAfterWrite() async {
        for before in [true, false] {
            let task = Task { @MainActor in
                var writes = 0
                if before { withUnsafeCurrentTask { $0?.cancel() } }
                let result = await AXPresentationControls.adjustSlider(
                    observed, label: "Zoom", percent: "50", stillCurrent: { true },
                    unique: { true }, read: { observed }, write: { _ in
                        writes += 1
                        withUnsafeCurrentTask { $0?.cancel() }
                        return true
                    })
                #expect(!result.verified)
                #expect(writes == (before ? 0 : 1))
                #expect(!result.retryable && !result.partialChange)
                #expect(result.message.contains("may have changed") == !before)
            }
            await task.value
        }
    }
}

extension SliderDragTests {
    @Test func freshTraversalRequiresOneReachableTargetAndCompleteTree() {
        func unique(_ children: [Int], broken: Bool = false) -> Bool {
            AXPresentationControls.uniqueTarget(1, in: 0, label: "Zoom") { node in
                if node == 3 && broken { return nil }
                return (node == 1 || node == 2 ? "Zoom" : nil, node == 0 ? children : [])
            }
        }
        #expect(unique([1, 3]))
        #expect(!unique([1, 2]))
        #expect(!unique([2]))
        #expect(!unique([3]))
        #expect(!unique([1, 3], broken: true))
        #expect(!unique([1] + Array(repeating: 3, count: 159)))
    }

    @Test func lateCaseVariantRejectsWriteOrVerification() async {
        for lateScan in [2, 3] {
            var scans = 0
            var writes: [Double] = []
            let result = await AXPresentationControls.adjustSlider(
                observed, label: "Zoom", percent: "50", stillCurrent: { true },
                unique: {
                    scans += 1
                    // Scan 2 runs after yielding, scan 3 after the value matches.
                    let children = scans >= lateScan ? [1, 2] : [1]
                    return AXPresentationControls.uniqueTarget(1, in: 0, label: "Zoom") { node in
                        if node == 0 { return (nil, children) }
                        return (node == 1 ? "Zoom" : "zoom", [])
                    }
                }, read: {
                    Slider(minimum: 0, maximum: 100, value: writes.last ?? observed.value)
                }, write: { writes.append($0); return true })
            #expect(writes == (lateScan == 2 ? [] : [50.0]))
            #expect(!result.verified && !result.retryable && !result.partialChange)
            #expect(result.message.contains("may have changed") == (lateScan == 3))
        }
    }

    @Test func selectedLabelMustRemainExact() {
        let renamed = AXPresentationControls.uniqueTarget(1, in: 0, label: "Zoom") { node in
            node == 0 ? (nil, [1]) : ("zoom", [])
        }
        #expect(!renamed)
    }

    @Test func duplicateAppearingAtResumePreventsSliderWrite() async {
        var scans = 0
        var duplicate = false
        var writes: [Double] = []
        let result = await AXPresentationControls.adjustSlider(
            observed, label: "Zoom", percent: "50",
            stillCurrent: {
                // The first currentness check on resumption sees a new sibling.
                // The original handle, window and slider state remain valid.
                if scans > 0 { duplicate = true }
                return true
            }, unique: {
                scans += 1
                return !duplicate
            }, read: {
                Slider(minimum: 0, maximum: 100, value: writes.last ?? observed.value)
            }, write: { writes.append($0); return true })
        #expect(scans == 2)
        #expect(writes.isEmpty)
        #expect(!result.verified && !result.retryable && !result.partialChange)
        #expect(!result.message.contains("may have changed"))
    }

    @Test func sliderWriteBoundaries() async {
        for scenario in ["duplicate", "refresh", "writeFailure", "lostTarget", "range", "timeout", "delayed"] {
            var writes = 0
            var polls = 0
            var current = true
            let result = await AXPresentationControls.adjustSlider(
                observed, label: "Zoom", percent: "50", stillCurrent: { current },
                unique: {
                    if scenario == "refresh" { current = false }
                    return scenario != "duplicate" && (scenario != "lostTarget" || writes == 0)
                }, read: {
                    guard writes > 0 else { return observed }
                    polls += 1
                    if scenario == "timeout" || (scenario == "delayed" && polls == 1) { return observed }
                    return Slider(minimum: 0, maximum: scenario == "range" ? 110 : 100, value: 50)
                }, write: { _ in
                    writes += 1
                    return scenario != "writeFailure"
                })
            #expect(writes == (["duplicate", "refresh"].contains(scenario) ? 0 : 1))
            #expect(result.verified == (scenario == "delayed"))
            #expect(result.message.contains("may have changed") == (writes == 1 && !result.verified))
            #expect(!result.retryable && !result.partialChange)
            if result.verified { #expect(result.evidence == "AX slider Zoom at 50% of range") }
        }
    }
}
