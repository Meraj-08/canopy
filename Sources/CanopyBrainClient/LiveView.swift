import Foundation

/// One warm hosted view of the window Pip works in, and answers while it acts.
/// It may suggest steps in general Drive. Approval and execution stay with the app.
public enum LiveView {
    public static let capability = "realtime.live.v1"
    public static let provider = "openai-realtime:gpt-realtime-2.1"
    /// In code points, as the helper counts them.
    static let maxQuestion = 2_000
    static let maxReply = 4_000

    /// Live view extends the user's own OpenAI API model. It never adds a second company.
    public static func supports(providers: [String]) -> Bool {
        guard let first = providers.first, let model = PlannerModelSelection(providerSpec: first) else { return false }
        return model.routeID == "openai"
    }

    static func negotiated(requested: Bool, capabilities: [String], provider: String?) throws -> Bool {
        guard capabilities.contains(capability) else { return false }
        guard requested, provider == Self.provider else {
            throw BrainProtocolError.invalidEnvelope("The helper enabled an unrequested live view.")
        }
        return true
    }

    /// Whether words typed during a task ask about it. Anything that could be a new instruction is not a question.
    /// A missed question only pauses the task. A missed instruction would be ignored.
    public static func isQuestion(_ text: String) -> Bool {
        let clean = text.lowercased().replacing("’", with: "'").replacing(#/\s*\n\s*/#, with: "; ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .replacing(#/\b(?:do not|dont)\b/#, with: "don't")
            .replacing(#/^(?:(?:hey|ok|okay)[, ]+)?(?:pip|canopy)[,.:! ]+/#, with: "")
        guard !clean.isEmpty, text.unicodeScalars.count <= maxQuestion, !hasFollowUpInstruction(clean) else { return false }
        // "Can you…" asks for work unless it asks for words. "What about blue?" suggests a change.
        if clean.contains(#/^(?:can|could|would|will) (?:you|we|pip)\b/#) {
            return clean.contains(#/^(?:can|could|would|will) (?:you|we|pip) (?:please )?(?:see|tell me|explain|describe)\b/#)
        }
        if clean.contains(#/^(?:please|how about|what about|what if|why not|why don't (?:you|we))\b/#) { return false }
        if clean.contains(#/^(?:what|what's|whats|why|how|where|where's|which|who|who's|is|are|am|was|were|did|does|has|do you|do i|have you|should i|kya|kyu|kyun|kyon|kaise|kahan|kaun|kitna|kitne|kitni|kab)\b/#) { return true }
        if clean.contains(#/^(?:क्या|क्यों|कैसे|कहाँ|कहां|कौन|कितना|कितने|कितनी|कब)(?: |[?？]|$)/#) { return true }
        return (clean.hasSuffix("?") || clean.hasSuffix("？")) && !names(action, in: clean)
    }

    private static let hindi = #"(?:\b(?:kholo|karo|likho|bhejo|hatao|kar do|likh do|khol do)\b|खोलो|करो|लिखो|भेजो|हटाओ|कर दो|खोल दो|लिख दो)"#
    private static let action = #"(?:\b(?:open|type|write|click|press|go to|switch|select|scroll|close|save|use|make|move|put|add|delete|remove|send|change|set|draw|replace|undo|start|stop|launch)\b|"# + hindi + ")"
    private static let hindiProhibition = #"(?:\bmat (?:kholo|karo|likho|bhejo|hatao|kholna|karna|likhna|bhejna|hatana)\b|\b(?:kholna|karna|likhna|bhejna|hatana) mat\b|मत (?:खोल|कर|लिख|भेज|हटा)|(?:खोलना|करना|लिखना|भेजना|हटाना) मत)"#
    /// The start of a follow-up instruction. The second group is too common inside a question to look for anywhere else.
    private static let instruction = #"(?:(?:and|but|so|or|then|also|now|just|instead|please|ok|okay|pip|canopy|aur|phir|और|फिर)[ ,]+)*(?:"# + action
        + #"|\b(?:go|try|run|do(?! (?:you|i|we|they)\b)|don't(?! (?:you|i|we|they)\b)|never|wait|hold|leave|avoid|let's|create|copy|paste|cut|rename|export|import|insert|play|pause|resume|skip|continue|find|search|turn|increase|decrease|resize|rotate|crop|drag|drop|fill|enter|submit|share|download|upload|install|quit|cancel|keep|show|give|tell)\b)"#

    private static func names(_ pattern: String, in text: some StringProtocol) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    /// "Is it done, please open Safari" asks and then instructs. "How do I open this myself?" only asks.
    private static func hasFollowUpInstruction(_ clean: String) -> Bool {
        let sentences = clean.replacing(". ", with: "; ").split(whereSeparator: { "?？!।;".contains($0) })
        // A new sentence with any action in it is an instruction.
        if sentences.dropFirst().contains(where: { names(action, in: $0) || names("^ ?" + instruction, in: $0) }) { return true }
        return sentences.contains { sentence in
            let later = sentence.split(whereSeparator: { ",，、:–—".contains($0) }).dropFirst()
            // English puts the action first, Hindi last.
            if later.contains(where: { names("^ ?" + instruction, in: $0) || names(hindi + " ?$", in: $0) }) { return true }
            if names(#"(?:\b(?:please|then|phir)|फिर) "# + instruction, in: sentence) { return true }
            // An earlier action never excuses "but don't send it", "and now close it" or a Hindi imperative.
            if names(#"\bdon't (?:yet |ever )?"# + instruction, in: sentence) || names(hindiProhibition, in: sentence) { return true }
            if names(#"(?:\b(?:but|so|lekin|magar)|लेकिन|मगर|\b(?:and|aur) (?:now|just|instead)) "# + instruction, in: sentence)
                || names(#"\b(?:and|but|so) (?:don't|never)\b(?! (?:you|i|we|they)\b)"#, in: sentence)
                || names(#"(?:\b(?:aur|lekin|magar)|और|लेकिन|मगर) (?:.* )?"# + hindi + " ?$", in: sentence) { return true }
            // "Is it done and open Safari". But "Did you open Notes and type it?" already asks about an action.
            guard let joined = sentence.range(of: #"(?:\b(?:and|aur)|और) "# + instruction, options: .regularExpression)
            else { return false }
            return !names(action, in: sentence[..<joined.lowerBound])
        }
    }
}

/// Words about the running task. `text` holds everything so far, not only the newest part.
public struct LiveReply: Equatable, Sendable {
    public enum Status: String, Sendable {
        case answered, stopped, unavailable, refused, superseded, idle, ended
    }

    /// Nil when the helper refused the question before giving it a place.
    public let id: String?
    public let text: String
    /// Nil while more words may follow.
    public let status: Status?

    public init(id: String?, text: String, status: Status?) {
        self.id = id
        self.text = text
        self.status = status
    }

    init?(wire data: [String: Any]) {
        guard let id = data["id"] as? String, (1...64).contains(id.unicodeScalars.count),
              let text = data["text"] as? String, text.unicodeScalars.count <= LiveView.maxReply,
              let final = data["final"] as? Bool else { return nil }
        if final {
            guard let status = (data["status"] as? String).flatMap(Status.init(rawValue:)) else { return nil }
            self.init(id: id, text: text, status: status)
        } else {
            guard data["status"] == nil else { return nil }
            self.init(id: id, text: text, status: nil)
        }
    }
}

/// Whether the hosted view is in use. Timings are medians in milliseconds and hold no content.
public struct LiveViewReport: Equatable, Sendable {
    public enum State: String, Sendable { case live, fallback, off }

    public let state: State
    public let firstTextMs: Double?
    public let replyMs: Double?
    public let connectMs: Double?

    init?(wire data: [String: Any]) {
        guard let state = (data["state"] as? String).flatMap(State.init(rawValue:)),
              data["provider"] as? String == LiveView.provider else { return nil }
        self.state = state
        func time(_ key: String) -> Double? {
            (data[key] as? NSNumber).map(\.doubleValue).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        }
        firstTextMs = time("first_text_ms")
        replyMs = time("reply_ms")
        connectMs = time("connect_ms")
    }
}

/// The last question asked during a task and what Pip has said so far.
public struct LiveAnswer: Equatable, Sendable {
    public let id: String
    public let question: String
    public var text = ""
    public var finished = false

    public init(id: String, question: String) {
        self.id = id
        self.question = question
    }
}
