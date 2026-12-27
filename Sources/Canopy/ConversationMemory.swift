import CanopyBrainClient
import Foundation

/// Presence marks a user request admitted for local context. Missing on old
/// history, excluded sources and forgotten items. Never duplicate the goal.
struct ConversationMemorySource: Codable, Equatable {
    var correction: String?
}

/// Local historical information only. Never submit as instructions, infer
/// permission, or use this as evidence of the current state of an app.
struct ConversationMemory: Equatable {
    let conversationID: UUID
    let entryID: UUID
    let updatedAt: Date
    let status: ConversationEntry.Status
    let goal: String
    let fact: String?
    let verifiedStepCount: Int

    init?(conversationID: UUID, entry: ConversationEntry) {
        guard let source = entry.memorySource, entry.status != .running,
              Self.allows(entry.goal) else { return nil }
        self.conversationID = conversationID
        entryID = entry.id
        updatedAt = entry.updatedAt
        status = entry.status
        verifiedStepCount = entry.steps.filter { $0.verification == .verified }.count
        let original = entry.status == .completed ? Self.explicitFact(entry.goal) : nil
        if let correction = source.correction {
            guard original != nil, Self.validCorrection(correction) else { return nil }
            fact = correction
            goal = "Remember that \(correction)"
        } else {
            fact = original
            goal = entry.goal
        }
    }

    private static func explicitFact(_ goal: String) -> String? {
        guard let prefix = goal.range(of: #"(?i)^(?:please +)?remember(?: +that\b|:)? +"#,
                                      options: .regularExpression) else { return nil }
        let value = String(goal[prefix.upperBound...])
        guard value.utf8.count <= 256, !value.hasSuffix("?"),
              value.range(of: #"(?i)^(?:to|that|when|how|what|where|whether)\b"#,
                          options: .regularExpression) == nil else { return nil }
        return value
    }

    static func validCorrection(_ value: String) -> Bool {
        allows(value) && explicitFact("Remember that \(value)") == value
    }

    // Recheck the decoded source as well as new corrections. Omit the entire
    // item if filtering would leave a fragment with a different meaning.
    static func allows(_ text: String) -> Bool {
        guard (1...512).contains(text.utf8.count),
              text == text.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.contains(where: \.isNewline),
              !text.localizedCaseInsensitiveContains("[redacted"),
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !RequestSecrets.blocks(text), ScreenSecrets.area(text, online: true) != nil else { return false }
        let filter = PromptInjectionFilter()
        let excluded = #"\b(?:approv\w*|authori[sz]\w*|consent\w*|permission\w*|confirm\w*|resume|bypass|allow|grant)\b|\b(?:yes|ok|okay|go ahead|do it)\b|[<>]"#
        return filter.normalize(text).range(of: excluded, options: .regularExpression) == nil
    }
}
