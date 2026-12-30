import Foundation

/// One create request in a disposable private calendar. No EventKit, dispatch
/// permit, live session or invitation transport. Never a live approval.
@MainActor
final class CalendarApprovalSimulation {
    struct Event: Equatable {
        var account: String
        var calendar: String
        var id: UUID
        var title: String
        var start: Date
        var end: Date
        var zone: String
        var invitees: Set<String>

        var card: ApprovalCard? {
            let fields = [account, calendar, title] + invitees.sorted()
            guard fields.allSatisfy({ ApprovalText.line($0) == $0 && !$0.isEmpty }),
                  start < end, let timeZone = TimeZone(identifier: zone),
                  [start, end].allSatisfy({
                      // Converting to Unix seconds can round away a stored fraction.
                      let seconds = $0.timeIntervalSinceReferenceDate
                      return seconds.isFinite && seconds.rounded() == seconds
                  }) else { return nil }
            let format = Date.ISO8601FormatStyle(timeZoneSeparator: .colon, timeZone: timeZone)
            let attendees = invitees.isEmpty ? "None" : invitees.sorted().joined(separator: ", ")
            let details = """
            Account: \(account)
            Private calendar: \(calendar)
            Event ID: \(id)
            Title: \(title)
            Starts: \(start.formatted(format))
            Ends: \(end.formatted(format))
            Time zone: \(zone)
            Invitees: \(attendees)
            """
            return ApprovalCard(
                situation: .everyday(step: "Simulate creating one private event", text: details),
                app: "Calendar",
                reasons: ["Test calendar only. No invitations will be sent.", "Check the calendar and event time."])
        }
    }

    enum Outcome: Equatable {
        case needsReview, reviewing, cancelled, expired, handoff, uncertain, verified(UUID)
    }

    enum Readback { case available, unavailable, differentEvent }

    private(set) var outcome = Outcome.needsReview
    private(set) var events: [Event] = []
    private var active: ApprovalSession?
    private var question: UUID?
    private let readback: Readback
    private let now: () -> ContinuousClock.Instant

    init(readback: Readback = .available, now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.readback = readback
        self.now = now
    }

    /// A new draft retires the old question even if an edit is later undone.
    /// Never reopen a request once a write may have occurred.
    func review(_ event: Event) -> ApprovalSession? {
        guard events.isEmpty else { return nil }
        let token = UUID()
        question = token
        let previous = active
        active = nil
        previous?.withdraw()
        guard question == token else { return nil }
        guard !Task.isCancelled, let card = event.card, event.invitees.isEmpty else {
            outcome = .handoff
            return nil
        }
        outcome = .reviewing
        let session = ApprovalSession(card, now: now) { [weak self] answer in
            self?.settle(answer, event: event, token: token)
        }
        guard question == token else { return nil }
        active = session
        session.becameVisible()
        return session
    }

    func cancel() {
        guard outcome == .reviewing else { return }
        question = nil
        outcome = .cancelled
        let session = active
        active = nil
        session?.withdraw()
    }

    private func settle(_ answer: ApprovalAnswer, event: Event, token: UUID) {
        let instant = now()
        guard question == token, outcome == .reviewing, let session = active, session.answer == answer else { return }
        active = nil
        switch answer {
        case .expired: outcome = .expired
        case .allowed:
            guard !Task.isCancelled, event.invitees.isEmpty else {
                outcome = .cancelled
                return
            }
            guard let deadline = session.deadline, instant < deadline else {
                outcome = .expired
                return
            }
            events.append(event)
            outcome = observedEvents() == [event] ? .verified(event.id) : .uncertain
        default: outcome = .cancelled
        }
    }

    private func observedEvents() -> [Event]? {
        switch readback {
        case .available: return events
        case .unavailable: return nil
        case .differentEvent:
            var observed = events
            observed[0].id = UUID()
            return observed
        }
    }
}
