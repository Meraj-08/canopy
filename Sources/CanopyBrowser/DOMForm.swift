import CanopyBrainClient
import Foundation

/// One visible form field, described without its contents. Labels and options
/// are untrusted page text that already passed the local filters.
public struct DOMFormField: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case text, multiline, checkbox, radio, choice
    }

    /// Why Canopy leaves this field to the user.
    public enum Gate: String, Codable, Sendable {
        /// Passwords, one-time codes, card details and similar.
        case credential
        /// The page text around it holds a secret or tries to give instructions.
        case unsafeText = "unsafe_text"
        /// Disabled or read-only.
        case locked
    }

    /// Valid only with the snapshot that listed it.
    public let id: Int
    public let kind: Kind
    public let label: String
    /// Heading of the fieldset or form, which tells repeated labels apart.
    public let group: String
    public let required: Bool
    /// The browser's own validation accepts the current state.
    public let valid: Bool
    public let filled: Bool
    /// Set for a checkbox or radio button only.
    public let checked: Bool?
    /// Set for a choice only.
    public let options: [String]
    public let selected: [String]
    public let gate: Gate?
}

/// The visible fields of one loaded page. Holds no typed contents and no URL
/// query, so it can be described to a planner under the usual sharing choice.
public struct DOMFormSnapshot: Codable, Sendable, Equatable {
    public let origin: String
    public let fields: [DOMFormField]
    /// A password, one-time code or card code is on the page. Nothing is filled.
    public let hasCredentials: Bool
    /// False if some fields could not be listed, such as those in a frame.
    public let complete: Bool

    let navigationID: UUID?
    let token: String
    let url: URL
    let raw: [DOMFormRaw.Field]
    /// Too large to rule out a credential field.
    let overflow: Bool

    private enum CodingKeys: String, CodingKey { case origin, fields, hasCredentials = "has_credentials", complete }

    init(origin: String, url: URL, token: String, navigationID: UUID, raw: DOMFormRaw) {
        self.origin = origin
        self.url = url
        self.navigationID = navigationID
        self.token = token
        self.raw = raw.fields
        overflow = raw.overflow
        fields = raw.fields.enumerated().map { DOMFormPolicy.field($1, id: $0 + 1) }
        hasCredentials = raw.credentials || fields.contains { $0.gate == .credential }
        complete = raw.complete
    }

    /// Decoded copies describe a page. They can never fill one.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        origin = try values.decode(String.self, forKey: .origin)
        fields = try values.decode([DOMFormField].self, forKey: .fields)
        hasCredentials = try values.decode(Bool.self, forKey: .hasCredentials)
        complete = try values.decode(Bool.self, forKey: .complete)
        navigationID = nil
        token = ""
        url = URL(fileURLWithPath: "/")
        raw = []
        overflow = true
    }
}

public struct DOMFormEntry: Sendable, Equatable {
    public enum Value: Sendable, Equatable {
        case text(String)
        case checked(Bool)
        /// The visible name of one option.
        case option(String)
    }

    public let field: Int
    public let value: Value

    public init(field: Int, value: Value) {
        self.field = field
        self.value = value
    }
}

/// Exactly what the user approves: the site and every literal value.
public struct DOMFormReview: Sendable, Equatable {
    public struct Change: Sendable, Equatable {
        public let label: String
        public let group: String
        public let value: DOMFormEntry.Value
        /// The field already holds something that this replaces.
        public let replaces: Bool
    }

    public let origin: String
    public let changes: [Change]
}

public enum DOMFormError: Error, LocalizedError, Sendable, Equatable {
    case unavailable, privateWindow, challenge, credentials, changed, declined, tooLarge
    case invalidEntry(Int)
    case gated(Int)
    /// The page would not hold this value. Nothing was written.
    case rejected(Int)
    /// Writing began and these fields do not show the approved value.
    case unverified([Int])
    /// Writing may have begun. Never repeat it automatically.
    case uncertain

    public var errorDescription: String? {
        switch self {
        case .unavailable: "Open an HTTPS page and let it finish loading first."
        case .privateWindow: "Canopy doesn’t read or fill private windows."
        case .challenge: "Complete the human check before continuing."
        case .credentials: "This page asks for a password, code or card. Fill it in yourself."
        case .changed: "The form changed. Read it again before filling."
        case .declined: "Nothing was filled."
        case .tooLarge: "This page has too many fields to check safely."
        case .invalidEntry: "That value doesn’t fit the field."
        case .gated: "That field is yours to fill in."
        case .rejected: "The page doesn’t accept that value. Nothing was filled."
        case .unverified: "Some fields don’t show the approved value. Check the form."
        case .uncertain: "Canopy couldn’t confirm the result. Check the form before repeating."
        }
    }
}

