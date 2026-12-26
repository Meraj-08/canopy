import CanopyBrainClient
import Foundation

/// Structured failures for the production isolated WebKit browser controller and planning adapter.
public enum BrowserControllerError: Error, LocalizedError, Sendable, Equatable {
    case busy
    case stopped
    case unauthorized
    case privateWindow
    case invalidRequest(String)
    case unsafeURL(String)
    case originMismatch(expected: String, actual: String)
    case unexpectedNavigation(expected: String, actual: String)
    case challenge
    case credentials
    case declined
    case stale(String)
    case absent(String)
    case ambiguous(String)
    case riskyControl(String)
    case gated(String)
    case rejected(String)
    case unverified(String)
    case uncertain(String)
    case unavailable(String)

    public var errorDescription: String? {
        switch self {
        case .busy:
            "A browser step is already running."
        case .stopped:
            "Browser control was stopped."
        case .unauthorized:
            "Browser control is no longer authorized for this session."
        case .privateWindow:
            "Canopy does not read or interact with private windows."
        case .invalidRequest(let detail):
            detail
        case .unsafeURL:
            "That address is not permitted for browser control."
        case .originMismatch(let expected, let actual):
            "Origin changed from \(expected) to \(actual). Clear the browser session to change sites."
        case .unexpectedNavigation(let expected, let actual):
            "Unexpected navigation from \(expected) to \(actual). Control handed back to you."
        case .challenge:
            "Complete the human verification check yourself before continuing."
        case .credentials:
            "This page contains a password, verification code, or payment field. Handle it yourself."
        case .declined:
            "Action was declined. Nothing changed."
        case .stale(let detail):
            detail
        case .absent(let detail):
            detail
        case .ambiguous(let detail):
            detail
        case .riskyControl(let label):
            "Refused consequential control “\(label)”. Perform submits, sends, deletes, payments, and sign-ins yourself."
        case .gated(let detail):
            detail
        case .rejected(let detail):
            detail
        case .unverified(let detail):
            detail
        case .uncertain(let detail):
            detail
        case .unavailable(let detail):
            detail
        }
    }
}

/// One visible interactive DOM control (non-form-value control such as a button, tab, switch, or disclosure).
public struct DOMControlElement: Codable, Sendable, Equatable {
    public enum Gate: String, Codable, Sendable {
        case risky
        case credential
        case unsafeText = "unsafe_text"
        case locked
    }

    public let id: Int
    public let role: String
    public let label: String
    public let group: String
    public let selected: Bool?
    public let expanded: Bool?
    public let pressed: Bool?
    public let gate: Gate?

    public init(
        id: Int,
        role: String,
        label: String,
        group: String,
        selected: Bool? = nil,
        expanded: Bool? = nil,
        pressed: Bool? = nil,
        gate: Gate? = nil
    ) {
        self.id = id
        self.role = role
        self.label = label
        self.group = group
        self.selected = selected
        self.expanded = expanded
        self.pressed = pressed
        self.gate = gate
    }
}

/// One visible hyperlink observed on the page. Destination URLs are never exposed if unsafe.
public struct DOMLinkElement: Codable, Sendable, Equatable {
    public enum Gate: String, Codable, Sendable {
        case unsafeURL = "unsafe_url"
        case crossOrigin = "cross_origin"
        case unsafeText = "unsafe_text"
    }

    public let id: Int
    public let label: String
    public let path: String?
    public let sameOrigin: Bool
    public let gate: Gate?

    public init(id: Int, label: String, path: String?, sameOrigin: Bool, gate: Gate? = nil) {
        self.id = id
        self.label = label
        self.path = path
        self.sameOrigin = sameOrigin
        self.gate = gate
    }
}

/// One visible status/live-region/summary excerpt from the DOM, always sanitized and marked untrusted.
public struct DOMReadbackItem: Codable, Sendable, Equatable {
    public let role: String
    public let label: String
    public let text: String
    public let untrusted: Bool

    public init(role: String, label: String, text: String, untrusted: Bool = true) {
        self.role = role
        self.label = label
        self.text = text
        self.untrusted = untrusted
    }
}

