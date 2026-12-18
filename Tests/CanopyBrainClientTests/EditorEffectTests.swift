import ApplicationServices
import CryptoKit
import Foundation
import Testing
@testable import CanopyBrainClient

struct EditorEffectTests {
    @Test func exactLocalState() {
        let text = "👩🏽‍💻e\u{301}"
        let all = NSRange(location: 0, length: text.utf16.count)
        let proof = EditorEffect(text, selection: all)
        #expect(proof.matches(text, selection: all))
        #expect(!proof.matches(text, selection: nil))
        #expect(!proof.matches(text, selection: NSRange(location: 1, length: 0)))
        #expect(!proof.matches("👩🏽‍💻é", selection: all))
        #expect(!EditorEffect("draft").matches("changed", selection: nil))
    }

    @Test func sameTextInDifferentDocumentIsInsufficient() {
        let proof = EditorEffect("same", document: "first")
        #expect(proof.matches("same", selection: nil, document: "first"))
        #expect(!proof.matches("same", selection: nil, document: "second"))
        #expect(!proof.matches("same", selection: nil))
    }

    @Test func unknownDocumentIsNotAnUnsavedDocument() {
        #expect(EditorTarget.document(status: .noValue, path: nil) == "")
        #expect(EditorTarget.document(status: .success, path: "") == "")
        #expect(EditorTarget.document(status: .success, path: "file:///a") == "file:///a")
        #expect(EditorTarget.document(status: .success, path: nil) == nil)
        let unsaved = EditorEffect("draft", document: "")
        #expect(unsaved.matches("draft", selection: nil, document: EditorTarget.document(status: .noValue, path: nil)))
        for status: AXError in [.cannotComplete, .attributeUnsupported, .invalidUIElement, .failure] {
            let unknown = EditorTarget.document(status: status, path: nil)
            #expect(unknown == nil)
            #expect(!unsaved.matches("draft", selection: nil, document: unknown))
            #expect(EditorTarget.document(status: status, path: "") == nil)
        }
    }

    @Test func searchUniquenessMustSurviveBothSnapshots() {
        let first = AXElementSnapshot(ref: 1, role: "AXTextField", label: "Search", frame: [])
        let other = AXElementSnapshot(ref: 2, role: "AXComboBox", label: "SEARCH Box ", frame: [])
        #expect(EditorTarget.uniqueSearch(ref: 1, elements: [first], complete: true))
        #expect(!EditorTarget.uniqueSearch(ref: 1, elements: [first], complete: false))
        #expect(!EditorTarget.uniqueSearch(ref: 1, elements: [other], complete: true))
        #expect(!EditorTarget.uniqueSearch(ref: 1, elements: [first, other], complete: true))
    }

