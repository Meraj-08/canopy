import AppKit
import CryptoKit

/// One ticket per proposed destination. Crossing the write boundary permanently
/// spends it, even if the result never comes back.
package struct ParagraphTransfer {
    package let original: String
    package private(set) var deadline = ContinuousClock.now + .seconds(90)
    package private(set) var ticket = UUID()
    private enum State { case ready, sending, received, uncertain, cancelled }
    private var state = State.ready
    package var uncertain: Bool { state == .sending || state == .uncertain }
    package var reachedDocument: Bool { state == .received }
    package var ready: Bool { state == .ready && .now < deadline }

    package init(original: String) { self.original = original }

    package mutating func redirect() -> Bool {
        guard ready else { return false }
        ticket = UUID()
        return true
    }

    package mutating func hold(until expiry: ContinuousClock.Instant) {
        deadline = min(deadline, expiry)
    }

    package mutating func begin(_ id: UUID, now: ContinuousClock.Instant = .now) -> Bool {
        guard ready, now < deadline, ticket == id else { return false }
        state = .sending
        return true
    }

    package mutating func settle(_ outcome: DispatchCertainty) {
        guard state == .sending else { return }
        switch outcome {
        case .observedEffect: state = .received
        case .notSent: state = .ready
        case .possiblySent, .dispatched: state = .uncertain
        }
    }

    package mutating func cancel() { state = .cancelled }

    package static func accepts(_ text: String, protected: Bool) -> Bool {
        !protected && text.unicodeScalars.count <= 2048 &&
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            text.rangeOfCharacter(from: .controlCharacters) == nil &&
            RequestGuard.allows(text) && WindowCaptureScope.allowsText(text)
    }

    /// The user selects the entire pair. Do not extend a selection into
    /// neighboring text or guess which paragraph should move.
    package static func swapping(in value: String, selection: NSRange) -> String? {
        guard let range = Range(selection, in: value), selection.length <= 4096,
              range.lowerBound == value.startIndex || value[value.index(before: range.lowerBound)] == "\n",
              range.upperBound == value.endIndex || value[range.upperBound] == "\n" else { return nil }
        let lines = value[range].components(separatedBy: "\n")
        guard lines.count == 2, lines[0] != lines[1], lines.allSatisfy({ accepts($0, protected: false) }) else {
            return nil
        }
        return lines[1] + "\n" + lines[0]
    }

    package static func once(_ text: String, in value: String) -> Bool {
        guard !text.isEmpty, let first = value.range(of: text, options: .literal) else { return false }
        return value.range(of: text, options: [.literal, .backwards]) == first
    }
}

package struct ParagraphInventory<Key: Hashable, Value: Equatable> {
    package let values: [Key: Value]
    package init(values: [Key: Value]) { self.values = values }

    package func candidates(excluding excluded: Set<Key>) -> [Key] {
        values.keys.filter { !excluded.contains($0) }
    }

    package func unchanged(except destination: Key, current: [Key: Value]) -> Bool {
        current[destination] != nil && current.keys == values.keys &&
            values.allSatisfy { $0.key == destination || current[$0.key] == $0.value }
    }
}

