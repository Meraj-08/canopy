import ApplicationServices
import CanopyBrainClient
import Foundation

/// Replanning never grants a new destination. Resume has a new conversation
/// entry but inherits the original window, even if it has since closed.
struct TaskDocument<Window: Equatable> {
    private var entry: UUID?
    private var original: EditDestination<Window>?

    mutating func begin(entry: UUID, resuming: Bool, voiceQuery: String? = nil, observed: EditDestination<Window>?) {
        guard self.entry != entry else { return }
        self.entry = entry
        if !resuming || voiceQuery != nil { original = observed }
    }

    mutating func created(entry: UUID, verified: EditDestination<Window>?) {
        guard self.entry == entry else { return }
        original = verified
    }

    func matches(entry: UUID?, current: EditDestination<Window>?) -> Bool {
        guard let entry, entry == self.entry, let original, original.name != nil else { return false }
        return original == current
    }
}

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

    var document = TaskDocument<AXUIElement>()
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

extension EditReviewAdmission.Decision {
    @MainActor
    func record(in turn: ConversationTurn?, commandID: String, revalidated: Bool) {
        let outcome: TaskProgressNote.Review.Decision = switch self {
        case .approve: revalidated ? .approved : .invalidated
        case .decline: .notApproved
        case .expired: .expired
        }
        turn?.recordReview(id: commandID, decision: outcome)
    }
}
