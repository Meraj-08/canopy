import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("New untitled document policy")
struct NewDocumentActionTests {
    private typealias Baseline = NewDocumentBaseline<Int>

    @Test func noWindowsBeforeFirstDocument() throws {
        let empty = try #require(Baseline(windows: [], observed: nil, focused: nil))
        #expect(empty.unchanged([], focused: nil))
        #expect(empty.created(1, in: [1], replacingOpenPanel: false))
        #expect(!empty.created(1, in: [1], replacingOpenPanel: true))
        #expect(!empty.created(1, in: [], replacingOpenPanel: false))
        #expect(!empty.created(1, in: [1, 2], replacingOpenPanel: false))
    }

    @Test func rejectStaleOrAmbiguousBaseline() {
        #expect(Baseline(windows: [1], observed: 1, focused: nil) == nil)
        #expect(Baseline(windows: [1], observed: nil, focused: nil) == nil)
        #expect(Baseline(windows: [1], observed: 2, focused: 2) == nil)
        #expect(Baseline(windows: [1, 2], observed: 1, focused: 2) == nil)
        #expect(Baseline(windows: [1, 1], observed: 1, focused: 1) == nil)
        #expect(Baseline(windows: Array(0...64), observed: 1, focused: 1) == nil)
    }

    @Test func focusAndWindowsMustRemainStableUntilPress() throws {
        let prior = try #require(Baseline(windows: [1, 2], observed: 1, focused: 1))
        #expect(prior.unchanged([2, 1], focused: 1))
        #expect(!prior.unchanged([1, 2], focused: 2))
        #expect(!prior.unchanged([1], focused: 1))
        #expect(!prior.unchanged([1, 2, 3], focused: 1))
        #expect(!prior.unchanged([1, 3], focused: 1))
    }

    @Test func requireExactlyOneNewWindowAndPreserveExistingDocuments() throws {
        let prior = try #require(Baseline(windows: [1, 2], observed: 1, focused: 1))
        #expect(prior.created(3, in: [3, 1, 2], replacingOpenPanel: false))
        #expect(!prior.created(1, in: [1, 2], replacingOpenPanel: false))
        #expect(!prior.created(2, in: [1, 2, 3], replacingOpenPanel: false))
        #expect(!prior.created(3, in: [1, 3], replacingOpenPanel: false))
        #expect(!prior.created(3, in: [1, 2, 3, 4], replacingOpenPanel: false))
        #expect(!prior.created(3, in: [1, 2, 3, 3], replacingOpenPanel: false))
    }

    @Test func onlyTheObservedOpenPanelMayBeReplaced() throws {
        let prior = try #require(Baseline(windows: [1, 2], observed: 2, focused: 2))
        #expect(prior.created(3, in: [3, 1], replacingOpenPanel: true))
        #expect(!prior.created(3, in: [3, 2], replacingOpenPanel: true))
        #expect(!prior.created(3, in: [3, 1, 2], replacingOpenPanel: true))
        #expect(!prior.created(2, in: [2, 1], replacingOpenPanel: true))
    }

    @Test func menuItemMustMatchNewAndItsExactModifiers() {
        for key in ["N", "n"] {
            #expect(NewDocumentPolicy.newMenuItem(title: "New", key: key, modifiers: 0))
        }
        for title in ["New Window", "New…", "Open", "New\nSave", ""] {
            #expect(!NewDocumentPolicy.newMenuItem(title: title, key: "n", modifiers: 0))
        }
        for mods: Int? in [nil, 1, 2, 4, 8, -1] {
            #expect(!NewDocumentPolicy.newMenuItem(title: "New", key: "n", modifiers: mods))
        }
        #expect(!NewDocumentPolicy.newMenuItem(title: "New", key: "w", modifiers: 0))
    }

    @Test func unsavedMustBeProvenByReadback() {
        #expect(NewDocumentPolicy.unsaved(result: .noValue, path: nil))
        #expect(NewDocumentPolicy.unsaved(result: .success, path: ""))
        #expect(!NewDocumentPolicy.unsaved(result: .success, path: "file:///tmp/example.txt"))
        #expect(!NewDocumentPolicy.unsaved(result: .success, path: nil))
        for status: AXError in [.cannotComplete, .invalidUIElement, .attributeUnsupported, .failure] {
            #expect(!NewDocumentPolicy.unsaved(result: status, path: nil))
        }
    }

    @Test func requireEmptyWritableTextAreaAndCaretAtZero() {
        func accepts(_ text: String? = "", role: String = "AXTextArea", enabled: Bool? = true,
                     secure: Bool = false, writable: Bool = true,
                     range: NSRange? = NSRange(location: 0, length: 0)) -> Bool {
            NewDocumentPolicy.blankEditor(role: role, enabled: enabled, sensitive: secure,
                                          writable: writable, text: text, selection: range)
        }
        #expect(accepts())
        #expect(!accepts(nil))
        #expect(!accepts(" "))
        #expect(!accepts("नमस्ते"))
        #expect(!accepts(role: "AXTextField"))
        #expect(!accepts(enabled: nil))
        #expect(!accepts(enabled: false))
        #expect(!accepts(secure: true))
        #expect(!accepts(writable: false))
        #expect(!accepts(range: nil))
        #expect(!accepts(range: NSRange(location: 1, length: 0)))
        #expect(!accepts(range: NSRange(location: 0, length: 1)))
    }
}
