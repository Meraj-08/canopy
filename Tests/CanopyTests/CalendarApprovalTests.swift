import Foundation
import Testing
@testable import Canopy

@MainActor
struct CalendarApprovalTests {
    typealias Simulation = CalendarApprovalSimulation

    private var event: Simulation.Event {
        .init(account: "owner@example.invalid", calendar: "Private test calendar", id: UUID(),
              title: "Fixture planning", start: Date(timeIntervalSince1970: 1_893_456_000),
              end: Date(timeIntervalSince1970: 1_893_459_600), zone: "Asia/Kolkata", invitees: [])
    }

    private func read(_ session: ApprovalSession) {
        session.read(length: 300, seenTo: 300, visible: 300)
    }

    @Test func oneExactEventOnlyAfterReadingAndExplicitClick() throws {
        let fixture = Simulation(), draft = event
        let session = try #require(fixture.review(draft))
        guard case .everyday(_, let details?) = session.card.situation else {
            Issue.record("Missing Calendar details")
            return
        }
        for fact in [draft.account, draft.calendar, draft.id.uuidString, draft.title, draft.zone,
                     "2030-01-01T05:30:00+05:30", "2030-01-01T06:30:00+05:30", "Invitees: None"] {
            #expect(details.contains(fact))
        }
        session.sayYes(.realClick)
        read(session)
        session.sayYes(.other)
        #expect(fixture.events.isEmpty)
        session.sayYes(.realClick)
        session.sayYes(.realClick)
        fixture.cancel()
        #expect(fixture.review(draft) == nil)
        #expect(fixture.events == [draft])
        #expect(fixture.outcome == .verified(draft.id))
    }

    @Test(arguments: ["expire", "decline", "cancel", "withdraw"])
    func noWrite(_ reason: String) throws {
        var time = ContinuousClock.now
        let fixture = Simulation(now: { time })
        let session = try #require(fixture.review(event))
        read(session)
        switch reason {
        case "expire": time = try #require(session.deadline)
        case "decline": session.sayNo()
        case "cancel": fixture.cancel()
        default: session.withdraw()
        }
        session.sayYes(.realClick)
        #expect(fixture.events.isEmpty)
        #expect(fixture.outcome == (reason == "expire" ? .expired : .cancelled))
    }

    @Test(arguments: ["cancel", "expire", "replace"])
    func finalVetoAfterClick(_ change: String) throws {
        let time = ContinuousClock.now
        var beforeWrite: (() -> Void)?
        var instant = time
        let fixture = Simulation(now: {
            beforeWrite?()
            return instant
        })
        let session = try #require(fixture.review(event))
        read(session)
        let deadline = try #require(session.deadline)
        beforeWrite = {
            guard session.answer == .allowed else { return }
            beforeWrite = nil
            switch change {
            case "cancel": fixture.cancel()
            case "expire": instant = deadline
            default: _ = fixture.review(event)
            }
        }
        session.sayYes(.realClick)
        #expect(session.answer == .allowed)
        #expect(fixture.events.isEmpty)
        let expected: Simulation.Outcome = change == "cancel" ? .cancelled : change == "expire" ? .expired : .reviewing
        #expect(fixture.outcome == expected)
    }

    @Test(arguments: ["account", "calendar", "id", "title", "date", "start", "end", "zone", "invitees"])
    func editsRetirePreviousApproval(_ field: String) throws {
        let fixture = Simulation()
        var draft = event
        let old = try #require(fixture.review(draft))
        read(old)
        switch field {
        case "account": draft.account = "other@example.invalid"
        case "calendar": draft.calendar = "Another private calendar"
        case "id": draft.id = UUID()
        case "title": draft.title += " revised"
        case "date":
            draft.start.addTimeInterval(86400)
            draft.end.addTimeInterval(86400)
        case "start": draft.start.addTimeInterval(60)
        case "end": draft.end.addTimeInterval(60)
        case "zone": draft.zone = "Asia/Colombo"
        default: draft.invitees = ["guest@example.invalid"]
        }
        let replacement = fixture.review(draft)
        old.sayYes(.realClick)
        #expect(old.answer == .withdrawn)
        #expect(fixture.events.isEmpty)
        if field == "invitees" {
            #expect(replacement == nil)
            #expect(fixture.outcome == .handoff)
            draft.invitees = []
        }
        let fresh = try #require(replacement ?? fixture.review(draft))
        fresh.sayYes(.realClick)
        #expect(fixture.events.isEmpty)
        read(fresh)
        fresh.sayYes(.realClick)
        #expect(fixture.events == [draft])
    }

    @Test(arguments: [Simulation.Readback.unavailable, .differentEvent])
    func uncertainWriteCannotBeReplayed(_ fault: Simulation.Readback) throws {
        let fixture = Simulation(readback: fault), draft = event
        let session = try #require(fixture.review(draft))
        read(session)
        session.sayYes(.realClick)
        #expect(fixture.outcome == .uncertain)
        session.sayYes(.realClick)
        #expect(fixture.review(draft) == nil)
        #expect(fixture.events.count == 1)
        #expect(fixture.outcome == .uncertain)
    }

    @Test func invalidOrAmbiguousDetailsNeverOpenReview() {
        for field in ["account", "calendar", "zone", "interval", "title", "fraction", "tinyFraction"] {
            let fixture = Simulation()
            var draft = event
            switch field {
            case "account": draft.account = ""
            case "calendar": draft.calendar = " "
            case "zone": draft.zone = "Unknown/Zone"
            case "interval": draft.end = draft.start
            case "title": draft.title = "Plan\nInvitees: None"
            case "tinyFraction":
                draft.start = Date(timeIntervalSinceReferenceDate: 0)
                draft.end = Date(timeIntervalSinceReferenceDate: 0.00000001)
            default: draft.start.addTimeInterval(0.1)
            }
            #expect(fixture.review(draft) == nil)
            #expect(fixture.events.isEmpty)
        }
    }
}
