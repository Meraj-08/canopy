import CanopyBrainClient
import Foundation

/// Interpret a short request locally. History can answer a question or suggest a new draft.
/// Never use replies, window text, action arguments or saved task IDs as instructions.
enum TaskFollowUp: Equatable {
    case proceed, organizeYesterday, clarify, changeReport
    case continuation(UUID?)
    case keepNewest(Int)

    init?(_ text: String) {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isQuestion = raw.hasSuffix("?")
        let phrase = raw.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .!?"))
            .replacing(#/^(?:(?:pip|canopy)[,.:! ]+)?(?:(?:actually|okay|ok)[, ]+|please |go ahead and )/#, with: "")
        switch phrase {
        case "what exactly did you change", "what did you change":
            self = .changeReport
        case "continue", "can we continue", "continue the task", "continue where we left off", "keep going", "resume the task":
            self = .continuation(nil)
        case "do it", "you do it", "do this", "you do this", "do this step", "you do this step",
             "do it for me", "you do it for me", "do this for me", "you do this for me",
             "take over", "you take over", "go ahead", "do that", "let's do it", "do it now":
            guard !isQuestion else { return nil }
            self = .proceed
        default:
            if let match = phrase.wholeMatch(of: #/(?:wait,? )?keep (?:the )?(?:latest|newest|most recent) ([a-z]+|[0-9]{1,4})(?: messages| emails)?/#) {
                let words = ["zero", "one", "two", "three", "four", "five", "six", "seven",
                             "eight", "nine", "ten", "eleven", "twelve"]
                let token = String(match.1)
                guard let count = words.firstIndex(of: token) ?? Int(token) else { return nil }
                guard count <= 1000, !token.hasPrefix("0") || token == "0" else {
                    self = .clarify
                    return
                }
                self = .keepNewest(count)
                return
            }
            // "Continue here" and "do the same here" belong to cross-app scope.
            if phrase.wholeMatch(of: #/(?:organi[sz]e|archive|sort) (?:them|those|these|the messages|the emails) (?:like yesterday|like you did yesterday|like we did yesterday|as yesterday|the same way as yesterday)/#) != nil {
                self = .organizeYesterday
            } else if phrase.wholeMatch(of: #/(?:(?:organi[sz]e|archive|sort) (?:them|those|these)(?: again| as before| like last time| the same way)?|do (?:it|that|the same) (?:again|like yesterday)|same as yesterday)/#) != nil {
                self = .clarify
            } else { return nil }
        }
    }

    enum Resolution: Equatable {
        case review(String, String)
        case ask(String)
    }

    private static let freshness: TimeInterval = 30 * 60

    func resolve(in entries: [ConversationEntry], now: Date, calendar: Calendar) -> Resolution {
        let specify = Resolution.ask("Which task and app do you mean? Describe what you want me to do next.")
        guard self != .clarify, self != .changeReport, let last = entries.last else { return specify }
        // A count edit never resolves a new task from history on its own.
        if case .keepNewest = self { return specify }
        let entry: ConversationEntry
        if case .continuation(let id?) = self {
            guard let selected = entries.first(where: { $0.id == id }), selected.status == .interrupted,
                  entries.last(where: { $0.goal == selected.goal })?.id == id else { return specify }
            entry = selected
        } else { entry = last }
        guard entry.updatedAt <= now, entry.status != .running,
              entry.status != .uncertain, entry.steps.allSatisfy({ $0.verification == .verified }) else {
            return .ask("Check the current result first. Tell me which steps are still needed.")
        }

        if self == .organizeYesterday {
            guard entry.status == .completed, entry.target == MailGoal.bundle,
                  entry.mode == BrainExecutionMode.drive.rawValue,
                  let step = entry.steps.last, step.summary == "Mail Search",
                  step.timestamp <= now, now.timeIntervalSince(step.timestamp) < Self.freshness,
                  calendar.isDate(step.timestamp, inSameDayAs: now),
                  let search = MailGoal(entry.goal), search.keep == nil else {
                return .ask("Which messages? Run a fresh Mail search with the account, mailbox and search terms first.")
            }
            guard let yesterday = calendar.date(byAdding: .day, value: -1, to: now) else { return specify }
            let rules = Set(entries.compactMap { past -> Int? in
                guard past.target == MailGoal.bundle, past.status == .completed,
                      past.mode == BrainExecutionMode.drive.rawValue,
                      let archiveStep = past.steps.last, archiveStep.summary == "Mail Archive",
                      past.steps.allSatisfy({ $0.verification == .verified }),
                      calendar.isDate(archiveStep.timestamp, inSameDayAs: yesterday),
                      let archive = MailGoal(past.goal), archive.scope == search.scope else { return nil }
                return archive.keep
            })
            guard rules.count == 1, let count = rules.first else {
                return .ask("I couldn’t identify one verified rule for this search yesterday. How should I organize the messages?")
            }
            return .review(search.archive(keeping: count),
                           "Review yesterday’s verified rule, account and search. Edit the count or replace the draft with “Keep the latest” and a number. Mail must check the matches again.")
        }

        if entry.status == .completed && !entry.steps.isEmpty {
            return .ask("That task finished. I won’t repeat it. What would you like to do next?")
        }
        if case .continuation = self, entry.status == .interrupted {
            if self == .continuation(nil), entries.dropLast().contains(where: {
                $0.status == .interrupted && $0.goal != entry.goal
                    && $0.steps.contains { $0.verification == .verified && now.timeIntervalSince($0.timestamp) < Self.freshness }
            }) {
                return .ask("More than one task was interrupted. Which one do you want to check?")
            }
            // Reopening the store updates interrupted entries, not the time
            // of the last verified operation.
            guard entry.target == MailGoal.bundle, entry.mode == BrainExecutionMode.drive.rawValue,
                  let mail = MailGoal(entry.goal), mail.keep != nil,
                  let lastStep = entry.steps.last, lastStep.timestamp <= now,
                  now.timeIntervalSince(lastStep.timestamp) < Self.freshness,
                  entry.steps.allSatisfy({ ["Mail Search", "Mail Prepare", "Mail Read"].contains($0.summary) }) else {
                return .ask("This task was interrupted. Check the result and describe the remaining work.")
            }
            return .review(mail.search, "The task was interrupted. Review a new search to check what remains. This won’t archive messages.")
        }
        guard [.completed, .preview].contains(entry.status), entry.steps.isEmpty else { return specify }

        // A discussion or plan with an explicit goal, never an assistant suggestion.
        if let match = entry.goal.wholeMatch(of: #/(?i)(?:how (?:do|can|would) (?:i|we|you) |can you |could you |help me )?open (mail|notes|calendar|textedit|finder|safari|preview|calculator)[.!?]?/#),
           let app = ["Mail", "Notes", "Calendar", "TextEdit", "Finder", "Safari", "Preview", "Calculator"]
            .first(where: { $0.lowercased() == match.1.lowercased() }),
           entry.status == .preview || entry.goal.contains("?") || !entry.goal.lowercased().hasPrefix("open ") {
            return .review("Open " + app, "From your request in this chat. Review the app and mode before submitting.")
        }
        if entry.status == .preview, let mail = MailGoal(entry.goal) {
            return .review(mail.search, "From your Mail plan. Review a fresh search before making any changes.")
        }
        return specify
    }

    struct ArchiveReport {
        let message: String
        let source: AnswerProvenance.Record
    }

    /// Only the immediately preceding task in this chat can answer “what changed?”.
    /// Never look back past a newer task, or extract a count from a request or reply.
    @MainActor
    static func archiveReport(in store: ConversationStore, now: Date) -> ArchiveReport? {
        guard !store.isPrivate, store.ownsHistory, store.failure == nil, !store.unsavedFinish,
              store.loadState == .readable, (try? store.taskRevision()) != nil,
              let conversation = store.selectedConversation, let entry = conversation.entries.last,
              entry.target == MailGoal.bundle, entry.mode == BrainExecutionMode.drive.rawValue,
              entry.status == .completed, entry.unresolvedResultAt == nil, entry.updatedAt <= now,
              let step = entry.steps.last, step.timestamp >= entry.createdAt, step.timestamp <= entry.updatedAt,
              now.timeIntervalSince(step.timestamp) < freshness,
              entry.steps.allSatisfy({ $0.verification == .verified }),
              entry.steps.dropLast().allSatisfy({ ["Mail Search", "Mail Read", "Mail Prepare"].contains($0.summary) }),
              let counts = step.verifiedMailArchiveCounts,
              MailGoal(entry.goal)?.keep == counts.kept else { return nil }
        let messages = counts.archived == 1 ? "message" : "messages"
        let kept = counts.kept == 0 ? "0" : "the newest \(counts.kept)"
        return ArchiveReport(message: "I archived \(counts.archived) matching \(messages) in Mail and kept \(kept).",
                             source: .init(conversationID: conversation.id, entryID: entry.id, date: entry.updatedAt))
    }

    /// A generic verified "Mail" step might be a read, a selection or a
    /// different search. Keep a specific label only for the requested scope.
    /// No argument values are added to the step log.
    static func recordedKind(for action: DesktopAction, goal: String?, verified: Bool) -> String {
        guard verified, action.kind == "mail", let goal, let mail = MailGoal(goal),
              let operation = action.args.operation, let query = action.args.text,
              let mailbox = action.args.value, let account = action.args.target,
              mail.scope == #""\#(query)" in "\#(mailbox)" of account "\#(account)""# else { return action.kind }
        switch operation {
        case "search", "read":
            guard action.args.count == nil else { return action.kind }
        case "prepare", "archive":
            guard let keep = mail.keep, action.args.count == keep else { return action.kind }
        default: return action.kind
        }
        return "mail_" + operation
    }

    static func changingKeepCount(_ count: Int, in proposed: String) -> String? {
        guard (0...1000).contains(count), let old = MailGoal(proposed), old.keep != nil else { return nil }
        return old.archive(keeping: count)
    }

    /// Let the user correct the retention count in the editor. A different
    /// scope or operation needs its own explicit request.
    func accepts(_ text: String, proposed: String) -> Bool {
        if text == proposed { return true }
        guard self == .organizeYesterday, let old = MailGoal(proposed), let new = MailGoal(text),
              let count = new.keep, new.scope == old.scope else { return false }
        return text == old.archive(keeping: count)
    }

    struct MailArchiveIdentity: Hashable {
        private let scope: String
        private let keep: Int

        init?(_ entry: ConversationEntry) {
            guard entry.target == MailGoal.bundle, entry.mode == BrainExecutionMode.drive.rawValue,
                  let mail = MailGoal(entry.goal), let keep = mail.keep else { return nil }
            scope = mail.scope
            self.keep = keep
        }
    }

    /// Closed subset of Mail's explicit request grammar. Reconstruct the request
    /// from bounded fields, never copy a prior instruction or a previous selection.
    private struct MailGoal {
        static let bundle = "com.apple.mail"
        let scope: String
        let keep: Int?

        init?(_ text: String) {
            guard text.utf8.count <= 384,
                  let match = text.wholeMatch(of: #/(?i)in mail, (search for|archive messages matching) "([a-z0-9][a-z0-9 ._-]{0,79})" in "([a-z0-9][a-z0-9 ._-]{0,79})" of account "([a-z0-9][a-z0-9 ._-]{0,79})"(?:, keeping the (?:newest|latest) ([0-9]{1,4}))?\.?/#),
                  RequestGuard.allows(text) else { return nil }
            let scan = PromptInjectionFilter().sanitizeUntrusted(text)
            guard !scan.detectedInjection, scan.sanitizedText == text else { return nil }
            scope = #""\#(match.2)" in "\#(match.3)" of account "\#(match.4)""#
            keep = match.5.flatMap { Int($0) }
            guard (match.1.lowercased() == "search for") == (keep == nil),
                  (keep ?? 0) <= 1000 else { return nil }
        }

        var search: String { "In Mail, search for " + scope }
        func archive(keeping count: Int) -> String {
            "In Mail, archive messages matching \(scope), keeping the newest \(count)"
        }
    }
}
