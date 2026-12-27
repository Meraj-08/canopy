import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct ParagraphExecutorTests {
    private final class Editor {
        var text = "First\nHeading\nBody"
        var selection = NSRange(location: 14, length: 0)
        var focused = 1
        var reviews = 0
        var writes = 0
    }

    private func select(_ change: String) async throws -> DesktopResult {
        let editor = Editor()
        let step = try #require(ReviewedParagraphSelection(text: editor.text, caret: editor.selection))
        let authority = LiveExecutionAuthority(mode: .drive)
        let admitted = authority.admit(startMonitor: { { true } })
        try #require(admitted)
        let now = Date().timeIntervalSince1970
        let revision = try #require(authority.activeRevision)
        try #require(authority.beginCommand(revision: revision, expiresAt: now + 60))
        let wire: [String: Any] = ["cmd_id": "c", "kind": "press",
            "args": ["keys": "option+shift+up", "review": "required"],
            "permit": ["permit_id": "p", "session_id": "s", "cmd_id": "c", "target_app": "com.apple.TextEdit",
                       "issued_at": now, "expires_at": now + 60, "frame_seq": 0, "signature": String(repeating: "0", count: 64)]]
        let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
        let result = await GeneralAction.perform(action, authority: authority, risk: .run,
            confirm: { _ in editor.reviews += 1; return change != "cancel" },
            current: { step.current == editor.selection && step.matches(editor.text) }, recheck: { .run },
            requireVerification: true,
            precommit: { change == "covered" ? .refused("Covered") : nil },
            write: {
                step.write { range in
                    editor.writes += 1
                    if change != "unchanged" { editor.selection = range }
                    if change == "range" { editor.selection = NSRange(location: 7, length: 7) }
                    if change == "text" { editor.text = "First\nChanged\nBody" }
                    if change == "editor" { editor.focused = 2 }
                    return true
                }
            }, effect: {
                step.readback(editor: 1, focused: editor.focused, range: editor.selection, text: editor.text)
            }, evidence: "Selection", timing: .init(settle: .milliseconds(10), interval: .milliseconds(2)))
        #expect(editor.reviews == 1)
        #expect(editor.writes == (["cancel", "covered"].contains(change) ? 0 : 1))
        return authority.endCommand(result)
    }

    @Test func reviewedSelectionAndPanelObservations() async throws {
        let result = try await select("exact")
        try #require(result.ok && result.verified && result.dispatchCertainty == .observedEffect)
        var receipt = result.wire(id: "c")
        receipt.removeValue(forKey: "cmd_id")
        receipt.removeValue(forKey: "app_response_ms")
        var fixtures: [String: Any] = ["press": receipt]
        for (name, roles) in [("panel", ["AXWindow"]), ("sheet", ["AXWindow", "AXSheet"]),
                              ("nested", ["AXWindow", "AXWindow"]), ("menu", ["AXWindow", "AXMenu"])] {
            func transient(_ node: Int) -> Bool {
                DesktopActionExecutor.transientRole { key in
                    if key == "AXRole" { return roles[node] as NSString }
                    if key == "AXSubrole" && roles[node] == "AXWindow" { return "AXDialog" as NSString }
                    return nil
                } == true
            }
            let children = Array(roles.indices.dropFirst())
            let (layer, status) = AXActiveLayer.recheck(0, focusPath: Array(roles.indices), attached: [],
                children: { node, _ in (node == 0 ? children : [], .complete) },
                isTransient: transient, visible: { _ in true }, contains: { $0 < $1 })
            try #require(status == .complete)
            let index = try #require(layer)
            #expect(AXActiveLayer.permitsCreation(layer: index, window: 0) == (name == "panel"))
            fixtures[name] = roles[index]
        }
        // Python consumes this wire fixture. Recompute every field from native
        // classification and readback so a stale receipt cannot keep tests green.
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("brain/tests/fixtures/paragraph-executor.json")
        let recorded = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? NSDictionary
        #expect(recorded == fixtures as NSDictionary)
    }

    @Test(arguments: ["unchanged", "range", "text", "editor", "cancel", "covered"])
    func noBoldAfterFailedSelection(_ change: String) async throws {
        let result = try await select(change)
        #expect(!result.ok && !result.verified && result.dispatchCertainty != .observedEffect)
    }
}