/// Planner-safe, secret-free observation of the current live WebKit DOM.
/// Never exports typed input values, URL queries, or unsanitized prompt injections.
public struct DOMPageObservation: Codable, Sendable, Equatable {
    public let origin: String
    public let path: String
    public let title: String
    public let revisionToken: String
    public let domVersion: Int
    public let complete: Bool
    public let hasCredentials: Bool
    public let hasChallenge: Bool
    public let canGoBack: Bool
    public let zoom: Double
    public let links: [DOMLinkElement]
    public let controls: [DOMControlElement]
    public let fields: [DOMFormField]
    public let sections: [String]
    public let liveRegions: [DOMReadbackItem]
    public let textSummary: String
    public let untrusted: Bool

    public init(
        origin: String,
        path: String,
        title: String,
        revisionToken: String,
        domVersion: Int,
        complete: Bool,
        hasCredentials: Bool,
        hasChallenge: Bool,
        canGoBack: Bool,
        zoom: Double,
        links: [DOMLinkElement],
        controls: [DOMControlElement],
        fields: [DOMFormField],
        sections: [String],
        liveRegions: [DOMReadbackItem],
        textSummary: String,
        untrusted: Bool = true
    ) {
        self.origin = origin
        self.path = path
        self.title = title
        self.revisionToken = revisionToken
        self.domVersion = domVersion
        self.complete = complete
        self.hasCredentials = hasCredentials
        self.hasChallenge = hasChallenge
        self.canGoBack = canGoBack
        self.zoom = zoom
        self.links = links
        self.controls = controls
        self.fields = fields
        self.sections = sections
        self.liveRegions = liveRegions
        self.textSummary = textSummary
        self.untrusted = untrusted
    }
}

/// Exactly what the user approves before any navigation or DOM mutation executes.
public struct BrowserActionReview: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case open
        case followLink = "follow_link"
        case search
        case goBack = "go_back"
        case clickControl = "click_control"
        case fillForm = "fill_form"
    }

    public let kind: Kind
    public let origin: String
    public let summary: String
    public let destinationURL: URL?
    public let controlLabel: String?
    public let controlGroup: String?
    public let literalQuery: String?
    public let formChanges: [DOMFormReview.Change]

    public init(
        kind: Kind,
        origin: String,
        summary: String,
        destinationURL: URL? = nil,
        controlLabel: String? = nil,
        controlGroup: String? = nil,
        literalQuery: String? = nil,
        formChanges: [DOMFormReview.Change] = []
    ) {
        self.kind = kind
        self.origin = origin
        self.summary = summary
        self.destinationURL = destinationURL
        self.controlLabel = controlLabel
        self.controlGroup = controlGroup
        self.literalQuery = literalQuery
        self.formChanges = formChanges
    }
}

/// Verified readback produced after a browser step settles.
public struct BrowserReadback: Codable, Sendable, Equatable {
    public let origin: String
    public let path: String
    public let title: String
    public let summary: String
    public let domChanged: Bool
    public let urlChanged: Bool
    public let liveRegions: [DOMReadbackItem]
    public let excerpt: String?
    public let untrusted: Bool

    public init(
        origin: String,
        path: String,
        title: String,
        summary: String,
        domChanged: Bool,
        urlChanged: Bool,
        liveRegions: [DOMReadbackItem] = [],
        excerpt: String? = nil,
        untrusted: Bool = true
    ) {
        self.origin = origin
        self.path = path
        self.title = title
        self.summary = summary
        self.domChanged = domChanged
        self.urlChanged = urlChanged
        self.liveRegions = liveRegions
        self.excerpt = excerpt
        self.untrusted = untrusted
    }
}

/// One typed, single-clause browser action accepted by the production planning adapter.
public enum BrowserPlannedAction: Codable, Sendable, Equatable {
    case open(URL)
    case followLink(String)
    case clickControl(label: String, group: String? = nil)
    case search(String)
    case readForm
    case fillField(label: String, value: String)
    case setCheckbox(label: String, checked: Bool)
    case chooseOption(label: String, option: String)
    case scrollTo(String)
    case goBack
    case zoom(Double)
    case readPage
    case readSection(String)
}