    @Test func windowIdentityIsIndependentOfDocumentSupport() {
        for kind in ["move_window", "minimize", "maximize", "scoped_window", "scroll", "drag",
                     "ax_press", "select", "menu", "click"] {
            var reads = 0
            func unavailable() -> String? { reads += 1; return nil }
            let allowed = GoalTarget.acceptsWindow(kind: kind, sameProcess: true, sameWindow: true,
                                                   expected: nil, current: unavailable())
            #expect(allowed && reads == 0)
            #expect(!GoalTarget.acceptsWindow(kind: kind, sameProcess: false, sameWindow: true,
                                              expected: nil, current: nil))
            #expect(!GoalTarget.acceptsWindow(kind: kind, sameProcess: true, sameWindow: false,
                                              expected: nil, current: nil))
        }
        let digest = SHA256.hash(data: Data("A".utf8))
        for kind in ["editor", "type", "press", "ax_set", "focus", "new_document"] {
            #expect(GoalTarget.acceptsWindow(kind: kind, sameProcess: true, sameWindow: true,
                                            expected: digest, current: "A"))
            for document: String? in [nil, "", "B"] {
                #expect(!GoalTarget.acceptsWindow(kind: kind, sameProcess: true, sameWindow: true,
                                                  expected: digest, current: document))
            }
        }
    }

    @Test func failedMetadataCannotHideASecondSearchField() {
        for failure: AXError in [.cannotComplete, .failure, .invalidUIElement, .attributeUnsupported, .success] {
            for failedIndex in 0...1 {
                var scan = SearchScan()
                for index in 0...1 {
                    _ = scan.labelPart(status: index == failedIndex ? failure : .noValue, value: nil)
                }
                #expect(!scan.finished(visited: 2, queued: 2, elapsed: 0.1))
            }
        }
    }

    @Test func searchScanMustFinishWithinBudget() {
        var scan = SearchScan()
        #expect(scan.labelPart(status: .noValue, value: nil) == "")
        #expect(scan.labelPart(status: .success, value: "Search") == "Search")
        #expect(scan.finished(visited: 2, queued: 2, elapsed: 0.1))
        #expect(!scan.finished(visited: 2, queued: 2, elapsed: 0.45))
        #expect(!scan.finished(visited: 2, queued: 2, elapsed: 0.7))
        #expect(!scan.finished(visited: 1, queued: 2, elapsed: 0.1))
        scan.complete = false
        #expect(!scan.finished(visited: 160, queued: 160, elapsed: 0.1))
    }

    @Test func incompleteScanCannotProveSearchAtEitherLeaseCheck() {
        let target = AXElementSnapshot(ref: 7, role: "AXTextField", label: "Search", frame: [])
        for failedStage in 0...1 {
            for stage in 0...1 {
                var scan = SearchScan()
                let title = scan.labelPart(status: .success, value: "Search field")
                _ = scan.labelPart(status: stage == failedStage ? .cannotComplete : .noValue, value: nil)
                #expect(title == "Search field")
                let complete = scan.finished(visited: 3, queued: 3, elapsed: 0.1)
                let accepted = EditorTarget.uniqueSearch(ref: 7, elements: [target], complete: complete)
                #expect(accepted == (stage != failedStage))
            }
        }
    }

    @Test func changedSelectionOrFieldCannotRebindOnRefresh() {
        var target = ImplicitEditor<Int>()
        let initial = NSRange(location: 1, length: 2)
        let changed = NSRange(location: 2, length: 2)
        target.bind(1, selection: initial)
        #expect(target.matches(1, selection: initial))
        #expect(!target.matches(1, selection: changed))
        #expect(!target.matches(1, selection: nil))
        target.observe(1, selection: changed)
        target.observe(1, selection: initial)
        #expect(!target.matches(1, selection: initial))
        target.bind(1, selection: initial)
        target.observe(2, selection: initial)
        target.observe(1, selection: initial)
        #expect(!target.matches(1, selection: initial))
        target.bind(2, selection: changed)
        #expect(target.matches(2, selection: changed))
    }

    @Test func signedIntentRestrictsWrite() {
        let replace = EditorEffect.operation(length: 4, selection: NSRange(location: 0, length: 4))
        let append = EditorEffect.operation(length: 4, selection: NSRange(location: 4, length: 0))
        #expect(EditorEffect.allows("replace_selection", operation: replace))
        #expect(!EditorEffect.allows("append", operation: replace))
        #expect(!EditorEffect.allows("insert", operation: replace))
        #expect(EditorEffect.allows("append", operation: append))
        #expect(!EditorEffect.allows("replace_selection", operation: append))
        #expect(!EditorEffect.allows("unknown", operation: append))
    }

    @Test func wireContainsOpaqueTokenOnly() {
        var result = DesktopResult.success("Matched")
        result.editors = ["editor.app": "opaque"]
        #expect(result.wire(id: "a")["editors"] as? [String: String] == result.editors)
        #expect(DesktopResult.failure("failed").wire(id: "a")["editors"] == nil)
    }
}