@MainActor
package struct ParagraphSource {
    package let target: DesktopTarget
    package let name: String
    package let text: String

    package var reorder: NSRange? = nil
    // Verify the original editor in place, even when TextEdit has taken focus.
    package var isCurrent: @MainActor () -> Bool = { false }

    package static func capture(_ target: DesktopTarget, reorder: Bool = false, cue: SpokenPoint? = nil,
                                requireSelection: Bool = false) -> Self? {
        guard ["com.apple.Notes", "com.apple.TextEdit"].contains(target.bundle),
              CapturePrivacyFilter().allowsWindow(bundleID: target.bundle),
              AppleSignature.matches(pid: target.pid, bundle: target.bundle),
              let window = target.window, DesktopTarget.foreground() == target,
              !window.sensitive, window.bool(kAXModalAttribute) != true else { return nil }
        let root = AXUIElementCreateApplication(target.pid)
        guard AXUIElementSetMessagingTimeout(root, 0.08) == .success,
              let field = root.element(kAXFocusedUIElementAttribute), field.editable,
              field.string(kAXRoleAttribute) == kAXTextAreaRole, !field.protectedParagraphField,
              field.element(kAXWindowAttribute) == window, let range = field.selectedRange,
              range.location >= 0, range.length >= 0, !requireSelection || range.length > 0 else { return nil }
        // A recorded cue must still hit the same focused editor, not just the
        // same app. Never replace missing evidence with the current mouse.
        if let cue {
            guard !reorder, cue.expires > .now, cue.pid == target.pid,
                  let scope = WindowCaptureScope.focused(pid: target.pid, bundle: target.bundle, observedWindow: window),
                  scope.display?.id == cue.display,
                  VerifiedTarget.frontWindowID(pid: target.pid, bounds: scope.bounds) == cue.window,
                  let identity = cue.identity, SpokenPoint.Identity.capture(cue.point, in: target) == identity,
                  case let .control(control, _, _, _, _, _) = identity, control == field,
                  let hit = field.character(at: cue.point), hit.length > 0,
                  range.length == 0 || NSLocationInRange(hit.location, range) else { return nil }
        }
        let text: String
        var pointedDigest: SHA256.Digest?
        if reorder {
            guard target.bundle == "com.apple.TextEdit", let value = field.editorText,
                  let swapped = ParagraphTransfer.swapping(in: value, selection: range) else { return nil }
            text = swapped
        } else if range.length > 0 {
            guard range.length <= 4096, let selected = field.read(kAXSelectedTextAttribute) as? String,
                  selected.utf16.count == range.length else { return nil }
            text = selected
        } else {
            // Only a direct hit on the focused field can supply a pointed paragraph.
            guard let point = cue?.point ?? CGEvent(source: nil)?.location else { return nil }
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),
                    Float(point.x), Float(point.y), &hit) == .success, hit == field,
                  let character = field.character(at: point), character.length > 0,
                  let value = field.editorText, value.utf8.count <= 262144,
                  Range(character, in: value) != nil else { return nil }
            pointedDigest = SHA256.hash(data: Data(value.utf8))
            let string = value as NSString
            text = string.substring(with: string.paragraphRange(for: character)).trimmingCharacters(in: .newlines)
        }
        let title = window.string(kAXTitleAttribute)
        guard cue.map({ $0.expires > .now }) ?? true,
              !field.protectedParagraphField, reorder || ParagraphTransfer.accepts(text, protected: false),
              WindowCaptureScope.allowsText(title), field.selectedRange == range,
              root.element(kAXFocusedUIElementAttribute) == field, DesktopTarget.foreground() == target else { return nil }
        let app = target.bundle == "com.apple.Notes" ? "Notes" : "TextEdit"
        return Self(target: target, name: title.isEmpty ? app : app + " · " + title, text: text,
                    reorder: reorder ? range : nil) { [pointedDigest] in
            guard CapturePrivacyFilter().allowsWindow(bundleID: target.bundle),
                  AppleSignature.matches(pid: target.pid, bundle: target.bundle),
                  !window.sensitive, window.bool(kAXModalAttribute) != true,
                  window.string(kAXTitleAttribute) == title, field.element(kAXWindowAttribute) == window,
                  field.editable, !field.protectedParagraphField, field.selectedRange == range else { return false }
            if let pointedDigest {
                guard let value = field.editorText, value.utf8.count <= 262144 else { return false }
                return SHA256.hash(data: Data(value.utf8)) == pointedDigest
            }
            guard let selected = field.read(kAXSelectedTextAttribute) as? String else { return false }
            return selected.utf8.elementsEqual(text.utf8)
        }
    }
}