/// Compact history entry supplied to a planner across turns (never contains secrets or typed values).
public struct BrowserStepSummary: Codable, Sendable, Equatable {
    public let action: BrowserPlannedAction
    public let summary: String
    public let origin: String
    public let path: String
    public let domChanged: Bool
    public let urlChanged: Bool

    public init(
        action: BrowserPlannedAction,
        summary: String,
        origin: String,
        path: String,
        domChanged: Bool,
        urlChanged: Bool
    ) {
        self.action = action
        self.summary = summary
        self.origin = origin
        self.path = path
        self.domChanged = domChanged
        self.urlChanged = urlChanged
    }
}

/// Complete verified outcome of one executed browser step.
public struct BrowserStepResult: Sendable, Equatable {
    public let action: BrowserPlannedAction
    public let summary: String
    public let readback: BrowserReadback
    public let observation: DOMPageObservation

    public init(
        action: BrowserPlannedAction,
        summary: String,
        readback: BrowserReadback,
        observation: DOMPageObservation
    ) {
        self.action = action
        self.summary = summary
        self.readback = readback
        self.observation = observation
    }
}

/// Proposal emitted by a planner adapter for a single live DOM observation revision.
public enum BrowserPlanProposal: Sendable, Equatable {
    case action(BrowserPlannedAction, revisionToken: String)
    case complete(summary: String)
    case handoff(reason: String)
}

/// Small, pluggable planning interface. Implementations receive only sanitized, secret-free observations.
public protocol BrowserActionProposer: Sendable {
    func propose(
        goal: String,
        observation: DOMPageObservation,
        history: [BrowserStepSummary]
    ) async throws -> BrowserPlanProposal
}

/// Shared safety, origin, risky-control, and untrusted-text rules for `BrowserController`.
enum BrowserControlPolicy {
    static let riskyURLPattern = #"(?i)\b(delete|send|submit|buy|purchase|checkout|pay|payment|unsubscribe|logout|login|signin|signout|password|token|secret|approve|confirm|transfer|wire|publish)\b"#

    /// English, Hindi (Devanagari), and Hinglish risk words aligned with `protocol/risk-words-v1.json`.
    private static let riskyControlPhrases: [String] = [
        "submit", "send", "publish", "share", "forward", "post", "upload",
        "delete", "remove", "erase", "trash", "destroy", "wipe", "close account", "cancel subscription",
        "unsubscribe", "deactivate",
        "pay", "payment", "purchase", "buy", "checkout", "order now", "place order", "transfer",
        "subscribe", "donate", "confirm order", "approve", "authorize", "grant",
        "log in", "login", "sign in", "signin", "log out", "logout", "sign out", "signout",
        "password", "passcode", "otp", "cvv", "cvc", "pin", "upi",
        // Hindi (Devanagari)
        "भेजें", "भेजो", "संदेश", "साझा", "सेंड", "सेण्ड", "फ़ॉरवर्ड", "प्रकाशित", "अपलोड",
        "हटाएं", "हटाएँ", "मिटाओ", "डिलीट", "डिलिट", "उड़ा दो", "रद करो",
        "भुगतान", "भुक्तान", "ख़रीदें", "खरीदें", "पैसे", "पेमेंट", "यूपीआई", "रुपये",
        "पासवर्ड", "ओटीपी", "पासकोड", "सीवीवी", "सीक्रेट",
        // Hinglish
        "bhejo", "bhej", "bhejiye", "sajha", "saajha", "prakashit",
        "hatao", "mita", "dilit", "khatam karo", "saaf karo",
        "paise", "bhugtan", "bhugtaan", "kharido", "khareedo", "paytm", "gpay",
        "gupt kunji", "aadhaar"
    ]

