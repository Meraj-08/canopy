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

    @Test func shortcutObservationExposesOnlyKnownPresentationValues() throws {
        typealias State = AXPresentationControls.State
        func wire(_ role: String, _ label: String, _ state: State, secure: Bool = false) throws -> AXElementSnapshot {
            let control = AXElementSnapshot(ref: 7, role: role, label: label, frame: [0,0,28,20], secure: secure)
            let data = try JSONEncoder().encode(state.shortcutObservation(control))
            return try JSONDecoder().decode(AXElementSnapshot.self, from: data)
        }
        #expect(try wire("AXPopUpButton", "Zoom", .choice("100%")).value == "100%")
        #expect(try wire("AXTab", "General", .section(.tab, false)).value == "false")
        let radioTab = try wire("AXRadioButton", "Appearance", .section(.tab, true))
        #expect(radioTab.role == "AXTab" && radioTab.value == "true" && radioTab.ref == 7)
        #expect(try wire("AXRadioButton", "Appearance", .choice("true")).value == nil)
        #expect(try wire("AXTab", "Inbox", .section(.tab, true)).value == nil)
        #expect(try wire("AXTab", "General", .section(.tab, true), secure: true).value == nil)
        #expect(try wire("AXTextField", "Zoom", .choice("100%")).value == nil)
        #expect(try wire("AXPopUpButton", "Zoom", .choice("private")).value == nil)
        #expect(try wire("AXPopUpButton", "Appearance", .choice("Dark")).value == nil)
        #expect(try wire("AXPopUpButton", "Zoom", .choice("Fit")).value == nil)
    }

    @Test func unsupportedRadioTabStaysInWireOrderWithoutItsValue() {
        let tab = AXElementSnapshot(ref: 8, role: "AXRadioButton", label: "Privacy", frame: [80,0,60,20])
        let wire = AXPresentationControls.State.section(.tab, false).shortcutObservation(tab.asTab)
        #expect(wire.role == "AXTab" && wire.value == nil)
        #expect(wire.frame == tab.frame && wire.ref == tab.ref)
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

    @Test func pressSelectionContract() throws {
        struct Cases: Decodable {
            let accepted, rejected: [String]
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: "protocol/press-selection.json"))
        let cases = try JSONDecoder().decode(Cases.self, from: data)
        try #require(!cases.accepted.isEmpty && !cases.rejected.isEmpty)

        // Keep 20+ words and lines on each side so a text boundary cannot mask a bad chord.
        let side = String(repeating: "word\n", count: 21)
        let value = side + "one two" + side
        let caret = NSRange(location: side.utf16.count + 4, length: 0)
        for keys in cases.accepted {
            #expect(Policy.selection(keys: keys, value: value, current: caret) != nil, "Rejected \(keys)")
        }
        for keys in cases.rejected {
            #expect(Policy.selection(keys: keys, value: value, current: caret) == nil, "Accepted \(keys)")
        }
    }

    @Test func selectionAtTextBoundaries() {
        let value = String(repeating: "a", count: 20)
        let start = NSRange(location: 0, length: 0)
        #expect(Policy.selection(keys: "right x20", value: value, current: start) ==
                NSRange(location: 20, length: 0))
        #expect(Policy.selection(keys: "left", value: value, current: start) == nil)
    }

    @Test func rejectInvalidEditorRanges() {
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
