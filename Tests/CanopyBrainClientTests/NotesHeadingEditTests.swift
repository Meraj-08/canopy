import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct NotesHeadingEditTests {
    typealias Edit = NotesHeadingEdit<Int>
    let prior = "Plan 📓\nFriday\nBody\nFriday"
    let expected = "Plan 📓\nSaturday\nBody\nFriday"

    private func note(_ text: String, row: Int = 3, editor: Int = 4) -> Edit.Observation {
        let state = NoteState(folder: "Work", titles: ["Plan 📓"], selected: "Plan 📓", text: text,
                              range: NSRange(location: 8, length: 6), items: [:], style: .heading,
                              fonts: [.init(name: "Helvetica", size: 18)])
        return .init(folder: 1, list: 2, row: row, editor: editor, state: state)
    }

    @Test(arguments: ["success", "selection", "row", "editor", "style", "body", "locked", "shared",
                      "replacement", "revoked", "expired", "stop", "lost", "wrongNote", "collateral",
                      "disabled", "unreadableActions", "disabledWrongNote", "unreadableActionsWrongNote"])
    func approvedReplacement(_ change: String) async throws {
        let now = Date().timeIntervalSince1970
        let wire: [String: Any] = [
            "kind": "type", "cmd_id": "edit", "args": ["text": "Saturday", "review": "required"],
            "permit": ["cmd_id": "edit", "permit_id": "p", "session_id": "fixture",
                       "target_app": "com.apple.Notes", "frame_seq": 1, "issued_at": now - 2,
                       "expires_at": now + (change == "expired" ? -1 : 60), "signature": "fixture"]
        ]
        let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
        let authority = LiveExecutionAuthority(mode: .background)
        try #require(authority.admit(detector: nil))
        let revision = try #require(authority.activeRevision)
        try #require(authority.beginCommand(revision: revision, expiresAt: now + 60))
        let original = note(prior)
        let item = MenuNode(mark: "✓", enabled: !change.hasPrefix("disabled"),
                            actions: change.hasPrefix("unreadableActions") ? nil : ["AXPress"])
        try #require(detectsHeading(item))
        var live: Edit.Observation? = original
        var writes = 0, asks = 0
        let edit = try #require(Edit(original: original, prior: prior, selection: original.state.range,
                                     replacement: "Saturday", observe: { _ in live }))
        let raw = await GeneralAction.perform(action, authority: authority, risk: .run, confirm: { _ in
            asks += 1
            if change == "stop" { authority.revoke() }
            return true
        }, current: { true }, recheck: { .run }, requireVerification: true, precommit: {
            // Simulate changes during the final cover hold, after confirmation.
            var state = original.state
            switch change {
            case "selection": state.range.location = 20
            case "style": state.style = nil
            case "body": state.text += "!"
            case "locked": state.locked = true
            case "shared": state.shared = true
            default: break
            }
            live = .init(folder: 1, list: 2, row: change == "row" ? 9 : 3,
                         editor: change == "editor" ? 9 : 4, state: state)
            if ["revoked", "disabled", "unreadableActions"].contains(change) { live = nil }
            return edit.precommit(change == "replacement" ? "Sunday" : "Saturday")
        }, write: {
            writes += 1
            let text = (prior as NSString).replacingCharacters(in: original.state.range, with: "Saturday")
            live = note(text)
            if change == "wrongNote" || change.hasSuffix("WrongNote") { live = note(text, row: 9) }
            if change == "lost" { live = nil }
            if change == "collateral" { live = note(text + "!") }
            return .delivered
        }, effect: edit.effect, evidence: "Synthetic note",
        timing: .init(settle: .zero, interval: .milliseconds(1)))
        let result = authority.endCommand(raw)
        #expect(asks == 1 && !result.retryable)
        switch change {
        case "success":
            #expect(result.verified && writes == 1 && live?.state.text == expected)
            #expect(edit.precommit("Saturday") != nil)
        case "wrongNote", "lost", "collateral", "disabledWrongNote", "unreadableActionsWrongNote":
            #expect(!result.verified && result.dispatchCertainty == .possiblySent && writes == 1)
            #expect(authority.hasUnresolvedWrite)
            live = note(expected)
            #expect(edit.effect() == .none)
            #expect(edit.precommit("Saturday") != nil)
        default:
            #expect(result.dispatchCertainty == .notSent && writes == 0)
        }
    }

    private struct MenuNode: Equatable {
        var mark = ""
        var enabled = true
        var actions: [String]? = ["AXPress"]
    }

    private func detectsHeading(_ item: MenuNode, bundle: String = "com.apple.Notes",
                                role: String = "AXTextArea", range: NSRange? = nil,
                                expectMenu: Bool = true) -> Bool {
        NotesHeadingEdit<MenuNode>.applies(bundle: bundle, role: role, selection: range ?? note(prior).state.range,
            formatMenu: {
                #expect(expectMenu)
                return MenuNode()
            }, menuItem: { _, title in title == "Heading" ? item : nil }, mark: { $0.mark })
    }

    @Test func ordinaryEditsKeepTheirExistingRoute() {
        let heading = MenuNode(mark: "✓")
        #expect(!detectsHeading(heading, bundle: "com.apple.TextEdit", expectMenu: false))
        #expect(!detectsHeading(heading, role: "AXTextField", expectMenu: false))
        #expect(!detectsHeading(heading, range: NSRange(), expectMenu: false))
        #expect(!detectsHeading(MenuNode()))
        #expect(detectsHeading(heading))
    }

    @Test func mixedFontRunsCannotBeBoundWithoutRanges() throws {
        let original = note(prior)
        func mixed(_ italicSuffix: Int) -> Edit.Observation {
            let length = original.state.range.length
            let runs: [(NSRange, NoteState.Font)] = [
                (.init(location: 0, length: length - italicSuffix), .init(name: "Helvetica", size: 18)),
                (.init(location: length - italicSuffix, length: italicSuffix), .init(name: "Helvetica-Oblique", size: 18))
            ]
            var state = original.state
            state.fonts = runs.map { $0.1 } // Same projection as EverydayAccessibility.fonts.
            return .init(folder: 1, list: 2, row: 3, editor: 4, state: state)
        }
        let before = mixed(3), changed = mixed(4)
        #expect(before.state.fonts == changed.state.fonts)
        let candidate = Edit(original: before, prior: prior, selection: before.state.range,
                             replacement: "Saturday", observe: { _ in changed })
        #expect(candidate == nil)
        if let candidate { #expect(candidate.precommit("Saturday") != nil) }
        let edit = try #require(Edit(original: original, prior: prior, selection: original.state.range,
                                     replacement: "Saturday", observe: { _ in changed }))
        #expect(edit.precommit("Saturday")?.dispatchCertainty == .notSent)
    }

    @Test(arguments: ["existing", "duringReview", "unique", "staleList"])
    func firstHeadingMustRemainUnique(_ scenario: String) throws {
        func title(_ name: String, collision: Bool) -> Edit.Observation {
            var state = note(name + "\nBody").state
            state.selected = name
            state.titles = [name, collision ? "Budget" : "Projects"]
            state.range = NSRange(location: 0, length: name.utf16.count)
            return .init(folder: 1, list: 2, row: 3, editor: 4, state: state)
        }
        let original = title("Plan", collision: scenario == "existing")
        let candidate = Edit(original: original, prior: original.state.text, selection: original.state.range,
                             replacement: "Budget", observe: { beforeWrite in
            if beforeWrite { return title("Plan", collision: scenario == "duringReview" || scenario == "existing") }
            if scenario == "staleList" {
                var stale = original.state
                stale.text = "Budget\nBody"
                return .init(folder: 1, list: 2, row: 3, editor: 4, state: stale)
            }
            return title("Budget", collision: false)
        })
        var writes = 0
        if scenario == "existing" { #expect(candidate == nil) }
        else { try #require(candidate != nil) }
        if let edit = candidate {
            if let refusal = edit.precommit("Budget") {
                #expect(refusal.dispatchCertainty == .notSent)
            } else {
                writes += 1
                if scenario == "staleList" {
                    #expect(edit.effect() == .none)
                    #expect(edit.precommit("Budget") != nil)
                } else {
                    guard case .verified = edit.effect() else { Issue.record("Rename was not verified"); return }
                }
            }
        }
        #expect(writes == (scenario == "unique" || scenario == "staleList" ? 1 : 0))
    }

    @Test func exactParagraphOnly() {
        let original = note(prior)
        for selection in [NSRange(location: 8, length: 3), NSRange(location: 8, length: 0)] {
            var state = original.state
            state.range = selection
            let partial = Edit.Observation(folder: 1, list: 2, row: 3, editor: 4, state: state)
            #expect(Edit(original: partial, prior: prior, selection: selection, replacement: "Tea",
                         observe: { _ in partial }) == nil)
        }
    }
}
