import CryptoKit
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct ExecutionBrokerTests {
    private var directory: URL { URL.temporaryDirectory.appending(path: UUID().uuidString) }

    @Test func lateResultAfterStopCannotSettleTheNextWrite() throws {
        let path = directory
        defer { try? FileManager.default.removeItem(at: path) }
        let broker = try ExecutionBroker(directory: path)
        guard case .accepted(let old) = try broker.admit(caller: "local", request: "1", body: "first") else {
            Issue.record("Expected a grant")
            return
        }
        try broker.consume(old, command: "a", body: Data())
        broker.finish(old, stopped: true)
        broker.returned(old, result: .success("Late result"))
        #expect(broker.status(caller: "local", id: old.id)?.state == .stopped)
        #expect(throws: ExecutionBroker.Failure.revoked) { try broker.consume(old, command: "b", body: Data()) }
        guard case .accepted(let next) = try broker.admit(caller: "local", request: "2", body: "next") else {
            Issue.record("Expected a new grant")
            return
        }
        let text = try JSONDecoder().decode(DesktopAction.self, from:
            Data(#"{"cmd_id":"new","kind":"type","args":{"text":"once"}}"#.utf8))
        try broker.consumeDesktopAction(next, action: text, sessionID: "s", sourceBundle: "editor")
        broker.returned(old, result: .refused("Stale"))
        broker.returned(next, result: .success("Matched"))
        #expect(broker.mayHaveRun(text, sourceBundle: "editor", target: nil))
    }

    @Test func competingOwnersAndWriters() throws {
        let path = directory
        let owner = try ExecutionBroker(directory: path)
        #expect(throws: ExecutionBroker.Failure.unavailable) { try ExecutionBroker(directory: path) }
        for source in ["menu", "speech", "shortcut", "workflow", "routine", "desktop"] {
            guard case .accepted(let grant) = try owner.admit(caller: source, request: "1", body: "goal")
            else { Issue.record("Expected fresh grant"); return }
            #expect(throws: ExecutionBroker.Failure.busy) {
                try owner.admit(caller: "competitor", request: "1", body: "goal")
            }
            try owner.consume(grant, command: "a", body: Data())
            owner.finish(grant, stopped: true)
            #expect(throws: ExecutionBroker.Failure.busy) {
                try owner.admit(caller: "competitor", request: "2", body: "goal")
            }
            owner.returned(grant, result: .refused("Stopped before dispatch"))
            #expect(owner.status(caller: source, id: grant.id)?.state == .stopped)
        }
    }

    @Test(arguments: [0, 1, 2])
    func restart(boundary: Int) throws {
        let path = directory
        var effects = 0
        let grant: ExecutionBroker.Grant
        do {
            let first = try ExecutionBroker(directory: path)
            guard case .accepted(let ticket) = try first.admit(caller: "A", request: "1", body: "private goal")
            else { Issue.record("Not admitted"); return }
            grant = ticket
            if boundary > 0 { try first.consume(ticket, command: "one", body: Data()) }
            if boundary == 2 {
                #expect(throws: ExecutionBroker.Failure.busy) {
                    try first.admit(caller: "paired-B", request: "another", body: "overlap")
                }
                effects += 1
            }
        }
        let second = try ExecutionBroker(directory: path)
        #expect(second.unresolved.map(\.id) == (boundary == 0 ? [] : [grant.id]))
        #expect(second.status(caller: "A", id: grant.id)?.state == (boundary == 0 ? .stopped : .unresolved))
        #expect(second.status(caller: "B", id: grant.id) == nil)
        #expect(throws: ExecutionBroker.Failure.revoked) {
            try second.consume(grant, command: "one", body: Data())
        }
        if case .accepted = try second.admit(caller: "A", request: "1", body: "private goal") { effects += 1 }
        #expect(effects == (boundary == 2 ? 1 : 0))
        if boundary > 0 {
            #expect(second.goalAdmissionStatus(available: true) == "unavailable")
            #expect(throws: ExecutionBroker.Failure.unavailable) {
                try second.admit(caller: "B", request: "fresh", body: "different goal")
            }
            #expect(!second.reconcileInterruptedEdit(grant))
        } else {
            #expect(second.goalAdmissionStatus(available: true) == "available")
        }
        #expect(throws: ExecutionBroker.Failure.conflict) {
            try second.admit(caller: "A", request: "1", body: "changed")
        }
        #expect(try !String(contentsOf: path.appending(path: "receipts.json"), encoding: .utf8).contains("private goal"))
    }

    @Test func interruptedEditProofSettlesOnlyTheStoppedGrant() throws {
        let path = directory
        let owner = try ExecutionBroker(directory: path)
        guard case .accepted(let grant) = try owner.admit(caller: "local", request: "1", body: "edit")
        else { Issue.record("Missing admission"); return }
        try owner.consume(grant, command: "edit", body: Data([1]))
        owner.finish(grant, stopped: true)
        owner.returned(grant, result: .failure("Interrupted"))
        #expect(owner.goalAdmissionStatus(available: true) == "unavailable")
        #expect(owner.reconcileInterruptedEdit(grant))
        #expect(!owner.reconcileInterruptedEdit(grant))
        #expect(owner.status(caller: "local", id: grant.id)?.state == .stopped)
        #expect(owner.goalAdmissionStatus(available: true) == "available")
        #expect(throws: ExecutionBroker.Failure.revoked) {
            try owner.consume(grant, command: "new", body: Data([2]))
        }
    }

    @Test(arguments: [false, true])
    func recordedPartialPlacementReleasesWriterForUndoOnlyWhileCurrent(revoked: Bool) throws {
        let owner = try ExecutionBroker(directory: directory)
        guard case .accepted(let grant) = try owner.admit(caller: "local", request: "placement", body: "move left")
        else { Issue.record("Missing placement admission"); return }
        let authority = LiveExecutionAuthority(mode: .background)
        try #require(authority.admit(detector: nil))
        let revision = try #require(authority.activeRevision)
        try #require(authority.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60))
        try owner.consume(grant, command: "placement", body: Data([1]))
        try #require(authority.commitWrite())
        if revoked { authority.revoke() }
        let result = authority.endCommand(.partialPlacement("Read back partial frame and recorded inverse"))
        #expect(!result.verified && !result.retryable)
        #expect(result.partialChange == !revoked)
        #expect(authority.hasUnresolvedWrite == revoked)
        owner.returned(grant, result: result)
        owner.finish(grant)
        if revoked {
            #expect(throws: ExecutionBroker.Failure.unavailable) {
                try owner.admit(caller: "local", request: "undo", body: "undo")
            }
        } else {
            guard case .accepted = try owner.admit(caller: "local", request: "undo", body: "undo")
            else { Issue.record("Known partial placement blocked the Undo grant"); return }
        }
    }

    private func unresolvedGrant(_ owner: ExecutionBroker) throws -> ExecutionBroker.Grant {
        guard case .accepted(let grant) = try owner.admit(caller: "local", request: "old", body: "private goal") else {
            throw ExecutionBroker.Failure.unavailable
        }
        try owner.consume(grant, command: "private command", body: Data([1]))
        owner.returned(grant, verified: false)
        owner.finish(grant, stopped: true)
        return grant
    }

    @Test func acknowledgmentPersistsUncertaintyWithoutRevivingGrant() throws {
        let path = directory
        let old: ExecutionBroker.Grant
        do {
            let owner = try ExecutionBroker(directory: path)
            old = try unresolvedGrant(owner)
        }
        do {
            let owner = try ExecutionBroker(directory: path)
            let review = try #require(owner.beginUnresolvedIntentReview())
            #expect(review.items.map(\.id) == [old.id])
            #expect(review.items.map(\.commandCount) == [1])
            try owner.acknowledgeUnresolvedIntent(review, manuallyInspected: true)
            #expect(throws: ExecutionBroker.Failure.revoked) {
                try owner.acknowledgeUnresolvedIntent(review, manuallyInspected: true)
            }
        }
        let restarted = try ExecutionBroker(directory: path)
        #expect(restarted.beginUnresolvedIntentReview() == nil)
        #expect(restarted.unresolved.map(\.id) == [old.id])
        guard case .existing(let prior) = try restarted.admit(caller: "local", request: "old", body: "private goal")
        else { Issue.record("Original request was readmitted"); return }
        #expect(prior.state == .unresolved)
        #expect(throws: ExecutionBroker.Failure.revoked) {
            try restarted.consume(old, command: "new", body: Data([2]))
        }
        guard case .accepted(let fresh) = try restarted.admit(caller: "local", request: "new", body: "new goal")
        else { Issue.record("Expected separate new grant"); return }
        #expect(fresh.id != old.id)
    }

    @Test func cancelAndMissingInspectionLeaveBlockInPlace() throws {
        let owner = try ExecutionBroker(directory: directory)
        _ = try unresolvedGrant(owner)
        let cancelled = try #require(owner.beginUnresolvedIntentReview())
        owner.cancelUnresolvedIntentReview(cancelled)
        #expect(throws: ExecutionBroker.Failure.revoked) {
            try owner.acknowledgeUnresolvedIntent(cancelled, manuallyInspected: true)
        }
        let unconfirmed = try #require(owner.beginUnresolvedIntentReview())
        #expect(throws: ExecutionBroker.Failure.revoked) {
            try owner.acknowledgeUnresolvedIntent(unconfirmed, manuallyInspected: false)
        }
        #expect(owner.goalAdmissionStatus(available: true) == "unavailable")
    }

    @Test func rejectsChangedReceiptAndSupersededReview() throws {
        let owner = try ExecutionBroker(directory: directory)
        let grant = try unresolvedGrant(owner)
        let superseded = try #require(owner.beginUnresolvedIntentReview())
        let current = try #require(owner.beginUnresolvedIntentReview())
        // A dismissed older panel must not cancel its replacement.
        owner.cancelUnresolvedIntentReview(superseded)
        #expect(throws: ExecutionBroker.Failure.revoked) {
            try owner.acknowledgeUnresolvedIntent(superseded, manuallyInspected: true)
        }
        #expect(owner.reconcileInterruptedEdit(grant))
        #expect(throws: ExecutionBroker.Failure.revoked) {
            try owner.acknowledgeUnresolvedIntent(current, manuallyInspected: true)
        }
        #expect(owner.status(caller: "local", id: grant.id)?.state == .stopped)
    }

    @Test func stoppedWriteMatchesOnlyTheUnsettledCommand() throws {
        let path = directory
        defer { try? FileManager.default.removeItem(at: path) }
        let broker = try ExecutionBroker(directory: path)
        guard case .accepted(let grant) = try broker.admit(caller: "local", request: "first", body: "draw") else {
            throw ExecutionBroker.Failure.unavailable
        }
        try broker.consume(grant, command: "earlier", body: Data([0]))
        broker.returned(grant, verified: true)
        try broker.consume(grant, command: "line", body: Data([1]))
        let snapshot = try #require(broker.stoppedWrite(grant))
        broker.finish(grant, stopped: true)
        #expect(!broker.matches(snapshot, command: "line"))
        broker.returned(grant, verified: false)
        #expect(broker.matches(snapshot, command: "line"))
        #expect(!broker.matches(snapshot, command: "earlier"))
        #expect(throws: ExecutionBroker.Failure.revoked) {
            try broker.acknowledgeStoppedWrite(snapshot, command: "earlier")
        }
        try #require(broker.reconcileInterruptedEdit(grant))
        #expect(throws: ExecutionBroker.Failure.revoked) {
            try broker.acknowledgeStoppedWrite(snapshot, command: "line")
        }
    }

    @Test func oneAcknowledgmentLeavesUnrelatedReceiptsBlocking() throws {
        let path = directory
        defer { try? FileManager.default.removeItem(at: path) }
        let journal = path.appending(path: "receipts.json")
        let snapshot: ExecutionBroker.StoppedWrite
        let other = UUID()
        do {
            let broker = try ExecutionBroker(directory: path)
            guard case .accepted(let grant) = try broker.admit(caller: "local", request: "one", body: "goal") else {
                throw ExecutionBroker.Failure.unavailable
            }
            try broker.consume(grant, command: "one", body: Data([1]))
            snapshot = try #require(broker.stoppedWrite(grant))
            broker.finish(grant, stopped: true)
            broker.returned(grant, verified: false)
        }
        // Normal admission prevents two simultaneous writers. Seed a second
        // unresolved receipt on disk to exercise the single-receipt boundary.
        var rows = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [Any])
        var extra = try #require(rows[1] as? [String: Any])
        extra["id"] = other.uuidString
        extra["commands"] = []
        rows.append(contentsOf: [other.uuidString, extra])
        try JSONSerialization.data(withJSONObject: rows).write(to: journal)
        let broker = try ExecutionBroker(directory: path)
        try broker.acknowledgeStoppedWrite(snapshot, command: "one")
        #expect(throws: ExecutionBroker.Failure.revoked) {
            try broker.acknowledgeStoppedWrite(snapshot, command: "one")
        }
        #expect(throws: ExecutionBroker.Failure.unavailable) {
            try broker.admit(caller: "local", request: "new", body: "new")
        }
        let review = try #require(broker.beginUnresolvedIntentReview())
        #expect(review.items.map(\.id) == [other])
        try broker.acknowledgeUnresolvedIntent(review, manuallyInspected: true)
        _ = try broker.admit(caller: "local", request: "new", body: "new")
    }

    @Test(arguments: [false, true])
    func stoppedWriteRecoveryAfterBrainRelease(failSave: Bool) throws {
        let path = directory
        defer { try? FileManager.default.removeItem(at: path) }
        do {
            let broker = try ExecutionBroker(directory: path)
            guard case .accepted(let grant) = try broker.admit(caller: "local", request: "first", body: "draw") else {
                throw ExecutionBroker.Failure.unavailable
            }
            try broker.consume(grant, command: "line", body: Data([1]))
            let snapshot = try #require(broker.stoppedWrite(grant))
            broker.finish(grant, stopped: true)
            broker.returned(grant, verified: false)
            if failSave {
                let backup = path.appendingPathExtension("backup")
                try FileManager.default.moveItem(at: path, to: backup)
                defer { try? FileManager.default.moveItem(at: backup, to: path) }
                #expect(throws: ExecutionBroker.Failure.unavailable) {
                    try broker.acknowledgeStoppedWrite(snapshot, command: "line")
                }
            }
            #expect(throws: ExecutionBroker.Failure.unavailable) {
                try broker.admit(caller: "local", request: "next", body: "corrected")
            }
        }
        let restarted = try ExecutionBroker(directory: path)
        let review = try #require(restarted.beginUnresolvedIntentReview())
        try restarted.acknowledgeUnresolvedIntent(review, manuallyInspected: true)
        _ = try restarted.admit(caller: "local", request: "next", body: "corrected")
    }

    @Test func pairedCallerCannotAcknowledgeUnresolvedIntent() throws {
        let owner = try ExecutionBroker(directory: directory)
        let grant = try unresolvedGrant(owner)
        let token = String(repeating: "a", count: 32)
        let port = LocalGoalPort(owner: owner, pairs: [], submit: { _, _ in
            Issue.record("Unexpected paired dispatch")
        }, cancel: { _ in Issue.record("Unexpected paired cancellation") })
        try #require(port.registerScopedToken(token))
        func call(_ operation: String) throws -> [String: String] {
            port.handle(try JSONEncoder().encode(["token": token, "operation": operation,
                "taskID": grant.id.uuidString, "requestID": "fresh", "text": "goal",
                "manuallyInspected": "true"]))
        }
        #expect(try call("acknowledge") == ["error": "Unsupported"])
        #expect(try call("cancel") == ["error": "Unknown task"])
        #expect(try call("submit") == ["error": "Read-only"])
        #expect(owner.goalAdmissionStatus(available: true) == "unavailable")
    }

    @Test func pairedClients() throws {
        let owner = try ExecutionBroker(directory: directory)
        let a = String(repeating: "a", count: 32), b = String(repeating: "b", count: 32)
        let keys = [a,b].map { SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined() }
        var grants = [ExecutionBroker.Grant]()
        var cancelled = [UUID]()
        let port = LocalGoalPort(owner: owner, pairs: Set(keys), submit: { grant, _ in grants.append(grant) },
                                 cancel: { cancelled.append($0) })
        func call(_ token: String, _ operation: String = "submit", _ id: String = "", text: String = "goal") throws -> [String: String] {
            port.handle(try JSONEncoder().encode(["token": token, "operation": operation, "taskID": id,
                                                   "requestID": "one", "text": text]))
        }
        #expect(try call(a, "availability") == ["status": "available"])
        #expect(try call("unpaired", "availability") == ["error": "Unpaired"])
        #expect(grants.isEmpty && cancelled.isEmpty)
        #expect(try call(a, text: "my password is blue horse 42") == ["error": RequestGuard.refusal])
        #expect(grants.isEmpty && cancelled.isEmpty)
        #expect(try call(a, "availability") == ["status": "available"])
        let first = try call(a)
        #expect(try call(b, "availability") == ["status": "busy"])
        let id = try #require(first["task_id"])
        #expect(try call(a) == first)
        #expect(try call(a, text: "changed")["error"] == "Request conflict")
        #expect(try call(b)["error"] == "Busy")
        #expect(try call(b, "status", id) == call(b, "status", UUID().uuidString))
        #expect(try call(b, "cancel", id)["error"] == "Unknown task")
        #expect(cancelled.isEmpty && grants.count == 1)
        #expect(try call(a, "status", id) == first)
        #expect(try call("unpaired")["error"] == "Unpaired")
        let grant = grants[0]
        try owner.consume(grant, command: "one", body: Data())
        owner.returned(grant, verified: true)
        #expect(throws: ExecutionBroker.Failure.revoked) { try owner.consume(grant, command: "one", body: Data()) }
        #expect(throws: ExecutionBroker.Failure.conflict) { try owner.consume(grant, command: "one", body: Data([1])) }
        #expect(throws: ExecutionBroker.Failure.revoked) { try owner.consume(grant, command: "alias", body: Data()) }
        _ = try call(a, "cancel", id)
        #expect(cancelled == [grant.id])
        owner.finish(grant, stopped: true)
        #expect(throws: ExecutionBroker.Failure.busy) {
            try owner.admit(caller: "local", request: "preview", body: "test", available: false)
        }
        let secondID = try #require(call(b)["task_id"])
        #expect(secondID != id)
        #expect(try call(a)["status"] == "stopped")

        // Scoped session tokens can be added and revoked independently of static pairs.
        let scoped = LocalGoalPort.generateScopedToken()
        #expect(!port.registerScopedToken("too-short"))
        #expect(try call(scoped, "availability") == ["error": "Unpaired"])
        #expect(port.registerScopedToken(scoped))
        #expect(!port.registerScopedToken(b))
        #expect(try call(scoped, "availability") == ["status": "busy"])
        #expect(try call(scoped, "cancel", secondID)["error"] == "Unknown task")
        port.revokeScopedToken(scoped)
        #expect(cancelled == [grant.id])
        let second = try #require(grants.last)
        #expect(second.id.uuidString == secondID)
        owner.finish(second)
        #expect(port.registerScopedToken(scoped))
        #expect(try call(scoped, "availability") == ["status": "available"])
        let scopedID = try #require(call(scoped)["task_id"])
        port.revokeScopedToken(scoped)
        #expect(cancelled.last?.uuidString == scopedID)
        #expect(try call(scoped, "availability") == ["error": "Unpaired"])
    }

    @Test func concurrentCallersNeverQueue() async throws {
        let owner = try ExecutionBroker(directory: directory)
        let callers = ["menu", "desktop", "speech", "shortcut", "routine", "paired-a", "paired-b"]
        let attempts = callers.map { caller in
            Task { @MainActor in
                do {
                    _ = try owner.admit(caller: caller, request: "same", body: "goal")
                    return true
                } catch ExecutionBroker.Failure.busy { return false }
            }
        }
        var accepted = 0
        for attempt in attempts where try await attempt.value { accepted += 1 }
        #expect(accepted == 1)
    }

    @Test func failedCommitDisablesInput() throws {
        let path = directory
        let owner = try ExecutionBroker(directory: path)
        guard case .accepted(let grant) = try owner.admit(caller: "a", request: "first", body: "goal")
        else { Issue.record("Missing admission"); return }
        let journal = path.appending(path: "receipts.json")
        try FileManager.default.moveItem(at: journal, to: path.appending(path: "original"))
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
        #expect(throws: ExecutionBroker.Failure.unavailable) {
            try owner.consume(grant, command: "one", body: Data())
        }
        owner.finish(grant)
        #expect(throws: ExecutionBroker.Failure.unavailable) {
            try owner.admit(caller: "b", request: "second", body: "goal")
        }
    }

    @Test func restartNeverAliasesPreviousClientTask() throws {
        let path = directory
        let old: UUID
        do {
            let first = try ExecutionBroker(directory: path)
            guard case .accepted(let grant) = try first.admit(caller: "a", request: "1", body: "goal")
            else { Issue.record("Missing admission"); return }
            old = grant.id
            first.finish(grant)
        }
        let second = try ExecutionBroker(directory: path)
        guard case .accepted(let grant) = try second.admit(caller: "b", request: "1", body: "goal")
        else { Issue.record("Missing admission"); return }
        #expect(old != grant.id)
        #expect(second.status(caller: "a", id: old)?.state == .finished)
        #expect(second.status(caller: "b", id: old) == nil)
        #expect(second.status(caller: "a", id: grant.id) == nil)
    }

    @Test func corruptJournalFailsClosed() throws {
        let path = directory
        _ = try ExecutionBroker(directory: path)
        try Data([1]).write(to: path.appending(path: "receipts.json"))
        #expect(throws: (any Error).self) { try ExecutionBroker(directory: path) }
    }
}