/// The inventory keeps no neighboring editor values, only in-memory comparisons.
@MainActor
package struct ParagraphDocuments {
    package struct Stamp: Equatable {
        package let identity: EditDestination<AXUIElement>
        let editor: AXUIElement
        let minimized: Bool
        let digest: SHA256.Digest
    }

    package let inventory: ParagraphInventory<AXUIElement, Stamp>

    static func documentWindows<Window>(_ windows: [Window], subrole: (Window) -> String?) -> [Window]? {
        // Omitting the same unreadable window twice would falsely prove it unchanged.
        var documents: [Window] = []
        for window in windows {
            guard let role = subrole(window) else { return nil }
            switch role {
            case kAXStandardWindowSubrole: documents.append(window)
            case kAXDialogSubrole, kAXSystemDialogSubrole, kAXFloatingWindowSubrole: continue
            default: return nil
            }
        }
        return documents
    }

    static func scan<Node: Hashable, Value>(windows: [Node]?, subrole: (Node) -> String?,
                                           minimized: (Node) -> Bool?, children: (Node) -> [Node]?,
                                           role: (Node) -> String?, stamp: (Node, Node, Bool) -> Value?) -> [Node: Value]? {
        guard let windows, windows.count <= 12, Set(windows).count == windows.count,
              let documents = documentWindows(windows, subrole: subrole) else { return nil }
        var values = [Node: Value]()
        for window in documents {
            guard let minimized = minimized(window), let nodes = children(window) else { return nil }
            var editor: Node?
            for node in nodes {
                guard let kind = role(node), !kind.isEmpty else { return nil }
                guard kind == kAXScrollAreaRole else { continue }
                guard let contents = children(node) else { return nil }
                for child in contents {
                    guard let kind = role(child), !kind.isEmpty else { return nil }
                    if kind == kAXTextAreaRole {
                        guard editor == nil else { return nil }
                        editor = child
                    }
                }
            }
            guard let editor, let value = stamp(window, editor, minimized) else { return nil }
            values[window] = value
        }
        return values
    }

    package static func observe() -> Self? {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit")
        guard apps.count <= 1, CapturePrivacyFilter().allowsWindow(bundleID: "com.apple.TextEdit") else { return nil }
        guard let app = apps.first else { return Self(inventory: .init(values: [:])) }
        guard AppleSignature.matches(pid: app.processIdentifier, bundle: "com.apple.TextEdit") else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard AXUIElementSetMessagingTimeout(root, 0.08) == .success else { return nil }
        let stamps = scan(windows: root.read(kAXWindowsAttribute) as? [AXUIElement],
            subrole: { $0.read(kAXSubroleAttribute) as? String },
            minimized: { $0.bool(kAXMinimizedAttribute) },
            children: { $0.read(kAXChildrenAttribute) as? [AXUIElement] },
            role: { $0.read(kAXRoleAttribute) as? String }
        ) { window, field, minimized -> Stamp? in
            guard !window.protectedParagraphField, window.bool(kAXModalAttribute) == false,
                  let title = window.read(kAXTitleAttribute) as? String,
                  field.element(kAXWindowAttribute) == window, !field.protectedParagraphField,
                  let value = field.editorText, value.utf8.count <= 262144 else { return nil }
            var raw: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &raw)
            let reference = (raw as? URL)?.absoluteString ?? (raw as? String)
            guard status == .noValue || (status == .success && reference != nil) else { return nil }
            let identity = EditDestination(pid: app.processIdentifier, window: window, title: title,
                                           document: reference ?? "")
            guard let name = identity.name, WindowCaptureScope.allowsText(name) else { return nil }
            return Stamp(identity: identity, editor: field, minimized: minimized, digest: SHA256.hash(data: Data(value.utf8)))
        }
        guard let stamps else { return nil }
        return Self(inventory: .init(values: stamps))
    }

    package func verified(_ destination: Stamp, text: String) -> Bool {
        let key = destination.identity.window
        guard let after = Self.observe()?.inventory.values, inventory.unchanged(except: key, current: after),
              let current = after[key], !current.minimized, !destination.minimized,
              current.identity == destination.identity, current.editor == destination.editor,
              !current.editor.protectedParagraphField, let value = current.editor.editorText,
              SHA256.hash(data: Data(value.utf8)) == current.digest else { return false }
        return ParagraphTransfer.once(text, in: value)
    }
}

/// Installed for one executor call. The signed command carries a unique reference,
/// never a string that can be interpreted as another instruction.
@MainActor
package struct ParagraphWrite {
    let source: ParagraphSource
    let destination: ParagraphDocuments.Stamp
    let reference: String
    let current: @MainActor () -> Bool
    let begin: @MainActor () -> Bool

    package init(source: ParagraphSource, destination: ParagraphDocuments.Stamp, reference: String,
                 current: @escaping @MainActor () -> Bool, begin: @escaping @MainActor () -> Bool) {
        self.source = source
        self.destination = destination
        self.reference = reference
        self.current = current
        self.begin = begin
    }

    func matches(field: AXUIElement, destination identity: EditDestination<AXUIElement>?, prior: String) -> Bool {
        current() && !field.protectedParagraphField && destination.identity == identity && destination.editor == field &&
            (source.reorder.map { field.selectedRange == $0 && ParagraphTransfer.swapping(in: prior, selection: $0) == source.text }
                ?? (field.selectedRange?.length == 0)) &&
            SHA256.hash(data: Data(prior.utf8)) == destination.digest &&
            !prior.contains(source.text) && DesktopTarget.foreground()?.window == destination.identity.window
    }
}

extension ParagraphDocuments.Stamp {
    @MainActor package var selection: NSRange? { editor.selectedRange }

    @MainActor package func isCurrent(_ range: NSRange) -> Bool {
        guard let target = DesktopTarget.foreground(), target.pid == identity.pid,
              target.window == identity.window, target.bundle == "com.apple.TextEdit",
              AXUIElementCreateApplication(target.pid).element(kAXFocusedUIElementAttribute) == editor,
              !editor.protectedParagraphField, let text = editor.editorText, SHA256.hash(data: Data(text.utf8)) == digest,
              editor.selectedRange == range else { return false }
        return true
    }
}

