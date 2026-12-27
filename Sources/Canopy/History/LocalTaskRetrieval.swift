import Foundation

/// Rank a fresh, authorized selectedMemory snapshot. No index survives a query.
/// The returned records are search results only, never permission to repeat a task.
enum LocalTaskRetrieval {
    static func rank(_ query: String, in records: [ConversationMemory], limit: Int = 5) -> [ConversationMemory] {
        guard limit > 0, !records.isEmpty else { return [] }
        let topic = Terms(query)
        guard !topic.concepts.isEmpty else { return [] }

        let literalTerms = Set(topic.words)
        // Keep recipients and direction intact. "To Mira" must not match
        // "to Theo from Mira" just because both words occur in order.
        let direction = topic.sequence.drop { $0 != "from" && $0 != "to" }
        // Require evidence for every concept in one goal, including unknown words
        // (names, identifiers, numbers). Never fill spare slots with partial hits.
        var hits: [(record: ConversationMemory, score: (Int, Int, Int, Date, Int))] = []
        for (index, record) in records.enumerated() {
            let goal = Terms(record.goal)
            guard topic.negated == goal.negated else { continue }
            let literalPhrase = goal.words.contains(topic.words)
            guard literalPhrase || (topic.concepts.isSubset(of: goal.concepts)
                && (direction.isEmpty || goal.sequence.contains(direction))) else { continue }

            let phrase = literalPhrase ? 2 : (goal.sequence.contains(topic.sequence) ? 1 : 0)
            let literal = literalTerms.intersection(goal.words).count
            hits.append((record, (phrase, literal, -goal.concepts.count, record.updatedAt, index)))
        }
        return hits.sorted { $0.score > $1.score }.prefix(limit).map(\.record)
    }

    private struct Terms {
        let words: [String]
        let sequence: [String]
        let concepts: Set<String>
        let negated: Bool

        init(_ text: String) {
            let tokens = text.lowercased().replacing("’", with: "'")
                .replacing("n't", with: " not").split { !$0.isLetter && !$0.isNumber }.map(String.init)
            negated = tokens.contains { negatives.contains($0) }
            words = tokens.enumerated().compactMap { index, word in
                // Keep the noun searchable on its own and bind the label to it.
                // “Project B in folder A” must not satisfy “Project A” or “folder B”.
                if index > 0, word.count == 1, word.first?.isLetter == true {
                    let noun = aliases[tokens[index - 1]] ?? tokens[index - 1]
                    if labelNouns.contains(noun) { return noun + " " + word }
                }
                return filler.contains(word) ? nil : word
            }
            var mapped: [String] = []
            var rest = words[...]
            while let word = rest.popFirst() {
                // A launch plan or a travel book needn't involve opening or scheduling.
                if (word == "launch" || word == "book") && !mapped.isEmpty {
                    mapped.append(word)
                } else if let next = rest.first, let concept = aliases[word + " " + next] {
                    mapped.append(concept)
                    rest.removeFirst()
                } else {
                    mapped.append(aliases[word] ?? word)
                }
            }
            sequence = mapped
            concepts = Set(mapped).subtracting(["to", "from"])
        }
    }

    // Small, inspectable English task vocabulary. Unknown terms stay literal.
    private static let filler: Set<String> = ["a", "an", "the", "my", "our", "please", "for", "of", "about"]
    private static let labelNouns: Set<String> = [
        "project", "folder", "file", "document", "option", "plan", "version", "group", "team",
        "column", "row", "section", "appendix", "sheet", "tab", "client",
    ]
    private static let negatives: Set<String> = ["not", "no", "never", "without", "dont", "didnt", "cannot"]

    private static let aliases: [String: String] = {
        let groups = [
            ["draft", "drafting", "drafted", "compose", "composing", "composed", "write", "writing", "wrote"],
            ["email", "emails", "mail", "e mail"],
            ["reply", "replied", "replying", "respond", "responding", "response"],
            ["send", "sent", "sending"],
            ["schedule", "scheduled", "scheduling", "book", "booked", "booking", "set up"],
            ["meeting", "meetings", "appointment", "appointments"],
            ["reschedule", "rescheduled", "rescheduling", "rearrange"],
            ["cancel", "cancelled", "canceled", "cancelling", "canceling"],
            ["create", "created", "creating", "make", "made", "making", "put together"],
            ["presentation", "presentations", "slides", "slide deck", "slideshow"],
            ["spreadsheet", "spreadsheets", "worksheet", "worksheets"],
            ["document", "documents", "doc", "docs"],
            ["folder", "folders", "directory", "directories"],
            ["photo", "photos", "image", "images", "picture", "pictures"],
            ["delete", "deleted", "deleting", "remove", "removed", "removing", "erase", "get rid"],
            ["find", "found", "finding", "locate", "located", "locating", "look up", "search"],
            ["edit", "edited", "editing", "modify", "modified", "change", "changed", "update", "updated"],
            ["move", "moved", "moving", "relocate", "relocated"],
            ["open", "opened", "opening", "launch", "launched", "launching"],
            ["summarize", "summarise", "summarized", "summarizing", "summary", "recap", "sum up"],
            ["invoice", "invoices", "bill", "bills"],
            ["trip", "travel", "journey"],
            ["flight", "flights", "plane ticket", "plane tickets"],
        ]
        var mapping: [String: String] = [:]
        for group in groups {
            for term in group { mapping[term] = group[0] }
        }
        return mapping
    }()
}