    private static let riskyWordTokens: Set<String> = [
        "submit", "send", "publish", "share", "forward", "upload",
        "delete", "remove", "erase", "trash", "destroy", "wipe", "unsubscribe",
        "pay", "payment", "purchase", "buy", "checkout", "transfer", "subscribe", "donate",
        "approve", "authorize", "confirm", "login", "signin", "logout", "signout",
        "password", "passcode", "passwd", "pasword", "pwd", "otp", "cvv", "cvc", "upi",
        "bhejo", "bhejiye", "hatao", "kharido", "khareedo", "bhugtan", "bhugtaan"
    ]

    static func originString(of url: URL, fixtureOrigin: URL?, allowFragment: Bool = false) -> String? {
        guard permits(url, fixtureOrigin: fixtureOrigin, allowFragment: allowFragment),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased() else { return nil }
        if let port = url.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.scheme?.lowercased() == rhs.scheme?.lowercased()
            && lhs.host?.lowercased() == rhs.host?.lowercased()
            && lhs.port == rhs.port
    }

    static func isValidFixtureOrigin(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "http"
            && url.host == "127.0.0.1"
            && url.port != nil
            && url.user == nil
            && url.password == nil
    }

    static func permits(_ url: URL, fixtureOrigin: URL?, allowFragment: Bool = false) -> Bool {
        guard url.user == nil, url.password == nil,
              allowFragment || url.fragment == nil,
              !WebTarget.humanCheck(url, title: nil),
              let decoded = url.absoluteString.removingPercentEncoding,
              !decoded.contains("%"),
              DOMFormPolicy.safe(decoded),
              !RequestSecrets.blocks(decoded),
              decoded.range(of: riskyURLPattern, options: .regularExpression) == nil else {
            return false
        }
        if let fixtureOrigin {
            return isValidFixtureOrigin(fixtureOrigin) && sameOrigin(url, fixtureOrigin)
        }
        return WebTarget.permitted(url)
    }

    static func normalizeForRisk(_ text: String) -> String {
        let spaced = text
            .replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2", options: .regularExpression)
            .replacingOccurrences(of: "[_\\-./\\[\\]]+", with: " ", options: .regularExpression)
        return PromptInjectionFilter().normalize(spaced)
    }

    static func isRiskyControl(label: String, hints: [String], isSubmit: Bool) -> Bool {
        if isSubmit { return true }
        let combined = ([label] + hints).map(normalizeForRisk).joined(separator: " | ")
        guard !combined.isEmpty else { return false }
        let tokens = Set(combined.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        if !tokens.isDisjoint(with: riskyWordTokens) { return true }
        return riskyControlPhrases.contains { phrase in
            let norm = normalizeForRisk(phrase)
            guard !norm.isEmpty else { return false }
            if norm.contains(" ") || norm.unicodeScalars.contains(where: { !$0.isASCII }) {
                return combined.contains(norm)
            }
            return tokens.contains(norm)
        }
    }

    static func isCredentialText(_ texts: [String]) -> Bool {
        let dummy = DOMFormRaw.Field(
            kind: "text",
            label: texts.first ?? "",
            group: "",
            hints: Array(texts.dropFirst()),
            required: false,
            locked: false,
            valid: true,
            filled: false,
            checked: nil,
            options: [],
            selected: [],
            frame: []
        )
        return DOMFormPolicy.gate(dummy) == .credential
    }

    /// Sanitizes untrusted page text for readback and planner observations.
    /// Redacts secrets, strips hidden/bidi/control characters, and quarantines injection payloads.
    static func sanitizeUntrustedExcerpt(_ raw: String, limit: Int = 1500) -> String {
        let filter = PromptInjectionFilter()
        let result = filter.sanitizeUntrusted(raw, source: .webPage)
        let cleaned = result.sanitizedText
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count <= limit { return cleaned }
        return String(cleaned.prefix(limit))
    }

    static func safeUserText(_ text: String, maxLength: Int = 4096) -> Bool {
        guard text.utf16.count <= maxLength,
              text.rangeOfCharacter(from: .newlines) == nil,
              !RequestSecrets.blocks(text),
              ScreenSecrets.area(text, online: true) == text,
              DOMFormPolicy.safe(text) else { return false }
        return true
    }
}
