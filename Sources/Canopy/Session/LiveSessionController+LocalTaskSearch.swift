import CanopyBrainClient
import Foundation

extension LiveSessionController {
    func routeLocalTaskSearch(_ text: String, mode: BrainExecutionMode, typed: Bool) -> Bool? {
        guard let topic = LocalTaskRetrieval.topic(in: text) else { return nil }
        defer { leavePlanOnly() }
        guard !conversations.isPrivate else {
            showLocalMemoryReply("Saved history is unavailable in Private mode.")
            return true
        }
        guard let records = conversations.selectedMemorySnapshot else {
            showLocalMemoryReply("I couldn’t check saved history. Reload History and try again.")
            return true
        }
        let matches = LocalTaskRetrieval.rank(topic, in: records, limit: 3)
        guard !matches.isEmpty else {
            showLocalMemoryReply("I found no matching saved requests in this conversation.")
            return true
        }
        // A saved request alone doesn't establish that any step succeeded.
        let lines = matches.map { "• “\($0.goal)”" }
        let sources = AnswerProvenance(records: matches.map {
            .init(conversationID: $0.conversationID, entryID: $0.entryID, date: $0.updatedAt)
        })
        showLocalMemoryReply("Saved requests in this conversation\n" + lines.joined(separator: "\n"), sources: sources)
        return true
    }
}

extension LocalTaskRetrieval {
    /// Only explicit historical topics. A matched prefix stays local even if the
    /// topic is empty or includes another instruction.
    static func topic(in text: String) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .replacing(#/^(?i:(?:hey )?(?:pip|canopy)[, ]+)/#, with: "")
            .replacing(#/^(?i:please )/#, with: "")
        let search = #/^(?i:search (?:my )?(?:history|(?:(?:past|previous) )?tasks?) for)\b/#
        let find = #/^(?i:(?:find|show)(?: me)? (?:(?:my|the|that) )?(?:(?:past|previous|prior|earlier) )?tasks? (?:about|related to))\b/#
        let question = #/^(?i:what did (?:we|i|you|pip) do about)\b/#
        for prefix in [search, find, question] {
            if let match = words.prefixMatch(of: prefix) {
                return words[match.range.upperBound...].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }
}
