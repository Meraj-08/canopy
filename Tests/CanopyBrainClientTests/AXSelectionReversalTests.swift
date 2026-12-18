import Foundation
import Testing
@testable import CanopyBrainClient

struct AXSelectionReversalTests {
    typealias Policy = AXPresentationPolicy

    @Test func unknownAnchorDoesNotExpandOppositeEdge() throws {
        let caret = NSRange(location: 2, length: 0)
        for (first, reverse) in [("shift+left", "shift+right"), ("shift+right", "shift+left")] {
            let selected = try #require(Policy.selection(keys: first, value: "abcd", current: caret))
            // An AX range alone cannot identify which end the user is moving.
            #expect(Policy.selection(keys: reverse, value: "abcd", current: selected) == nil)
        }
    }

    @Test func repeatedReversalsAndCrossingTheAnchor() throws {
        let value = "abcdef"
        var current = NSRange(location: 3, length: 0)
        var previous: Policy.Selection?
        for (keys, location, length) in [
            ("shift+left", 2, 1), ("shift+right", 3, 0),
            ("shift+right", 3, 1), ("shift+left", 3, 0),
            ("shift+left x2", 1, 2), ("shift+right", 2, 1),
            ("shift+left", 1, 2), ("shift+right x3", 3, 1),
            ("shift+left x3", 1, 2), ("shift+right x2", 3, 0)
        ] {
            let change = try #require(Policy.selectionChange(keys: keys, value: value, current: current,
                                                            previous: previous))
            #expect(change.range == NSRange(location: location, length: length))
            previous = change
            current = change.range
        }
    }

    @Test func reversalsRespectUnicodeBoundaries() throws {
        for character in ["🇮🇳", "👩🏽‍💻", "e\u{301}", "न", "\r\n"] {
            let value = "a" + character + character + "b"
            let width = character.utf16.count
            let caret = NSRange(location: 1 + width, length: 0)
            for (keys, reverse, start) in [("shift+left", "shift+right", 1),
                                           ("shift+right", "shift+left", caret.location)] {
                let first = try #require(Policy.selectionChange(keys: keys, value: value, current: caret,
                                                               previous: nil))
                #expect(first.range == NSRange(location: start, length: width))
                let back = Policy.selectionChange(keys: reverse, value: value, current: first.range,
                                                  previous: first)
                #expect(back?.range == caret)
            }
        }
    }

    @Test func externalChangesInvalidateDirection() throws {
        let value = "abcd"
        let first = try #require(Policy.selectionChange(keys: "shift+left", value: value,
                                                       current: NSRange(location: 2, length: 0), previous: nil))
        for keys in ["shift+right", "shift+left", "option+shift+right", "cmd+shift+up"] {
            for (text, range) in [("abce", first.range), (value, NSRange(location: 2, length: 1)),
                                  (value, NSRange(location: 0, length: 2))] {
                #expect(Policy.selectionChange(keys: keys, value: text, current: range, previous: first) == nil)
            }
        }
        let moved = NSRange(location: 3, length: 0)
        #expect(Policy.selectionChange(keys: "shift+right", value: value, current: moved,
                                       previous: first)?.range == NSRange(location: 3, length: 1))
    }
}
