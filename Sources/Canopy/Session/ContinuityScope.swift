import Foundation

/// One local reference, usable only while the original observation is still the
/// controller's last one. Only Intent can cross the session boundary.
struct ContinuityScope {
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
                 "summarize this page", "summarize this document": self = .summarize
            case "explain this", "explain this window", "what can i do here": self = .explain
            case "where is search", "where is the search field", "show me search": self = .search
            case "where are settings", "where are the settings", "where is settings": self = .settings
            case "where is save", "where is the save button": self = .save
            case "where is export", "where is the export button": self = .export
            case "where are the failed pull request notifications", "where are the failed pr emails",
                 "find failed pr emails", "find failed pr notifications": self = .failures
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
        guard input.utf8.count <= 128, input.utf8.allSatisfy({ (32...126).contains($0) }) else { return "" }
        var text = input.lowercased().split(separator: " ").joined(separator: " ")
        if let last = text.last, ".?!".contains(last) { text.removeLast() }
        return text
    }

    static func requested(_ text: String) -> Bool {
        switch words(text) {
        case "do the same here", "same here", "continue here", "do the same in this window",
             "do the same in this app", "what about here": true
        default: false
        }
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
