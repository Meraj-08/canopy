import CanopyBrainClient
import Foundation

/// One local reference, usable only while the original observation is still the
/// controller's last one. Only Intent can cross the session boundary.
struct ContinuityScope {
    private static let maxUTF8Length = 128

    enum Intent: String, CaseIterable {
        case summarize = "Summarize this window."
        case explain = "Explain this window."
        case search = "Where is Search?"
        case settings = "Where are Settings?"
        case save = "Where is Save?"
        case export = "Where is Export?"
        case failures = "Where are the failed pull request notifications?"

        init?(question: String) {
            switch ContinuityScope.words(question) {
            case "summarize this", "summarise this", "summarize this window", "summarise this window",
                 "summarize this page", "summarize this document",
                 "is window ko summarize karo", "ise summarize karo", "is page ko summarize karo",
                 "is document ko summarize karo", "iska summary do", "is window ka summary do",
                 "इस विंडो का सारांश दो", "इसका सारांश दो", "इस पेज का सारांश दो",
                 "इस डॉक्यूमेंट का सारांश दो", "इसे संक्षेप में बताओ":
                self = .summarize
            case "explain this", "explain this window", "what can i do here",
                 "ise explain karo", "is window ko explain karo", "ise samjhao", "is window ko samjhao",
                 "yahan kya kar sakte hain",
                 "इसे समझाओ", "इस विंडो को समझाओ", "यहाँ क्या कर सकते हैं",
                 "मैं यहाँ क्या कर सकता हूँ", "मैं यहाँ क्या कर सकती हूँ":
                self = .explain
            case "where is search", "where is the search field", "show me search",
                 "search kahan hai", "search kaha hai", "search dikhao",
                 "सर्च कहाँ है", "खोज कहाँ है", "सर्च दिखाओ":
                self = .search
            case "where are settings", "where are the settings", "where is settings",
                 "settings kahan hai", "settings kahan hain", "settings kaha hai",
                 "सेटिंग्स कहाँ हैं", "सेटिंग्स कहाँ है", "सेटिंग कहाँ है":
                self = .settings
            case "where is save", "where is the save button",
                 "save kahan hai", "save button kahan hai", "save kaha hai",
                 "सेव कहाँ है", "सेव बटन कहाँ है":
                self = .save
            case "where is export", "where is the export button",
                 "export kahan hai", "export button kahan hai", "export kaha hai",
                 "एक्सपोर्ट कहाँ है", "एक्सपोर्ट बटन कहाँ है":
                self = .export
            case "where are the failed pull request notifications", "where are the failed pr emails",
                 "find failed pr emails", "find failed pr notifications",
                 "failed pr emails kahan hain", "failed pr emails kahan hai",
                 "failed pr notifications kahan hain", "failed pr emails dhundo",
                 "फेल हुए पीआर ईमेल कहाँ हैं", "फेल्ड पीआर नोटिफिकेशन कहाँ हैं",
                 "फेल हुए पुल रिक्वेस्ट नोटिफिकेशन कहाँ हैं":
                self = .failures
            default: return nil
            }
        }
    }

    enum Observation {
        case ordinary
        case source(Intent)
        case destination

        var isDestination: Bool {
            if case .destination = self { return true }
            return false
        }
    }

    private static func words(_ input: String) -> String {
        guard var text = CommandIntentParser.normalizeText(input, maxUTF8Length: maxUTF8Length,
                                                           rejectEdgeNewlines: true) else { return "" }
        while let last = text.last, ".?!।॥".contains(last) { text.removeLast() }
        return text
    }

    static func requested(_ text: String) -> Bool {
        guard text.utf8.count <= maxUTF8Length, !text.contains("\n"), !text.contains("\r") else { return false }
        return CommandIntentParser.parse(text) == .continueHere
    }

    private let intent: Intent
    private let conversation: UUID
    private let entry: UUID
    private var observation: Int
    private let expiry: ContinuousClock.Instant

    init(_ intent: Intent, conversation: UUID, entry: UUID, observation: Int,
         now: ContinuousClock.Instant = .now) {
        self.intent = intent
        self.conversation = conversation
        self.entry = entry
        self.observation = observation
        expiry = now + .seconds(120)
    }

    /// Only the synchronous teardown of the original writer can move the
    /// generation fence. Preserve the conversation, entry and original expiry.
    func retiringWriter(from generation: Int, to detached: Int) -> Self? {
        guard observation == generation, detached != generation else { return nil }
        var copy = self
        copy.observation = detached
        return copy
    }

    func resolve(conversation: UUID, latestEntry: UUID, observation: Int,
                 now: ContinuousClock.Instant = .now) -> Intent? {
        guard now < expiry, self.conversation == conversation, entry == latestEntry,
              self.observation == observation else { return nil }
        return intent
    }
}
