import CryptoKit
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct ExecutionBrokerTests {
    private var directory: URL { URL.temporaryDirectory.appending(path: UUID().uuidString) }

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
            if boundary == 2 { effects += 1 }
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
