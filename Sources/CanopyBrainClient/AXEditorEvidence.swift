import AppKit
import ApplicationServices
import CryptoKit

/// Keep file identity and text local. An AX transport failure is never a blank draft.
enum AXEditorEvidence {
    static func insertionAttribute(bundle: String, role: String, text: String?, selection: NSRange?,
                                   selectedTextWritable: Bool, valueWritable: Bool,
                                   allowBlankValue: Bool) -> String? {
        guard let text, let selection, AXPresentationPolicy.editorRange(selection, in: text) != nil else { return nil }
        if selectedTextWritable { return kAXSelectedTextAttribute }
        // Only the zero-length edit can use AXValue without replacing existing content.
        guard allowBlankValue, bundle == "com.apple.TextEdit", role == kAXTextAreaRole,
              valueWritable, isEmptyInsertion(selection: selection, text: text) else { return nil }
        return kAXValueAttribute
    }

    static func isEmptyInsertion(selection: NSRange?, text: String?) -> Bool {
        selection == NSRange(location: 0, length: 0) && text?.isEmpty == true
    }

    static func matchesDocument(_ attribute: Any?, required: URL) -> Bool {
        let url: URL?
        if let path = attribute as? String, path.hasPrefix("/") {
            url = URL(fileURLWithPath: path)
        } else if let string = attribute as? String {
            url = URL(string: string)
        } else {
            url = attribute as? URL
        }
        guard required.isFileURL, let url, url.isFileURL, url.path.hasPrefix("/"),
              ["", "localhost"].contains(url.host?.lowercased() ?? ""),
              url.user == nil, url.password == nil, url.port == nil, url.query == nil,
              url.fragment == nil else { return false }
        return url.resolvingSymlinksInPath().path.utf8.elementsEqual(
            required.resolvingSymlinksInPath().path.utf8)
    }

    static func text(status: AXError, value: Any?, characterCount: NSNumber?, selection: NSRange?) -> String? {
        if status == .success {
            return (value as? String) ?? (value as? NSAttributedString)?.string
        }
        guard status == .noValue, value == nil, let characterCount,
              CFGetTypeID(characterCount) != CFBooleanGetTypeID(), characterCount.doubleValue == 0,
              selection == NSRange(location: 0, length: 0) else { return nil }
        return ""
    }
}

extension AXUIElement {
    func insertionAttribute(bundle: String, text: String?, selection: NSRange?, allowBlankValue: Bool) -> String? {
        AXEditorEvidence.insertionAttribute(bundle: bundle, role: string(kAXRoleAttribute), text: text,
            selection: selection, selectedTextWritable: accepts(kAXSelectedTextAttribute),
            valueWritable: allowBlankValue && accepts(kAXValueAttribute), allowBlankValue: allowBlankValue)
    }

    var editorText: String? {
        guard editable else { return nil }
        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(self, kAXValueAttribute as CFString, &raw)
        if status == .noValue, string(kAXRoleAttribute) == kAXTextAreaRole {
            return AXEditorEvidence.text(status: status, value: raw,
                characterCount: read(kAXNumberOfCharactersAttribute) as? NSNumber, selection: selectedRange)
        }
        return AXEditorEvidence.text(status: status, value: raw, characterCount: nil, selection: nil)
    }

    func accepts(_ attribute: String) -> Bool {
        var writable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(self, attribute as CFString, &writable) == .success && writable.boolValue
    }
}

/// The identity survives an AX refresh only when all local evidence still matches.
/// A review can never move to another handle with the same title or ordinal.
struct AXEditorIdentity<Handle: Equatable>: Equatable {
    let pid: pid_t
    let scope: UUID
    let window, field: Handle
    let focus: Handle?
    let selection: NSRange?
    let writeAttribute: String?
    let digest: SHA256.Digest

    init(pid: pid_t, scope: UUID, window: Handle, field: Handle, focus: Handle?,
         selection: NSRange?, text: String, writeAttribute: String? = nil) {
        self.pid = pid
        self.scope = scope
        self.window = window
        self.field = field
        self.focus = focus
        self.selection = selection
        self.writeAttribute = writeAttribute
        self.digest = SHA256.hash(data: Data(text.utf8))
    }
}

struct AXEditLease<Handle: Equatable> {
    let review: EditReview
    let identity: AXEditorIdentity<Handle>
    let expires: ContinuousClock.Instant
    private(set) var approved = false

    func canWaitForLiteral(_ literal: String, current: AXEditorIdentity<Handle>?,
                           now: ContinuousClock.Instant = .now) -> Bool {
        let action = review.command
        let args = action.args
        return !approved && now < expires && current == identity && identity.focus == identity.field &&
            identity.selection?.length == 0 && review.valid && review.mode == .background &&
            review.targetApp == "com.apple.TextEdit" && review.editorRole == kAXTextAreaRole &&
            action.kind == "type" && action.referenceOwner == nil &&
            args.text?.utf8.elementsEqual(literal.utf8) == true &&
            args.keys == nil && args.target == nil && args.app == nil && args.position == nil &&
            args.button == nil && args.expect == nil && args.review == nil && args.save_stamp == nil &&
            !args.hasRepeat && !args.hasExtendedManipulation && args.everydayFields.allSatisfy { $0 == nil } &&
            [args.x, args.y, args.dx, args.dy, args.count, args.ms].allSatisfy { $0 == nil } &&
            WindowCaptureScope.allowsText(literal)
    }

    mutating func approve(_ request: EditReview, current: AXEditorIdentity<Handle>?,
                          now: ContinuousClock.Instant = .now) -> Bool {
        guard !approved, request == review, request.valid, now < expires, current == identity else { return false }
        approved = true
        return true
    }

    func permits(_ action: DesktopAction, mode: BrainExecutionMode, bundle: String,
                 current: AXEditorIdentity<Handle>?, now: ContinuousClock.Instant = .now) -> Bool {
        approved && current == identity && now < expires &&
            review.matches(action, mode: mode, bundle: bundle)
    }
}

/// A single empty sample may precede the initial selection/layout in TextEdit.
/// Only consecutive reads of the same focused, writable editor can settle.
struct AXBlankDraftProbe<Handle: Equatable> {
    private var previous: (UUID, AXElementSnapshot, Handle, Handle)?

    mutating func observe(_ observation: DesktopObservation?, window: Handle?, field: Handle?,
                          text: String?, selection: NSRange?, writable: Bool,
                          owns: (Handle, Handle, Int) -> Bool) -> Bool {
        guard let observation, observation.bundleID == "com.apple.TextEdit",
              observation.layer == nil, let editor = observation.focusedEditor,
              editor.role == kAXTextAreaRole, let window, let field, writable, text == "",
              selection == NSRange(location: 0, length: 0), owns(field, window, editor.ref) else {
            previous = nil
            return false
        }
        let sample = (observation.scopeID, editor, window, field)
        defer { previous = sample }
        return previous.map { $0 == sample } ?? false
    }
}
