import Foundation

/// Local AX handles, never a title or planner-supplied identifier. The caller
/// keeps the existing app/window, capture, authority and permit checks.
@MainActor
final class NotesHeadingEdit<Handle: Equatable> {
    // A readable checkmark still identifies a heading when the command is
    // disabled or AX cannot enumerate its actions. Only activation needs Press.
    static func applies(bundle: String, role: String, selection: NSRange,
                        formatMenu: () -> Handle?, menuItem: (Handle, String) -> Handle?,
                        mark: (Handle) -> String) -> Bool {
        guard bundle == "com.apple.Notes", role == "AXTextArea", selection.length > 0,
              let menu = formatMenu(), let heading = menuItem(menu, "Heading") else { return false }
        return !mark(heading).isEmpty
    }

    struct Observation {
        let folder, list, row, editor: Handle
        let state: NoteState

        var readable: Bool {
            !state.locked && !state.shared && !state.folder.isEmpty && !state.selected.isEmpty &&
                state.titles.filter { $0 == state.selected }.count == 1 &&
                state.text.prefix(while: { !$0.isNewline }).utf8.elementsEqual(state.selected.utf8)
        }

        func permitsHeading(_ expected: String) -> Bool {
            // AX font names and sizes alone cannot prove where a mixed run starts.
            guard state.style == .heading, state.fonts.count == 1 else { return false }
            let title = String(expected.prefix(while: { !$0.isNewline }))
            return title == state.selected || !state.titles.contains(title)
        }

        func sameNote(as other: Observation) -> Bool {
            readable && folder == other.folder && list == other.list && row == other.row && editor == other.editor &&
                state.folder.utf8.elementsEqual(other.state.folder.utf8)
        }
    }

    private let original: Observation
    private let replacement, expected: String
    private let observe: (_ beforeWrite: Bool) -> Observation?
    private var claimed = false
    private var lost = false

    init?(original: Observation, prior: String, selection: NSRange, replacement: String,
          observe: @escaping (Bool) -> Observation?) {
        let state = original.state
        guard original.readable,
              state.text.utf8.elementsEqual(prior.utf8), state.range == selection,
              selection.length > 0, let range = AXPresentationPolicy.editorRange(selection, in: prior),
              !replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              replacement.rangeOfCharacter(from: .newlines.union(.controlCharacters)) == nil,
              !ActionRisk.disguised(replacement), !ActionRisk.disguised(String(prior[range])),
              let expected = DesktopActionExecutor.inserting(replacement, into: prior, selection: selection),
              !expected.utf8.elementsEqual(prior.utf8), original.permitsHeading(expected) else { return nil }
        var start = 0, end = 0
        (prior as NSString).getParagraphStart(&start, end: nil, contentsEnd: &end,
            for: NSRange(location: selection.location, length: 0))
        guard start == selection.location, end == NSMaxRange(selection) else { return nil }
        self.original = original
        self.replacement = replacement
        self.expected = expected
        self.observe = observe
    }

    /// Called after the cover hold. Never reuse a failed or successful claim.
    func precommit(_ text: String) -> DesktopResult? {
        let refusal = DesktopResult.refused("Check the selected Notes heading again.")
        guard !claimed else { return refusal }
        claimed = true
        guard text.utf8.elementsEqual(replacement.utf8), let fresh = observe(true),
              fresh.sameNote(as: original), fresh.permitsHeading(expected),
              fresh.state.fonts == original.state.fonts, fresh.state.range == original.state.range,
              fresh.state.text.utf8.elementsEqual(original.state.text.utf8) else {
            lost = true
            return refusal
        }
        return nil
    }

    /// GeneralAction may sample repeatedly. Once identity or text contradicts
    /// the approved edit, a later matching frame cannot repair that evidence.
    func effect() -> GeneralAction.Effect {
        guard claimed, !lost, let after = observe(false), after.sameNote(as: original) else {
            lost = true
            return .none
        }
        if after.state.text.utf8.elementsEqual(expected.utf8) { return .verified("Notes heading replacement matched") }
        if after.state.text.utf8.elementsEqual(original.state.text.utf8) { return .none }
        lost = true
        return .changed
    }
}
