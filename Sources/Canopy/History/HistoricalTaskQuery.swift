import CanopyBrainClient
import Foundation

/// A day is resolved once, including its time zone. A refinement after midnight
/// searches the original interval against the current store, never cached rows.
struct HistoricalTaskQuery {
    struct Day {
        let interval: DateInterval
        let calendar: Calendar
    }

    struct Match {
        let conversationID: UUID
        let entryID: UUID
        let createdAt: Date
        let appName: String?
        let goal: String?
        let outcome: HistoryStatus
    }

    struct Answer {
        let message: String
        let matches: [Match]
    }

    private let dateWords: String?
    private let app: String?

    init?(_ text: String) {
        guard text.utf8.count <= 512, !text.contains(where: \.isNewline) else { return nil }
        let words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: "?.!？"))
            .replacing(#/^(?i:(?:hey )?(?:pip|canopy)[, ]+)/#, with: "")
        if let refinement = words.wholeMatch(of: #/(?i:specifically(?:,? what did (?:we|i|you|pip) do)?|only|just|what about),? in (.+)/#) {
            dateWords = nil
            app = String(refinement.1)
        } else {
            guard let question = words.wholeMatch(of: #/(?i:what did (?:we|i|you|pip) (?:do|work on)|(?:show|list)(?: me)? (?:my |our )?(?:tasks|activity)(?: from| for)?) (.+)/#)
            else { return nil }
            let scope = String(question.1)
            let date = #/\b(?i:(?:on )?(?:today|yesterday|last night|(?:the )?day before yesterday|(?:last )?(?:sunday|monday|tuesday|wednesday|thursday|friday|saturday)|[0-9]{4}-[0-9]{2}-[0-9]{2}))\b/#
            guard let found = scope.firstMatch(of: date),
                  found.range.lowerBound == scope.startIndex || found.range.upperBound == scope.endIndex
            else { return nil }
            dateWords = String(found.0).lowercased().replacing(#/^on /#, with: "")
            let remainder = scope.replacingCharacters(in: found.range, with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: ", "))
            if remainder.isEmpty {
                app = nil
            } else {
                guard let target = remainder.wholeMatch(of: #/(?i:in|using) (.+)/#) else { return nil }
                app = String(target.1)
            }
        }
        if let app {
            guard app.count <= 80, app.wholeMatch(of: #/[\p{L}\p{N}][\p{L}\p{N} ._-]*/#) != nil,
                  !app.contains(#/(?i:\b(?:and|then|or)\b)/#) else { return nil }
        }
    }

    func day(now: Date, calendar: Calendar, previous: Day? = nil) -> Day? {
        guard let dateWords else { return previous }
        let date: Date?
        if dateWords.contains("-") {
            let values = dateWords.split(separator: "-").compactMap { Int($0) }
            var gregorian = Calendar(identifier: .gregorian)
            gregorian.timeZone = calendar.timeZone
            let components = DateComponents(year: values[0], month: values[1], day: values[2])
            guard components.isValidDate(in: gregorian) else { return nil }
            date = gregorian.date(from: components)
        } else {
            let offset: Int
            switch dateWords {
            case "today": offset = 0
            case "yesterday", "last night": offset = 1
            case "day before yesterday", "the day before yesterday": offset = 2
            default:
                let names = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
                guard let weekday = names.firstIndex(of: dateWords.replacing(#/^last /#, with: "")) else { return nil }
                let days = (calendar.component(.weekday, from: now) - 1 - weekday + 7) % 7
                offset = days == 0 && dateWords.hasPrefix("last ") ? 7 : days
            }
            date = calendar.date(byAdding: .day, value: -offset, to: now)
        }
        guard let date, let interval = calendar.dateInterval(of: .day, for: date) else { return nil }
        if dateWords == "last night" {
            guard let evening = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: date),
                  evening < interval.end else { return nil }
            return Day(interval: DateInterval(start: evening, end: interval.end), calendar: calendar)
        }
        return Day(interval: interval, calendar: calendar)
    }

    /// Only saved entry metadata and a screened user request can appear in the
    /// reply. No conversation titles, model replies, screenshots or step text.
    @MainActor
    func answer(for day: Day, in store: ConversationStore) -> Answer? {
        guard !store.isPrivate, store.ownsHistory, store.failure == nil, !store.unsavedFinish,
              store.loadState == .readable || store.loadState == .empty,
              (try? store.taskRevision()) != nil else { return nil }
        let requested = app.map(Self.appName)
        var candidates: [(UUID, ConversationEntry)] = []
        for conversation in store.conversations {
            for entry in conversation.entries {
                guard entry.status != .running, !entry.mode.isEmpty,
                      entry.createdAt >= day.interval.start, entry.createdAt < day.interval.end else { continue }
                if let requested {
                    guard let target = entry.target,
                          Self.appName(target).caseInsensitiveCompare(requested) == .orderedSame else { continue }
                }
                candidates.append((conversation.id, entry))
            }
        }
        candidates.sort { $0.1.createdAt > $1.1.createdAt }
        let matches = candidates.prefix(5).map { conversationID, entry in
            Match(conversationID: conversationID, entryID: entry.id, createdAt: entry.createdAt,
                  appName: entry.target.flatMap { Self.safeLine(Self.appName($0)) },
                  goal: Self.safeLine(entry.goal), outcome: HistoryStatus.effective(entry))
        }
        let formatter = DateFormatter()
        formatter.calendar = day.calendar
        formatter.timeZone = day.calendar.timeZone
        formatter.dateStyle = .medium
        var date = formatter.string(from: day.interval.start)
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        if day.interval.start != day.calendar.startOfDay(for: day.interval.start) {
            date += " from \(formatter.string(from: day.interval.start)) to midnight"
        }
        let scope = requested.flatMap(Self.safeLine).map { " in \($0)" } ?? ""
        guard !matches.isEmpty else {
            return Answer(message: "No matching saved tasks\(scope) on \(date).", matches: [])
        }
        let count = candidates.count
        let heading = count > matches.count ? "Latest \(matches.count) of \(count) saved tasks"
            : "\(count) saved \(count == 1 ? "task" : "tasks")"
        let lines = matches.map { match in
            let time = formatter.string(from: match.createdAt)
            let place = requested == nil ? match.appName.map { " · \($0)" } ?? "" : ""
            let outcome = switch match.outcome {
            case .completed: "Verified steps"
            case .uncertain, .recorded: "Unverified"
            case .reply: "Reply only · no verified change"
            default: match.outcome.label
            }
            return "\(time)\(place) · \(outcome) · \(match.goal ?? "Request hidden")"
        }
        return Answer(message: (["\(heading)\(scope) on \(date)"] + lines).joined(separator: "\n"), matches: matches)
    }

    // Stable identities even when an app is closed or uninstalled. Never use a
    // substring of a bundle ID, goal or reply to infer which app ran the task.
    private static func appName(_ target: String) -> String {
        switch target.lowercased() {
        case "com.apple.mail", "apple mail", "mail": "Mail"
        case "com.apple.notes", "apple notes", "notes": "Notes"
        case "com.apple.safari": "Safari"
        case "com.apple.finder": "Finder"
        case "com.apple.preview": "Preview"
        case "com.apple.textedit": "TextEdit"
        case "com.apple.ical": "Calendar"
        case "com.apple.reminders": "Reminders"
        case "com.apple.messages", "com.apple.mobilesms": "Messages"
        case "com.google.chrome", "chrome": "Google Chrome"
        case "com.microsoft.outlook": "Outlook"
        case "com.tinyspeck.slackmacgap": "Slack"
        default: target
        }
    }

    private static func safeLine(_ text: String) -> String? {
        guard !text.isEmpty, !text.contains(where: \.isNewline),
              !text.localizedCaseInsensitiveContains("[redacted]"), RequestGuard.allows(text),
              ScreenSecrets.area(text, online: true) != nil else { return nil }
        let result = PromptInjectionFilter().sanitizeUntrusted(text)
        guard !result.detectedInjection, result.sanitizedText == text else { return nil }
        return text.count > 120 ? String(text.prefix(119)) + "…" : text
    }
}
