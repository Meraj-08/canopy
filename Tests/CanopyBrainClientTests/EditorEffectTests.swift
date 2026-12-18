import ApplicationServices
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