private extension AXUIElement {
    var protectedParagraphField: Bool {
        func optional(_ key: String) -> String? {
            var raw: CFTypeRef?
            switch AXUIElementCopyAttributeValue(self, key as CFString, &raw) {
            case .success: return raw as? String
            case .noValue, .attributeUnsupported: return ""
            default: return nil
            }
        }
        guard let role = read(kAXRoleAttribute) as? String, !role.isEmpty,
              let subrole = optional(kAXSubroleAttribute), let title = optional(kAXTitleAttribute),
              let description = optional(kAXDescriptionAttribute), let identifier = optional(kAXIdentifierAttribute),
              let placeholder = optional(kAXPlaceholderValueAttribute) else { return true }
        return AXTreeCrawler.isSecureField(role: role, subrole: subrole, title: title, descriptionText: description,
                                           identifier: identifier, placeholder: placeholder)
    }
}

/// Consent stays bound to the original caret until AX accepts the range write.
/// Only the exact predicted range may then pass readback and unlock Bold.
@MainActor
package final class ReviewedParagraphSelection {
    private let digest: SHA256.Digest
    let expected: NSRange
    let preview: String
    package private(set) var current: NSRange
    private var written = false

    init?(text: String, caret: NSRange) {
        // Swift treats CRLF as one Character. At a separator the caret still
        // belongs to the preceding line. Just after it, a new line has begun.
        guard caret.length == 0, let cursor = Range(caret, in: text)?.lowerBound,
              let end = text[..<cursor].lastIndex(where: { $0.isNewline }) else { return nil }
        let start = text[..<end].lastIndex(where: { $0.isNewline }).map { text.index(after: $0) } ?? text.startIndex
        let paragraph = String(text[start..<end])
        guard ParagraphTransfer.accepts(paragraph, protected: false) else { return nil }
        digest = SHA256.hash(data: Data(text.utf8))
        current = caret
        expected = NSRange(start..<end, in: text)
        preview = paragraph
    }

    func accepts(_ action: DesktopAction, bundle: String, field: AXUIElement) -> Bool {
        bundle == "com.apple.TextEdit" && action.kind == "press" && action.args.review == "required"
            && action.args.keys == "option+shift+up" && !written && field.selectedRange == current
            && matches(field.editorText) && field.accepts(kAXSelectedTextRangeAttribute)
    }

    func write(to field: AXUIElement?) -> GeneralAction.Delivery {
        write { expected in
            var range = CFRange(location: expected.location, length: expected.length)
            guard let field, field.selectedRange == current, matches(field.editorText),
                  let value = AXValueCreate(.cfRange, &range) else { return false }
            return AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, value) == .success
        }
    }

    func write(_ setRange: (NSRange) -> Bool) -> GeneralAction.Delivery {
        guard !written, setRange(expected) else { return .unknown }
        current = expected
        written = true
        return .delivered
    }

    func readback<Editor: Equatable>(editor: Editor, focused: Editor?, range: NSRange?, text: String?) -> GeneralAction.Effect {
        guard editor == focused, verified(range), matches(text) else { return .none }
        return .verified("AX selection range matched without changing text")
    }

    package func verified(_ range: NSRange?) -> Bool { written && range == expected }

    func matches(_ text: String?) -> Bool {
        guard let text else { return false }
        return SHA256.hash(data: Data(text.utf8)) == digest
    }
}

extension ParagraphDocuments.Stamp {
    @MainActor package func previousParagraph(from caret: NSRange) -> ReviewedParagraphSelection? {
        guard isCurrent(caret), let text = editor.editorText,
              SHA256.hash(data: Data(text.utf8)) == digest else { return nil }
        return ReviewedParagraphSelection(text: text, caret: caret)
    }
}

