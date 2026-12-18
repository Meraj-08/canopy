import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct AXSelectionReversalTests {
    private final class Editor {
        var value = "abcd"
        var range = NSRange(location: 2, length: 0)
        var writes = 0
    }

    private let executor = DesktopActionExecutor(ownerToken: "offline")
    private let editor = Editor()

    private func press(_ keys: String) async -> DesktopResult {
        await executor.executeSelection(keys, read: { (editor.value, editor.range) }, write: { range in
            editor.writes += 1
            editor.range = range
            return true
        })
    }

    private func expectUnknown(_ keys: String) async {
        let before = editor.range
        let writes = editor.writes
        let result = await press(keys)
        #expect(!result.ok && !result.verified && !result.retryable)
        #expect(result.message.contains("direction is unknown"))
        #expect(editor.range == before)
        #expect(editor.writes == writes)
    }

    @Test func identicalExternalReversalAndRepeatedExtensions() async {
        for (first, reverse) in [("shift+left", "shift+right"), ("shift+right", "shift+left")] {
            editor.range = NSRange(location: 2, length: 0)
            #expect(await press(first).verified)
            // An external reversal gives AX the same ordered endpoints.
            await expectUnknown(reverse)
            await expectUnknown(first)
            await expectUnknown(reverse)
        }
        #expect(editor.writes == 2)
    }

    @Test func sameExecutorAcrossTasksAndRestoredText() async {
        let first = await Task { @MainActor in await press("shift+left") }.value
        #expect(first.verified)
        await Task { @MainActor in await expectUnknown("shift+right") }.value
        editor.range = NSRange(location: 2, length: 0)
        #expect(await press("shift+right").verified)
        editor.value = "abce"
        editor.value = "abcd"
        await expectUnknown("shift+left")
    }

    @Test func externalSelectionAndUnsupportedInputAreDistinct() async {
        editor.range = NSRange(location: 0, length: 2)
        for keys in ["shift+right", "shift+left", "option+shift+right", "cmd+shift+up"] {
            await expectUnknown(keys)
        }
        let invalid = await press("shift+delete")
        #expect(!invalid.ok && !invalid.message.contains("direction is unknown"))
        #expect(editor.writes == 0)
        #expect(await press("right").verified)
        #expect(editor.range == NSRange(location: 2, length: 0))
    }

    @Test func unicodeBoundariesInBothDirections() async {
        for character in ["🇮🇳", "👩🏽‍💻", "e\u{301}", "न", "\r\n"] {
            editor.value = "a" + character + character + "b"
            let width = character.utf16.count
            let caret = NSRange(location: 1 + width, length: 0)
            for (keys, reverse, start) in [("shift+left", "shift+right", 1),
                                           ("shift+right", "shift+left", caret.location)] {
                editor.range = caret
                #expect(await press(keys).verified)
                #expect(editor.range == NSRange(location: start, length: width))
                await expectUnknown(reverse)
            }
        }
    }

    @Test func verticalColumnIsPreservedWithinOneCommandOnly() async {
        editor.value = "abcd\nx\n1234"
        for (start, forward, reverse) in [(2, "shift+down", "shift+up"), (9, "shift+up", "shift+down")] {
            editor.range = NSRange(location: start, length: 0)
            #expect(await press(forward).verified)
            await expectUnknown(reverse)
            await expectUnknown(forward)
            editor.range = NSRange(location: start, length: 0)
            #expect(await press(forward + " x2").verified)
            #expect(editor.range == NSRange(location: 2, length: 7))
        }
    }

    @Test func driftBeforeWriteAndDuringVerification() async {
        for driftAt in [2, 3] {
            var reads = 0
            var writes = 0
            let result = await executor.executeSelection("shift+left", read: {
                reads += 1
                if reads == driftAt { return ("abce", self.editor.range) }
                return ("abcd", self.editor.range)
            }, write: { range in
                writes += 1
                self.editor.range = range
                return true
            })
            #expect(!result.ok && !result.retryable)
            #expect(writes == (driftAt == 2 ? 0 : 1))
        }
    }

    @Test func cancellationAtWriteAndPublication() async {
        for cancelAt in [2, 3] {
            await Task { @MainActor in
                let executor = DesktopActionExecutor(ownerToken: "offline")
                var current = NSRange(location: 2, length: 0)
                var reads = 0
                var writes = 0
                let result = await executor.executeSelection("shift+left", read: {
                    reads += 1
                    if reads == cancelAt { withUnsafeCurrentTask { $0?.cancel() } }
                    return ("abcd", current)
                }, write: { range in
                    writes += 1
                    current = range
                    return true
                })
                #expect(!result.ok && !result.verified)
                #expect(writes == (cancelAt == 2 ? 0 : 1))
                #expect(!result.retryable)
            }.value
        }
    }
}
