import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct DraftCorrectionBrokerTests {
    @Test func requestedStopPrecludesCommitBeforeRevocation() throws {
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        let revision = try #require(gate.activeRevision)
        gate.recordStopRequested()
        let committed = gate.commitDraftCorrection(UUID(), revision: revision, deadline: .now + .seconds(10),
                                                   expiresAt: Date().timeIntervalSince1970 + 10)
        #expect(!committed)
        #expect(!gate.hasUnresolvedWrite)
    }

    @MainActor
    final class Editor {
        var window = 11
        var fields = [22]
        var text = ""
        var current = true
        var writes = 0
        var reads = 0
    }

    @Test(arguments: ["success", "deny", "wrong card", "wrong request", "revision", "literal", "field", "window", "ambiguous",
                      "nonblank", "duplicate receipt", "different session", "stop", "revoke", "takeover", "scope",
                      "other task", "late", "expired", "stopped task", "replayed request", "review", "post takeover",
                      "post stop", "post revoke", "post scope", "post field", "lost", "contradiction", "normalized"])
    func oneShot(_ issue: String) async throws {
        try await exercise(issue)
    }

#if DEBUG
    @Test(arguments: ["replacement", "synchronization"], ["success", "lost"])
    func settlementFailure(_ fault: String, _ issue: String) async throws {
        try await exercise(issue, fault: fault)
    }
#endif

    private func exercise(_ issue: String, fault: String? = nil) async throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let request = UUID()
        let original = try await attempt(issue, fault: fault, dir: dir, request: request)
        guard let original, fault != nil || issue == "success" || uncertainEffect(issue) else { return }
        // Reacquire the same journal after releasing the original owner.
        let recovered = try ExecutionBroker(directory: dir)
        let blocked = uncertainEffect(issue) || fault == "replacement"
        #expect(recovered.hasBlockingReceipts == blocked)
        guard case .existing(let receipt) = try recovered.admit(caller: "draft-correction",
            request: request.uuidString, body: original.uuidString) else {
            Issue.record("Reissued a spent correction")
            return
        }
        #expect(receipt.state == (blocked ? .unresolved : .finished))
        if blocked {
            #expect(throws: ExecutionBroker.Failure.self) { try recovered.local("another task") }
        } else {
            recovered.finish(try recovered.local("another task"))
        }
    }

    private func uncertainEffect(_ issue: String) -> Bool {
        issue.hasPrefix("post ") || ["lost", "contradiction", "normalized"].contains(issue)
    }

    private func attempt(_ issue: String, fault: String?, dir: URL, request: UUID) async throws -> UUID? {
        let broker = try ExecutionBroker(directory: dir)
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        let detector = HumanTakeoverDetector(revoking: gate)
        detector.arm()
        let revision = UUID()
        if issue == "replayed request" {
            guard case .accepted(let prior) = try broker.admit(caller: "draft-correction", request: request.uuidString,
                                                               body: "prior") else {
                Issue.record("Missing prior receipt")
                return nil
            }
            broker.finish(prior)
        }
        let generation = try #require(gate.activeRevision)
        let origin = DocumentBlankness.Origin(sessionID: "session", localTaskID: UUID(), revision: generation,
            creationID: "draft-task_1234abcd-0123456789abcdef0123456789abcdef-0001",
            scopeID: UUID(), windowID: 33, draftTaskID: "task_1234abcd")
        let review = DraftReview(id: UUID(), turn: UUID(), task: "task_1234abcd", command: "declined",
            declinedHash: "original".hashValue, fresh: .init(origin: origin, binding: UUID(), generation: 5, fieldRef: 7),
            display: 1, expires: .now + (issue == "expired" ? .milliseconds(500) : .seconds(10)),
            permitExpiry: Date().timeIntervalSince1970 + 10)
        let grant = try broker.local("original")
        try broker.consume(grant, command: review.command, body: Data("original".utf8))
        broker.returned(grant, result: .refused("Declined"))
        let editor = Editor()
        let target = try #require(DraftCorrectionTarget(review: review, broker: broker, grant: grant,
            gate: gate, window: 11, field: 22, read: { after in
                editor.reads += 1
                switch (after, issue) {
                case (false, "stop"), (true, "post stop"): gate.recordStopRequested()
                case (false, "revoke"), (true, "post revoke"): gate.revoke()
                case (false, "scope"), (true, "post scope"): editor.current = false
                case (false, "takeover"), (true, "post takeover"): _ = detector.observeMouseClick(at: .zero)
                case (false, "review"): gate.setReviewWaiting(true)
                case (true, "post field"): editor.fields = [23]
                case (true, "lost"): return nil
                default: break
                }
                return (editor.window, editor.fields, editor.text)
            }, write: { text in
                editor.writes += 1
#if DEBUG
                if let fault {
                    broker.journalFault = fault == "replacement" ? .replacement : .synchronization
                }
#endif
                editor.text = issue == "normalized" ? text.precomposedStringWithCanonicalMapping : text
                return issue != "contradiction"
            }))
        broker.finish(grant, stopped: issue == "stopped task")
        let literal = "private-e\u{301} "
        if issue == "different session" {
            let other = DocumentBlankness.Origin(sessionID: "other", localTaskID: origin.localTaskID,
                revision: generation, creationID: origin.creationID, scopeID: origin.scopeID, windowID: 33,
                draftTaskID: review.task)
            let drift = DraftReview(id: review.id, turn: review.turn, task: review.task, command: review.command,
                declinedHash: review.declinedHash, fresh: .init(origin: other, binding: review.fresh.binding,
                generation: 5, fieldRef: 7), display: 1, expires: review.expires, permitExpiry: review.permitExpiry)
            let comparison = DraftComparison(review: drift, window: 11, field: 22) { (11, [22]) }
            try #require(comparison.consume(literal[...]))
            let mismatch = try #require(comparison.takeMatch())
            #expect(target.take(mismatch, request: UUID(), revision: UUID(), replacement: literal, current: { true }) == nil)
            #expect(editor.writes == 0)
            return nil
        }
        let comparison = DraftComparison(review: review, window: 11, field: 22) { (11, [22]) }
        try #require(comparison.consume(literal[...]))
        let match = try #require(comparison.takeMatch())
        if issue == "stopped task" {
            #expect(target.take(match, request: request, revision: revision, replacement: literal, current: { true }) == nil)
            #expect(editor.writes == 0)
            return nil
        }
        let pending = target.take(match, request: request, revision: revision, replacement: literal,
                                  current: { editor.current })
        let approval = try #require(pending)
        #expect(editor.writes == 0)
        #expect(target.take(match, request: UUID(), revision: revision, replacement: literal, current: { true }) == nil)
        switch issue {
        case "duplicate receipt": broker.returned(grant, result: .success("Contradiction"))
        case "field": editor.fields = [23]
        case "ambiguous": editor.fields.append(22)
        case "window": editor.window = 12
        case "nonblank": editor.text = " "
        case "other task": broker.finish(try broker.local("another"))
        case "late": approval.cancel()
        case "expired": try await Task.sleep(until: match.deadline, clock: .continuous)
        default: break
        }
        let result = approval.answer(id: issue == "wrong card" ? UUID() : approval.id,
            request: issue == "wrong request" ? UUID() : request, revision: issue == "revision" ? UUID() : revision,
            replacement: issue == "literal" ? literal.precomposedStringWithCanonicalMapping : literal,
            approved: issue != "deny")
        let uncertain = uncertainEffect(issue) || fault == "replacement"
        #expect(result == (uncertain ? .uncertain : issue == "success" ? .verified : .notSent))
        #expect(approval.answer(id: approval.id, request: request, revision: revision, replacement: literal, approved: true) == .notSent)
        #expect(editor.writes == (uncertain || issue == "success" ? 1 : 0))
        #expect(broker.hasBlockingReceipts == uncertain)
        #expect(gate.hasUnresolvedWrite == uncertainEffect(issue))
        if fault != nil {
            #expect(throws: ExecutionBroker.Failure.self) { try broker.local("unhealthy") }
        }
        if issue == "success" {
            #expect(editor.reads == 2)
            #expect(editor.text.utf8.elementsEqual(literal.utf8))
        }
        let journal = try Data(contentsOf: dir.appending(path: "receipts.json"))
        #expect(journal.range(of: Data("private-".utf8)) == nil)
        return grant.id
    }
}
