import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Scoped editor review")
struct EditReviewTests {
    private let bundle = "com.apple.TextEdit"
    private let wire = #"""
    {"type":"confirm.request","session":"s","data":{
      "review_id":"0123456789abcdef0123456789abcdef","task_id":"t",
      "mode":"drive","target_app":"com.apple.TextEdit",
      "editor_ref":1,"editor_role":"AXTextArea","editor_label":"Draft",
      "command":{"cmd_id":"review-0123456789abcdef0123456789abcdef",
                 "kind":"ax_set","element":1,"args":{"value":"नमस्ते"}}
    }}
    """#

    @Test func insertionRequiresOneUsableFocusedEditor() {
        func field(_ ref: Int, role: String = "AXTextArea", enabled: Bool = true,
                   focused: Bool = true, secure: Bool = false) -> AXElementSnapshot {
            .init(ref: ref, role: role, label: "", frame: [0, 0, 800, 500],
                  enabled: enabled, focused: focused, secure: secure)
        }
        let editor = field(1)
        let ready = DesktopObservation(bundleID: bundle, elements: [field(2, focused: false), editor])
        #expect(ready.focusedEditor == editor)
        for elements in [[], [editor, field(2)], [field(1, focused: false)], [field(1, enabled: false)],
                         [field(1, secure: true)], [field(1, role: "AXButton")]] {
            #expect(DesktopObservation(bundleID: bundle, elements: elements).focusedEditor == nil)
        }
    }

    @Test func onlyAnExactCommandMatches() {
        guard case .review(let request) = BrainServerEvent.parse(jsonString: wire) else {
            Issue.record("Review did not decode")
            return
        }
        #expect(request.command.permit == nil)
        #expect(request.text == "नमस्ते")
        #expect(request.matches(request.command, mode: .drive, bundle: bundle))
        #expect(!request.matches(request.command, mode: .background, bundle: bundle))
        #expect(!request.matches(request.command, mode: .drive, bundle: "com.apple.Safari"))
        for altered in [
            wire.replacingOccurrences(of: "नमस्ते", with: "अलग"),
            wire.replacingOccurrences(of: "0123456789abcdef", with: "fedcba9876543210")
        ] {
            guard case .review(let different) = BrainServerEvent.parse(jsonString: altered) else {
                Issue.record("Expected a well-formed different request")
                continue
            }
            #expect(!request.matches(different.command, mode: .drive, bundle: bundle))
        }
    }

    @Test func unsupportedEditsNeverReachThePanel() {
        for altered in [
            wire.replacingOccurrences(of: "AXTextArea", with: "AXButton"),
            wire.replacingOccurrences(of: "ax_set", with: "ax_press"),
            wire.replacingOccurrences(of: "review-", with: "unknown-"),
            wire.replacingOccurrences(of: #""element":1"#, with: #""element":2"#),
            wire.replacingOccurrences(of: "drive", with: "dry-run"),
            wire.replacingOccurrences(of: "नमस्ते", with: "private\u{202E}text")
        ] {
            #expect(BrainServerEvent.parse(jsonString: altered) == .error("Malformed review request"))
        }
    }

    @Test @MainActor func missingObservationCannotBeApproved() {
        guard case .review(let request) = BrainServerEvent.parse(jsonString: wire) else {
            Issue.record("Review did not decode")
            return
        }
        let executor = DesktopActionExecutor(ownerToken: "test")
        #expect(!executor.beginReview(request, mode: .drive))
        #expect(executor.approveReview(request, mode: .drive) == nil)
    }
}