/// What the page script returns. Never leaves this module.
struct DOMFormRaw: Decodable, Equatable {
    struct Field: Decodable, Equatable {
        let kind: String
        let label: String
        let group: String
        /// Type, autocomplete, name, id, placeholder and title. For gating only.
        let hints: [String]
        let required: Bool
        let locked: Bool
        let valid: Bool
        let filled: Bool
        let checked: Bool?
        let options: [String]
        let selected: [String]
        let frame: [Double]

        /// The same field apart from what the user may type or where it sits.
        func matches(_ other: Self) -> Bool {
            kind == other.kind && label == other.label && group == other.group && hints == other.hints &&
                required == other.required && locked == other.locked && options == other.options &&
                filled == other.filled && checked == other.checked && selected == other.selected
        }
    }

    let url: String
    let title: String
    let challenge: Bool
    let credentials: Bool
    let overflow: Bool
    let complete: Bool
    /// Every field is the same page element as in the previous read.
    let same: Bool
    let fields: [Field]
}

enum DOMFormPolicy {
    static let fieldLimit = 200
    static let entryLimit = 32
    static let textLimit = 4_096

    private static let pageWords = ["password", "passcode", "passphrase", "one-time", "one time", "verification code",
                                    "card number", "cardnumber", "security code"]
    private static let pageTokens: Set<String> = ["otp", "cvv", "cvc", "csc", "mfa", "2fa", "totp"]

    /// Names in code join words, as in `userPassword`, `cc-csc` or `user_otp`.
    private static func spaced(_ text: String) -> String {
        PromptInjectionFilter().normalize(
            text.replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2", options: .regularExpression)
                .replacingOccurrences(of: "[_\\-./\\[\\]]+", with: " ", options: .regularExpression))
    }

    /// A sign-in, code or payment step. The whole page is left to the user.
    static func blocksPage(_ field: DOMFormRaw.Field) -> Bool {
        let text = ([field.label] + field.hints).map(spaced).joined(separator: " | ")
        let words = Set(text.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        return pageWords.contains { text.contains($0) } || !words.isDisjoint(with: pageTokens)
    }

    static func gate(_ field: DOMFormRaw.Field) -> DOMFormField.Gate? {
        let texts = [field.label, field.group] + field.hints
        if blocksPage(field) || texts.contains(where: { text in
            [text, spaced(text)].contains {
                AXTreeCrawler.isSecureField(role: "AXTextField", subrole: "", title: $0, descriptionText: "")
            }
        }) { return .credential }
        guard (texts + field.options + field.selected).allSatisfy(safe) else { return .unsafeText }
        return field.locked ? .locked : nil
    }

    static func field(_ raw: DOMFormRaw.Field, id: Int) -> DOMFormField {
        let gate = gate(raw)
        // A gated field keeps its name only when the name itself is harmless.
        let shown = gate != .unsafeText
        return DOMFormField(id: id, kind: .init(rawValue: raw.kind) ?? .text,
                            label: safe(raw.label) ? raw.label : "", group: safe(raw.group) ? raw.group : "",
                            required: raw.required, valid: raw.valid, filled: raw.filled, checked: raw.checked,
                            options: shown && gate != .credential ? raw.options : [],
                            selected: shown && gate != .credential ? raw.selected : [], gate: gate)
    }

    static func safe(_ text: String) -> Bool {
        let filter = PromptInjectionFilter()
        return !text.unicodeScalars.contains { $0.properties.generalCategory == .format || $0.properties.generalCategory == .control } &&
            text.utf8.count <= 8_192 && !filter.scanAndQuarantine(text, source: .webPage).detected &&
            filter.redactSecrets(text).redactionCount == 0
    }

    /// The value came from the user's request, never from the page.
    static func accepts(_ value: DOMFormEntry.Value, in field: DOMFormField) -> Bool {
        switch (value, field.kind) {
        case (.text(let text), .text), (.text(let text), .multiline):
            // An invisible character would make the approved value differ from the typed one.
            let hidden = text.unicodeScalars.contains { scalar in
                if scalar == "\n" || scalar == "\t" { return field.kind != .multiline }
                switch scalar.properties.generalCategory {
                case .control, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned: return true
                // Indic scripts and emoji need the joiners.
                case .format: return scalar.value != 0x200C && scalar.value != 0x200D
                default: return false
                }
            }
            return text.utf16.count <= textLimit && !hidden &&
                ScreenSecrets.area(text, online: true) == text
        case (.checked, .checkbox): return true
        // A radio button is cleared by choosing another one.
        case (.checked(let on), .radio): return on
        case (.option(let name), .choice): return field.options.filter { $0 == name }.count == 1
        default: return false
        }
    }
}
