import Foundation

/// Evidence for the last answer in this conversation, held only for this session.
/// Carries no recalled text, screen contents, credentials or action authority.
struct AnswerProvenance: Equatable {
    struct Record: Equatable {
        let conversationID: UUID
        let entryID: UUID
        let date: Date
    }

    struct AppNotesUse: Equatable {
        let revision: UUID
        let includedAt: Date
    }

    var records: [Record] = []
    var verifiedAt: Date?
    var appNotes: AppNotesUse?

    static func isQuestion(_ text: String) -> Bool {
        let clean = text.lowercased().replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\h+"#, with: " ", options: .regularExpression)
        return clean.range(
            of: #"^(?:(?:hey )?(?:pip|canopy),? +)?(?:how do you know(?: (?:that|this|it))?|what (?:is|was) your source|(?:what's|whats) your source|where did (?:that|this|it) come from|what did you base (?:that|this|it) on)[?？.]?\z"#,
            options: .regularExpression
        ) != nil
    }

    var explanation: String {
        var lines: [String] = []
        if !records.isEmpty {
            let count = records.count == 1 ? "a saved task record" : "\(records.count) saved task records"
            let days = Set(records.map { Calendar.current.startOfDay(for: $0.date) }).sorted()
            let dates = days.map { $0.formatted(date: .abbreviated, time: .omitted) }
            lines.append("I used \(count) dated \(dates.formatted(.list(type: .and))) from local history.")
        }
        if let appNotes {
            let when = appNotes.includedAt.formatted(date: .abbreviated, time: .omitted)
            lines.append("The request included your saved app notes on \(when).")
        }
        if let verifiedAt {
            let when = verifiedAt.formatted(date: .abbreviated, time: .shortened)
            lines.append("I verified a result in the app on this Mac at \(when).")
        } else if !records.isEmpty {
            lines.append("The answer reflects what was saved at the time.")
        }
        return lines.isEmpty ? "I can’t verify what the last answer was based on." : lines.joined(separator: " ")
    }
}
