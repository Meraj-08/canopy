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
        guard let source = entry.memorySource, entry.status != .running else { return nil }
        self.conversationID = conversationID
        entryID = entry.id
        updatedAt = entry.updatedAt
        status = HistoryStatus.effective(entry) == .uncertain ? .uncertain : entry.status
        verifiedStepCount = entry.steps.filter { $0.verification == .verified }.count
        let original = status == .completed ? Self.explicitFact(entry.goal) : nil
        if let correction = source.correction {
            guard original != nil else { return nil }
            fact = correction
            goal = "Remember that \(correction)"
        } else {
            fact = original
            goal = entry.goal
        }
    }

    private static let rememberPrefix = #"(?i)^(?:please\s+)?remember\b(?:\s+that\b|:)?\s*"#

    static func needsRedaction(_ goal: String) -> Bool {
        if RequestSecrets.blocks(goal) || PromptInjectionFilter().redactSecrets(goal).redactionCount > 0 {
            return true
        }
        // Apply the stricter label and injection checks to explicit requests
        // before writing even the original history title and goal.
        return goal.range(of: rememberPrefix, options: .regularExpression) != nil &&
            ScreenSecrets.area(goal, online: true) == nil
    }

    private static func explicitFact(_ goal: String) -> String? {
        guard let prefix = goal.range(of: rememberPrefix, options: .regularExpression),
              prefix.upperBound < goal.endIndex,
              goal[goal.index(before: prefix.upperBound)].isWhitespace else { return nil }
        let value = String(goal[prefix.upperBound...])
        guard value.utf8.count <= 256, !value.hasSuffix("?"),
              value.range(of: #"(?i)^(?:to|that|when|how|what|where|whether)\b"#,
                          options: .regularExpression) == nil else { return nil }
        return value
    }

    static func validCorrection(_ value: String) -> Bool {
        allows(value) && explicitFact("Remember that \(value)") == value
    }

    // Recheck disk contents before publishing history. Goals are immutable and
    // edits pass the same policy. Avoid rescanning every turn on each UI read.
    static func validateSources(in conversation: inout Conversation) {
        for index in conversation.entries.indices {
            let entry = conversation.entries[index]
            guard let source = entry.memorySource else { continue }
            if !allows(entry.goal) || source.correction.map(validCorrection) == false {
                conversation.entries[index].memorySource = nil
            }
        }
    }

    static func allows(_ text: String) -> Bool {
        guard (1...512).contains(text.utf8.count),
              text == text.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.contains(where: \.isNewline),
              !text.localizedCaseInsensitiveContains("[redacted"),
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !RequestSecrets.blocks(text), ScreenSecrets.area(text, online: true) != nil else { return false }
        // ScreenSecrets uses the stricter local validation policy here. No
        // text leaves the device. Exclude answers to approval prompts too.
        let excluded = #"\b(?:approv\w*|authori[sz]\w*|consent\w*|permission\w*|confirm\w*|resume|bypass|allow\w*|grant\w*|"# +
            #"(?:you|pip|canopy) (?:may|can|are free to)|without (?:ever )?asking|(?:never|do not|don['’]t) ask|"# +
            #"no need to ask|feel free to|i permit|yes|ok|okay|go ahead|do it)\b|[<>]|\b(?:sk-|gh[pousr]_|aiza)[a-z0-9_-]{8,}"#
        return PromptInjectionFilter().normalize(text).range(of: excluded, options: .regularExpression) == nil
    }
}