@MainActor
package struct ParagraphBold {
    private let document: ParagraphDocuments.Stamp
    private let range: NSRange

    package init(document: ParagraphDocuments.Stamp, range: NSRange) {
        self.document = document
        self.range = range
    }

    var preview: String? {
        guard range.length > 0, document.isCurrent(range), let text = document.editor.editorText,
              SHA256.hash(data: Data(text.utf8)) == document.digest,
              let selected = Range(range, in: text) else { return nil }
        let value = String(text[selected])
        return ParagraphTransfer.accepts(value, protected: false) ? value : nil
    }

    static func unmarked(_ command: AXUIElement) -> Bool {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(command, kAXMenuItemMarkCharAttribute as CFString, &value)
        return unmarked(status: status, mark: value as? String)
    }

    static func unmarked(status: AXError, mark: String?) -> Bool {
        switch status {
        case .noValue: return true
        case .success: return mark?.isEmpty == true
        default: return false
        }
    }

    func precommit(root: AXUIElement, hold: () -> DesktopResult?) -> DesktopResult? {
        let field = document.editor
        return Self.afterHold(hold, editor: field, range: range) {
            guard AXUIElementSetMessagingTimeout(root, 0.04) == .success,
                  AXUIElementSetMessagingTimeout(field, 0.04) == .success,
                  let focused = root.element(kAXFocusedUIElementAttribute), focused == field else { return (nil, nil) }
            return (focused, field.selectedRange)
        }
    }

    static func afterHold<Editor: Equatable>(_ hold: () -> DesktopResult?, editor: Editor, range: NSRange,
                                            read: () -> (Editor?, NSRange?)) -> DesktopResult? {
        if let refusal = hold() { return refusal }
        let (focused, selected) = read()
        guard focused == editor, selected == range else { return .refused("The selection changed. Check the heading.") }
        return nil
    }
}

extension ParagraphWrite {
    static func readback<Editor: Equatable>(editor: Editor, focused: Editor?, expected: String,
                                           text: String?) -> GeneralAction.Effect {
        guard editor == focused, let text, text.utf8.elementsEqual(expected.utf8) else { return .none }
        return .verified("AX selection replacement matched")
    }
}

/// TextEdit's menu mark alone cannot establish which characters changed.
/// Keep a digest and UTF-16 offsets only, never a copy of the document.
@MainActor
struct ParagraphBoldProof {
    private let digest: SHA256.Digest
    private let range: NSRange
    private let expected: IndexSet

    init?(before: NSAttributedString, range: NSRange) {
        guard range.length > 0, Range(range, in: before.string) != nil,
              let offsets = Range(range), var bold = Self.boldOffsets(before),
              !bold.intersects(integersIn: offsets) else { return nil }
        bold.insert(integersIn: offsets)
        expected = bold
        self.range = range
        digest = SHA256.hash(data: Data(before.string.utf8))
    }

    private static func boldOffsets(_ text: NSAttributedString) -> IndexSet? {
        let key = NSAttributedString.Key("AXFont")
        let nameKey = "AXFontName"
        var bold = IndexSet()
        var index = 0
        while index < text.length {
            var run = NSRange()
            guard let attributes = text.attribute(key, at: index, effectiveRange: &run) as? [String: Any],
                  let name = attributes[nameKey] as? String, let font = NSFont(name: name, size: 12),
                  font.fontName == name, let offsets = Range(run), offsets.upperBound > index else { return nil }
            if font.fontDescriptor.symbolicTraits.contains(.bold) { bold.insert(integersIn: offsets) }
            index = offsets.upperBound
        }
        return bold
    }

    func readback<Editor: Equatable>(editor: Editor, focused: Editor?, selected: NSRange?,
                                    after: NSAttributedString?, mark: String?) -> GeneralAction.Effect {
        guard mark?.isEmpty == false, editor == focused, selected == range, let after,
              SHA256.hash(data: Data(after.string.utf8)) == digest,
              Self.boldOffsets(after) == expected else { return .none }
        return .verified("AX bold range matched without changing text")
    }
}

extension ParagraphBold {
    private func contents() -> NSAttributedString? {
        let field = document.editor
        guard document.isCurrent(range), let text = field.editorText,
              SHA256.hash(data: Data(text.utf8)) == document.digest else { return nil }
        var span = CFRange(location: 0, length: text.utf16.count)
        var value: CFTypeRef?
        guard let parameter = AXValueCreate(.cfRange, &span),
              AXUIElementCopyParameterizedAttributeValue(field, kAXAttributedStringForRangeParameterizedAttribute as CFString,
                                                        parameter, &value) == .success,
              let result = value as? NSAttributedString, result.string.utf8.elementsEqual(text.utf8) else { return nil }
        return result
    }

    func proof() -> ParagraphBoldProof? {
        guard let before = contents() else { return nil }
        return ParagraphBoldProof(before: before, range: range)
    }

    func readback(_ proof: ParagraphBoldProof, root: AXUIElement, mark: String?) -> GeneralAction.Effect {
        guard let mark, !mark.isEmpty, let after = contents() else { return .none }
        return proof.readback(editor: document.editor, focused: root.element(kAXFocusedUIElementAttribute),
                              selected: document.editor.selectedRange, after: after, mark: mark)
    }
}
