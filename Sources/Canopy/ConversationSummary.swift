import CanopyBrainClient
import Foundation

/// A local projection of the older turns. The store remains the source for every
/// read, including source navigation. Nothing here is persisted or sent to a model.
struct ConversationSummary {
    struct Item: Identifiable {
        let id: UUID
        let turn: Int
        let goal: String?
        let detail: String
    }

    struct Section: Identifiable {
        let id: Category
        let count: Int
        let items: [Item]
    }

    enum Category: String, CaseIterable {
        case unresolved = "Unresolved work"
        case choices = "Recorded choices"
        case verified = "Verified results"
        case requests = "Other requests"
    }

    static let threshold = 12
    static let recentTurnLimit = 8
    static let sectionItemLimit = 3
    static let textByteLimit = 192

    let conversationID: UUID
    let compactedCount: Int
    let sections: [Section]

    @MainActor
    static func read(from store: ConversationStore) -> Self? {
        guard !store.isPrivate, store.ownsHistory, store.loadState == .readable, store.failure == nil,
              let conversation = store.selectedConversation, conversation.entries.count > threshold
        else { return nil }

        let memory = store.selectedMemory.filter { $0.conversationID == conversation.id }
        let byEntry = Dictionary(memory.map { ($0.entryID, $0) }, uniquingKeysWith: { first, _ in first })
        let older = conversation.entries.dropLast(recentTurnLimit).prefix { $0.status != .running }
        guard !older.isEmpty, !memory.isEmpty else { return nil }

        var counts: [Category: Int] = [:]
        var items: [Category: [Item]] = [:]
        for (index, entry) in older.enumerated().reversed() {
            guard let memory = byEntry[entry.id] else { continue }
            for (category, detail) in evidence(for: entry, memory: memory) {
                counts[category, default: 0] += 1
                guard items[category, default: []].count < sectionItemLimit else { continue }
                let goal = category == .choices && memory.fact != nil ? nil : safeText(memory.goal)
                items[category, default: []].append(Item(
                    id: entry.id, turn: index + 1, goal: goal, detail: detail
                ))
            }
        }

        let sections = Category.allCases.compactMap { category -> Section? in
            guard let count = counts[category], let rows = items[category] else { return nil }
            return Section(id: category, count: count, items: Array(rows.reversed()))
        }
        guard !sections.isEmpty else { return nil }
        return Self(conversationID: conversation.id, compactedCount: older.count, sections: sections)
    }

    private static func evidence(for entry: ConversationEntry, memory: ConversationMemory) -> [(Category, String)] {
        let note = entry.taskNote
        let verified = max(note?.verifiedCount ?? 0, memory.verifiedStepCount)
        let unresolved = max(note?.unresolvedCount ?? 0, entry.steps.count {
            $0.verification == .uncertain || $0.verification == .pending
        })
        var evidence: [(Category, String)] = []
        if unresolved > 0 || [.blocked, .failed, .stopped, .interrupted, .uncertain].contains(memory.status) {
            let uncertainty = note?.unresolvedResultAt == nil ? "Uncertain" : "Outcome unconfirmed"
            let status = memory.status == .uncertain ? uncertainty : entry.workspaceStatus
            let count = unresolved > 0 ? "\(status) · \(unresolved) unconfirmed" : status
            evidence.append((.unresolved, withOperations(count, note: note, matching: [.pending, .uncertain])))
        }
        let reviews = note?.items.compactMap { $0.progress.review?.decision } ?? []
        var choices = [TaskProgressNote.Review.Decision.approved, .notApproved]
            .filter { reviews.contains($0) }
            .map(\.rawValue)
        if let fact = memory.fact, let choice = safeText(fact, limit: choices.isEmpty ? textByteLimit : 128) {
            choices.append(choice)
        }
        if !choices.isEmpty { evidence.append((.choices, choices.joined(separator: " · "))) }
        if verified > 0 {
            let count = verified == 1 ? "1 verified step" : "\(verified) verified steps"
            evidence.append((.verified, withOperations(count, note: note, matching: [.verified])))
        }
        if evidence.isEmpty { evidence.append((.requests, entry.workspaceStatus)) }
        return evidence
    }

    private static func withOperations(_ text: String, note: TaskProgressNote?,
                                       matching states: [ConversationStep.Verification]) -> String {
        var operations: [TaskProgressNote.Operation] = []
        for item in (note?.items ?? []).reversed() where states.contains(item.verification) {
            let operation = item.progress.operation
            if !operations.contains(operation) { operations.append(operation) }
            if operations.count == 2 { break }
        }
        guard !operations.isEmpty else { return text }
        return text + " · " + operations.map(\.rawValue).joined(separator: ", ")
    }

    private static func safeText(_ text: String, limit: Int = textByteLimit) -> String? {
        guard RequestGuard.allows(text) else { return nil }
        let result = PromptInjectionFilter().sanitizeUntrusted(text)
        guard !result.detectedInjection else { return nil }
        let line = result.sanitizedText.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !line.isEmpty else { return nil }
        let bytes = line.utf8
        guard bytes.count > limit else { return line }
        var end = bytes.index(bytes.startIndex, offsetBy: limit - "…".utf8.count)
        while end.samePosition(in: line.unicodeScalars) == nil { end = bytes.index(before: end) }
        return String(decoding: bytes[..<end], as: UTF8.self) + "…"
    }
}
