import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct DeclinedDraftTests {
    let origin = DocumentBlankness.Origin(sessionID: "session", localTaskID: UUID(), revision: 3,
                                          creationID: "create", scopeID: UUID(), windowID: 72)
    let turn = UUID()
    let review = UUID()
    let binding = UUID()
    let now = ContinuousClock.now

    func action(_ id: String = "draft") throws -> DesktopAction {
        try JSONDecoder().decode(DesktopAction.self, from: Data(
            #"{"cmd_id":"\#(id)","action_proof":"fixture","kind":"type","args":{"text":"amber","expect":"new_document","review":"required"}}"#.utf8))
    }

    @Test func sameDraftOnce() throws {
        let draft = DeclinedDraft<Int>()
        let command = try action()
        let before = DocumentBlankness.Scan(origin: origin, binding: binding, generation: 5, fieldRef: 7)
        draft.decline(review: review, turn: turn, action: command, displayed: "amber", scan: before, now: now)
        draft.settle(review: review, turn: turn, action: command, result: .refused("Declined"),
                     scan: before, window: 11, field: 22, now: now)
        let fresh = DocumentBlankness.Scan(origin: origin, binding: UUID(), generation: 6, fieldRef: 8)
        for expected in [true, false] {
            let match = draft.compare(turn: turn, session: "session", command: "draft",
                                      window: 11, field: 22, now: now) { _ in fresh }
            #expect(match == expected)
        }
    }

    @Test func requiredCardIsTerminalAndDoesNotApproveAnotherEdit() async throws {
        let gate = LiveExecutionAuthority(mode: .drive)
        let admitted = gate.admit { { true } }
        try #require(admitted)
        let revision = try #require(gate.activeRevision)
        var prompts = 0, writes = 0
        let ticket = DeclinedDraft<Int>()
        for id in ["draft", "different"] {
            let action = try action(id)
            try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60,
                                           commandID: id))
            let result = await GeneralAction.perform(action, authority: gate, risk: .run, confirm: { _ in
                prompts += 1
                if id == "draft" {
                    ticket.decline(review: review, turn: turn, action: action, displayed: "amber", scan: before)
                }
                return false
            }, current: { true }, recheck: { .run }, write: { writes += 1; return .delivered },
               effect: { .none }, evidence: "")
            let settled = gate.endCommand(result)
            #expect(settled.isCleanUnsentResult)
            ticket.settle(review: review, turn: turn, action: action, result: settled, scan: before, window: 11, field: 22)
            let wire = settled.wire(id: id, declinedDraft: id == "draft" ? action : nil)
            #expect((wire["decision"] as? String) == (id == "draft" ? "draft_declined" : nil))
            #expect(compare(ticket) == (id == "draft"))
        }
        #expect(prompts == 2)
        #expect(writes == 0)
    }

    var before: DocumentBlankness.Scan {
        .init(origin: origin, binding: binding, generation: 5, fieldRef: 7)
    }

    func compare(_ ticket: DeclinedDraft<Int>, session: String = "session", command: String = "draft",
                 currentTurn: UUID? = nil, delay: Duration = .zero, window: Int = 11, field: Int = 22,
                 scan: DocumentBlankness.Scan? = nil, blank: Bool = true) -> Bool {
        ticket.compare(turn: currentTurn ?? turn, session: session, command: command,
                       window: window, field: field, now: now + delay) { _ in
            guard blank else { return nil }
            return scan ?? .init(origin: origin, binding: UUID(), generation: 6, fieldRef: 8)
        }
    }

    @Test func missingConflictingOrLateCallbacksCannotRestoreIdentity() throws {
        let action = try action()
        let refusal = DesktopResult.refused("Declined")
        var approved = refusal
        approved.approved = true
        for result in [approved, .pictureChanged, .failure("Unknown"), .success("Written"),
                       .refused("Retry", refresh: true), .partialPlacement("Partial")] {
            let ticket = DeclinedDraft<Int>()
            ticket.decline(review: review, turn: turn, action: action, displayed: "amber", scan: before)
            ticket.settle(review: review, turn: turn, action: action, result: result, scan: before, window: 11, field: 22)
            #expect(!compare(ticket))
        }
        for issue in ["late", "duplicate", "wrong card", "wrong turn", "wrong literal", "no receipt", "expired"] {
            let ticket = DeclinedDraft<Int>()
            func decline() {
                ticket.decline(review: review, turn: turn, action: action,
                               displayed: issue == "wrong literal" ? "Amber" : "amber", scan: before, now: now)
            }
            if issue != "late" { decline() }
            if issue == "duplicate" { decline() }
            ticket.settle(review: issue == "wrong card" ? UUID() : review, turn: issue == "wrong turn" ? UUID() : turn,
                          action: action, result: refusal, scan: issue == "no receipt" ? nil : before,
                          window: 11, field: 22, now: issue == "expired" ? now + .seconds(10) : now)
            if issue == "late" { decline() }
            #expect(!compare(ticket))
        }
    }

    @Test func driftAndInvalidationBurnTheOnlyComparison() throws {
        let action = try action()
        func pending() -> DeclinedDraft<Int> {
            let ticket = DeclinedDraft<Int>()
            ticket.decline(review: review, turn: turn, action: action, displayed: "amber", scan: before, now: now)
            ticket.settle(review: review, turn: turn, action: action, result: .refused("Declined"),
                          scan: before, window: 11, field: 22, now: now)
            return ticket
        }
        let other = DocumentBlankness.Origin(sessionID: "session", localTaskID: UUID(), revision: 3,
                                              creationID: "create", scopeID: origin.scopeID, windowID: 72)
        let checks: [(DeclinedDraft<Int>) -> Bool] = [
            { compare($0, session: "other") }, { compare($0, command: "create") },
            { compare($0, currentTurn: UUID()) }, { compare($0, delay: .seconds(10)) },
            { compare($0, window: 12) }, { compare($0, field: 23) }, { compare($0, blank: false) },
            { compare($0, scan: before) },
            { compare($0, scan: .init(origin: other, binding: UUID(), generation: 6, fieldRef: 8)) },
            { compare($0, scan: .init(origin: origin, binding: UUID(), generation: 7, fieldRef: 8)) },
            { $0.invalidate(); return compare($0) }
        ]
        for check in checks {
            let ticket = pending()
            #expect(!check(ticket))
            #expect(!compare(ticket))
        }
    }

    @Test func revocationDuringReviewInvalidatesEvenAnUnsentResult() throws {
        let gate = LiveExecutionAuthority(mode: .drive)
        let admitted = gate.admit { { true } }
        try #require(admitted)
        let revision = try #require(gate.activeRevision)
        let action = try action()
        try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60,
                                       commandID: action.id))
        let ticket = DeclinedDraft<Int>()
        ticket.decline(review: review, turn: turn, action: action, displayed: "amber", scan: before)
        gate.revoke()
        let result = gate.endCommand(.refused("Declined"))
        #expect(gate.activeRevision == nil)
        ticket.settle(review: review, turn: turn, action: action, result: result,
                      scan: gate.activeRevision == revision ? before : nil, window: 11, field: 22)
        #expect(!compare(ticket))
    }

    @Test func creationReceiptMustStayExact() throws {
        let action = try action()
        for change in ["revision", "creation", "scope", "window"] {
            let drift = DocumentBlankness.Origin(sessionID: "session", localTaskID: origin.localTaskID,
                revision: change == "revision" ? 4 : 3, creationID: change == "creation" ? "other" : "create",
                scopeID: change == "scope" ? UUID() : origin.scopeID, windowID: change == "window" ? 73 : 72)
            let ticket = DeclinedDraft<Int>()
            ticket.decline(review: review, turn: turn, action: action, displayed: "amber", scan: before)
            ticket.settle(review: review, turn: turn, action: action, result: .refused("Declined"),
                          scan: before, window: 11, field: 22)
            let fresh = DocumentBlankness.Scan(origin: drift, binding: UUID(), generation: 6, fieldRef: 8)
            var reads = 0
            let matched = ticket.compare(turn: turn, session: "session", command: "draft", window: 11, field: 22) { original in
                reads += 1
                #expect(original == origin)
                return fresh
            }
            #expect(reads == 1)
            #expect(!matched, "Accepted changed \(change)")
            #expect(!compare(ticket))
        }
    }

    @Test func receiptIsReadOnlyAndMustStillBeLast() throws {
        let path = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let broker = try ExecutionBroker(directory: path)
        let grant = try broker.local("fixture")
        try broker.consume(grant, command: "draft", body: Data("first".utf8))
        #expect(!broker.lastCommandSettled(grant, command: "draft"))
        broker.returned(grant, result: .refused("Declined"))
        #expect(broker.lastCommandSettled(grant, command: "draft"))
        #expect(!broker.lastCommandSettled(grant, command: "other"))
        #expect(throws: ExecutionBroker.Failure.self) {
            try broker.consume(grant, command: "draft", body: Data("first".utf8))
        }
        try broker.consume(grant, command: "other", body: Data("second".utf8))
        broker.returned(grant, result: .refused("Declined"))
        #expect(!broker.lastCommandSettled(grant, command: "draft"))
        broker.finish(grant)
        #expect(!broker.lastCommandSettled(grant, command: "other"))
    }
}
