import AppKit
import ApplicationServices

struct TextEditSelection {
    static let rangeLimit = 4096
    static let documentByteLimit = 262144

    let range: NSRange
    let text: String

    // A change outside the range can change the whole-word matches we approved.
    let replacementField: String?

    func matches(focused: Bool?, ranges: [NSRange]?, selected: String?, field: String? = nil) -> Bool {
        if let replacementField {
            guard let field, field.utf8.count <= Self.documentByteLimit,
                  field.utf8.elementsEqual(replacementField.utf8) else { return false }
        }
        return focused == true && ranges == [range] && range.length > 0 && !text.isEmpty &&
            selected?.utf8.elementsEqual(text.utf8) == true
    }

    static func precommit(_ approved: Self?, hold: () -> DesktopResult?,
                          read: (Self) -> Bool) -> DesktopResult? {
        if let refusal = hold() { return refusal }
        guard let approved, read(approved) else { return .refused("Check the TextEdit selection.") }
        return nil
    }

    // One uncached, bounded request after the cover hold. Multiple selections
    // can otherwise make a menu command affect text outside the preview.
    func current(_ editor: AXUIElement) -> Bool {
        var keys = [kAXFocusedAttribute, kAXSelectedTextRangesAttribute, kAXSelectedTextAttribute]
        if replacementField != nil { keys.append(kAXValueAttribute) }
        var raw: CFArray?
        guard AXUIElementSetMessagingTimeout(editor, 0.04) == .success,
              AXUIElementCopyMultipleAttributeValues(editor, keys as CFArray, [], &raw) == .success,
              let values = raw as? [CFTypeRef], values.count == keys.count,
              let ranges = values[1] as? [CFTypeRef], ranges.count == 1,
              CFGetTypeID(ranges[0]) == AXValueGetTypeID() else { return false }
        var span = CFRange()
        guard AXValueGetValue(ranges[0] as! AXValue, .cfRange, &span) else { return false }
        return matches(focused: values[0] as? Bool, ranges: [NSRange(location: span.location, length: span.length)],
                       selected: values[2] as? String,
                       field: replacementField == nil ? nil : AXEditorEvidence.text(
                           status: .success, value: values[3], characterCount: nil, selection: nil))
    }
}

extension EverydayAccessibility {
    private func richDocument() -> Bool? {
        guard let bar = root.element(kAXMenuBarAttribute),
              let format = AXPresentationControls.child(bar, role: kAXMenuBarItemRole, title: "Format"),
              let menu = AXPresentationControls.child(format, role: kAXMenuRole),
              let items = menu.read(kAXChildrenAttribute) as? [AXUIElement], items.count <= 128 else { return nil }
        var rich: Bool?
        for item in items {
            guard let role = item.read(kAXRoleAttribute) as? String else { return nil }
            if role != kAXMenuItemRole { continue }
            guard let title = item.read(kAXTitleAttribute) as? String else { return nil }
            if title == "Make Plain Text" || title == "Make Rich Text" {
                guard rich == nil else { return nil }
                rich = title == "Make Plain Text"
            }
        }
        return rich
    }

    func textEditStep(_ intent: EverydayIntent) throws -> Step {
        let missing = EverydayFailure("Select text in one TextEdit document and try again.")
        guard let editor = root.element(kAXFocusedUIElementAttribute), nativeInWindow(editor, window),
              editor.string(kAXRoleAttribute) == kAXTextAreaRole,
              let range = editor.selectedRange, range.length > 0, range.length <= TextEditSelection.rangeLimit,
              let title = window.read(kAXTitleAttribute) as? String, !title.isEmpty,
              WindowCaptureScope.allowsText(title), let document = window.paragraphReference, let rich = richDocument() else { throw missing }
        if case .style(let style) = intent { try style.requireRich(rich) }

        func contents() -> NSAttributedString? {
            guard let nodes = scanWindow(window), nodes.contains(editor), nativeInWindow(editor, window),
                  !window.protectedParagraphField, !editor.protectedParagraphField,
                  window.string(kAXTitleAttribute).utf8.elementsEqual(title.utf8),
                  window.paragraphReference?.utf8.elementsEqual(document.utf8) == true,
                  editor.element(kAXWindowAttribute) == window, root.element(kAXFocusedUIElementAttribute) == editor,
                  richDocument() == rich, let text = editor.editorText,
                  text.utf8.count <= TextEditSelection.documentByteLimit else { return nil }
            return editor.paragraphContents(text)
        }

        guard let before = contents(), let r = Range(range, in: before.string) else { throw missing }
        let replacementField: String?
        if case .replaceSelection = intent { replacementField = before.string } else { replacementField = nil }
        let selection = TextEditSelection(range: range, text: String(before.string[r]), replacementField: replacementField)
        guard ParagraphTransfer.accepts(selection.text, protected: false), !ActionRisk.disguised(selection.text),
              selection.current(editor) else { throw missing }
        let action: String
        let preview: String
        let available: () -> Bool
        let write: (() -> Bool) -> GeneralAction.Delivery
        let proves: (NSAttributedString) -> Bool
        var replacement: String?
        switch intent {
        case .style(let style):
            guard let proof = ParagraphBoldProof(before: before, range: range, style: style) else {
                throw EverydayFailure(style == .headingSize ? "Select a whole paragraph with one font size." :
                    "Check the selection and whether this style is already on.")
            }
            guard let item = format(intent) else { throw missing }
            available = { format(intent) == item && (style == .headingSize || ParagraphBold.unmarked(item)) }
            if let size = proof.size {
                action = "Increase the heading size one step from \(size) pt?"
            } else {
                action = style == .italic ? "Make the selection italic?" : "Underline the selection?"
            }
            preview = selection.text
            write = { _ in item.pressOnce() }
            proves = { after in
                guard selection.current(editor), format(intent) == item, proof.matches(after) else { return false }
                return style == .headingSize || (item.read(kAXMenuItemMarkCharAttribute) as? String)?.isEmpty == false
            }
        case .replaceSelection(let find, let new):
            let edit = try TextEditReplacement(before, range, find, new)
            action = edit.title
            preview = "Before: \(selection.text)\nAfter: \(edit.value)"
            replacement = edit.value
            available = { editor.accepts(kAXSelectedTextAttribute) }
            write = { _ in
                AXUIElementSetAttributeValue(editor, kAXSelectedTextAttribute as CFString,
                                             edit.value as CFString) == .success ? .delivered : .unknown
            }
            proves = edit.matches
        default: throw missing
        }
        return Step(control: editor, title: action, detail: title, text: preview, current: {
            guard let fresh = contents(), fresh.string.utf8.elementsEqual(before.string.utf8),
                  fresh.isEqual(to: before), selection.current(editor), available() else { return false }
            return true
        }, write: write, verified: {
            guard let after = contents() else { return false }
            return proves(after)
        }, textEditSelection: selection, replacement: replacement)
    }
}
