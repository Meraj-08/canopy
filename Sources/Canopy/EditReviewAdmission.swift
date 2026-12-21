import Foundation

/// A panel decision belongs to one request and one native task generation.
struct EditReviewAdmission {
    struct Ticket: Equatable {
        let reviewID: String
        let taskID: String
        let generation: Int
        let revision: UInt64
        let deadline: ContinuousClock.Instant
    }

    enum Decision: Equatable { case approve, decline, expired }

    private var pending: Ticket?
    private var presented = Set<String>()

    mutating func offer(_ ticket: Ticket) -> Bool {
        guard pending == nil, presented.insert(ticket.reviewID).inserted else { return false }
        pending = ticket
        return true
    }

    mutating func resolve(_ ticket: Ticket, allow: Bool, generation: Int, revision: UInt64?,
                          now: ContinuousClock.Instant = .now) -> Decision? {
        guard pending == ticket, generation == ticket.generation, revision == ticket.revision else { return nil }
        pending = nil
        if now >= ticket.deadline { return .expired }
        return allow ? .approve : .decline
    }

    mutating func invalidate() {
        pending = nil
    }
}
