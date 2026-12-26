import Foundation

/// One warm hosted view of the window Pip works in, and answers while it acts.
/// It only shows words and advises. It never proposes, approves or sends an action.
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
    public static func isQuestion(_ text: String) -> Bool {
        let clean = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .replacing(#/^(?:(?:hey|ok|okay) )?(?:pip|canopy)[,.:! ]+/#, with: "")
        guard !clean.isEmpty, text.unicodeScalars.count <= maxQuestion else { return false }
        let action = #/\b(?:open|type|write|click|press|go to|switch|select|scroll|close|save|use|make|move|put|add|delete|remove|send|change|set|draw|replace|undo|start|stop|launch|kholo|karo|likho|kar do|likh do|khol do)\b|खोलो|करो|लिखो|कर दो|खोल दो|लिख दो/#
        // A question followed by an instruction is an instruction.
        let parts = clean.split(omittingEmptySubsequences: true, whereSeparator: { "?？.!।;".contains($0) })
        if parts.dropFirst().contains(where: { $0.contains(action) }) { return false }
        if clean.contains(#/\bthen (?:please )?(?:open|type|write|click|press|go|switch|select|scroll|close|save|use|make|move|put|add|delete|remove|send|change|set|draw|replace)\b/#) { return false }
        // "Can you…" asks for work unless it asks for words. "What about blue?" suggests a change.
        if clean.contains(#/^(?:can|could|would|will) (?:you|we|pip)\b/#) {
            return clean.contains(#/^(?:can|could|would|will) (?:you|we|pip) (?:please )?(?:see|tell me|explain|describe)\b/#)
        }
        if clean.contains(#/^(?:please|how about|what about|what if|why not|why don['’]?t (?:you|we))\b/#) { return false }
        if clean.contains(#/^(?:what|what['’]s|whats|why|how|where|where['’]s|which|who|who['’]s|is|are|am|was|were|did|does|has|do you|do i|have you|should i|kya|kyu|kyun|kyon|kaise|kahan|kaun|kitna|kitne|kitni|kab)\b/#) { return true }
        if clean.contains(#/^(?:क्या|क्यों|कैसे|कहाँ|कहां|कौन|कितना|कितने|कितनी|कब)(?: |[?？]|$)/#) { return true }
        return (clean.hasSuffix("?") || clean.hasSuffix("？")) && !clean.contains(action)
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