extension ParagraphExecutorTests {
    @Test func markedOrUnreadableBoldIsNeverToggled() {
        #expect(ParagraphBold.unmarked(status: .noValue, mark: nil))
        #expect(ParagraphBold.unmarked(status: .success, mark: ""))
        #expect(!ParagraphBold.unmarked(status: .success, mark: "✓"))
        #expect(!ParagraphBold.unmarked(status: .success, mark: "–"))
        #expect(!ParagraphBold.unmarked(status: .success, mark: nil))
        #expect(!ParagraphBold.unmarked(status: .cannotComplete, mark: nil))
    }

    @Test func completePrecedingParagraph() throws {
        for separator in ["\n", "\r\n", "\r", "\u{2028}", "\u{2029}"] {
            for heading in ["Heading", "शीर्षक"] {
                let prefix = "First" + separator + heading + separator
                for suffix in ["Body", ""] {
                    let text = prefix + suffix
                    for offset in Set([0, suffix.utf16.count / 2, suffix.utf16.count]) {
                        let caret = NSRange(location: prefix.utf16.count + offset, length: 0)
                        let step = try #require(ReviewedParagraphSelection(text: text, caret: caret))
                        #expect(step.preview == heading)
                        #expect((text as NSString).substring(with: step.expected) == heading)
                    }
                }
            }
        }
        for text in ["Body", "Heading\n\nBody", "Heading\n   \nBody"] {
            #expect(ReviewedParagraphSelection(text: text, caret: NSRange(location: text.utf16.count - 2, length: 0)) == nil)
        }
    }
}

extension ParagraphExecutorTests {
    @Test(arguments: ["same", "changed", "editor", "missing", "covered"])
    func finalBoldHold(_ change: String) async throws {
        let editor = Editor()
        let pinned = NSRange(location: 6, length: 7)
        editor.selection = pinned
        let authority = LiveExecutionAuthority(mode: .drive)
        let admitted = authority.admit(startMonitor: { { true } })
        try #require(admitted)
        let now = Date().timeIntervalSince1970
        let revision = try #require(authority.activeRevision)
        try #require(authority.beginCommand(revision: revision, expiresAt: now + 60))
        let wire: [String: Any] = ["cmd_id": "paragraph-c", "kind": "menu",
            "args": ["target": "Format", "value": "Font > Bold", "review": "required"],
            "permit": ["permit_id": "p", "session_id": "s", "cmd_id": "paragraph-c", "target_app": "com.apple.TextEdit",
                       "issued_at": now, "expires_at": now + 60, "frame_seq": 0, "signature": String(repeating: "0", count: 64)]]
        let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
        func hold() -> DesktopResult? {
            if change == "changed" { editor.selection = NSRange(location: 14, length: 4) }
            if change == "editor" { editor.focused = 2 }
            return change == "covered" ? .refused("Covered") : nil
        }
        let result = await GeneralAction.perform(action, authority: authority, risk: .run,
            confirm: { _ in editor.reviews += 1; return true },
            current: { editor.selection == pinned && editor.focused == 1 }, recheck: { .run },
            precommit: {
                ParagraphBold.afterHold(hold, editor: 1, range: pinned) {
                    (editor.focused, change == "missing" ? nil : editor.selection)
                }
            },
            write: { editor.writes += 1; return .delivered }, effect: { .changed },
            evidence: "Menu", timing: .init(settle: .milliseconds(5), interval: .milliseconds(1)))
        let receipt = authority.endCommand(result)
        #expect(editor.reviews == 1)
        #expect(editor.writes == (change == "same" ? 1 : 0))
        if change != "same" { #expect(receipt.dispatchCertainty == .notSent) }
    }
}
