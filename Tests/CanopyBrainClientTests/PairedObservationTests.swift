import Darwin
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct PairedObservationTests {
    private struct SlowScan: Sendable {
        let start = AsyncStream<Void>.makeStream()
        let resume = DispatchSemaphore(value: 0)

        func read() async throws {
            try await PairedObservationRead.run {
                #expect(!Thread.isMainThread)
                start.continuation.yield(())
                start.continuation.finish()
                guard resume.wait(timeout: .now() + .seconds(2)) == .success else {
                    throw PairedObservationRefusal.notAllowed
                }
            }
        }

        func waitForStart() async {
            for await _ in start.stream { return }
        }
    }

    @MainActor
    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let owner: ExecutionBroker
        lazy var port = LocalGoalPort(owner: owner, submit: { [weak self] grant, _ in self?.grant = grant },
                                      cancel: { _ in })
        let token = String(repeating: "a", count: 32)
        let peer = PairedObservationPeer(auditIdentity: Data([1]))
        var grant: ExecutionBroker.Grant?
        var readCount = 0

        init() throws {
            owner = try ExecutionBroker(directory: directory)
            try #require(port.registerScopedToken(token))
        }

        func submit(requestID: String = "new") throws -> String {
            let frame = try JSONEncoder().encode(["token": token, "operation": "submit", "requestID": requestID,
                                                  "text": "Open the editor"])
            let reply = port.handle(frame, peer: peer)
            return try #require(reply["task_id"])
        }

        func allow() async throws -> UUID {
            _ = try await observe(UUID().uuidString)
            let id = try #require(port.observationConsent.agents.first?.id)
            port.observationConsent.setAllowed(true, for: id)
            return id
        }

        func observe(_ id: String, token: String? = nil, peer: PairedObservationPeer? = nil,
                     operation: String = "observe_task") async throws -> [String: Any] {
            let frame = try JSONEncoder().encode(["token": token ?? self.token, "operation": operation, "taskID": id])
            var bytes = Data()
            await port.respond(to: frame, peer: peer ?? self.peer) { response, _ in bytes = response }
            return try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        }
    }

    @Test func defaultOffAndCopiedCredentialCannotObserve() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let task = try fixture.submit()
        fixture.port.prepareObservation = { _, rawID, _ in
            fixture.readCount += 1
            return .init(payload: .init(taskID: rawID, steps: []), isCurrent: { true }, record: { _ in true })
        }
        let unpaired = try await fixture.observe(task, token: String(repeating: "q", count: 32))
        #expect(unpaired["error_code"] as? String == "not_allowed")
        let denied = try await fixture.observe(task)
        #expect(denied["error_code"] as? String == "not_allowed")
        let granted = try await fixture.allow()
        var dropped: [UUID] = []
        fixture.port.observationGrantDropped = { dropped.append($0) }
        let copied = try await fixture.observe(task, peer: .init(auditIdentity: Data([2])))
        #expect(copied["error_code"] as? String == "not_allowed")
        #expect(fixture.readCount == 0)
        // The other process gets its own row, off; the old grant is gone for both.
        #expect(dropped == [granted])
        let replaced = try #require(fixture.port.observationConsent.agents.first)
        #expect(fixture.port.observationConsent.agents.count == 1)
        #expect(replaced.id != granted)
        #expect(!replaced.allowed)
        let stale = try await fixture.observe(task)
        #expect(stale["error_code"] as? String == "not_allowed")
        #expect(fixture.readCount == 0)
        // Only a fresh approval of the process now asking restores access.
        _ = try await fixture.allow()
        let own = try await fixture.observe(task)
        #expect(own["task_id"] as? String == task)
        #expect(own["observation_version"] as? Int == 1)
        #expect(own["untrusted"] as? Bool == true)
        #expect(own["steps"] as? [[String: String]] == [])
        #expect(own["result"] is NSNull)
        #expect(fixture.readCount == 1)
    }

    @Test func observationRateIsLimitedPerPair() throws {
        let consent = PairedObservationConsent()
        let peer = PairedObservationPeer(auditIdentity: Data([1]))
        consent.registerPeer(peer, caller: "paired")
        consent.setAllowed(true, for: try #require(consent.agents.first?.id))
        let now = ContinuousClock.now
        #expect(consent.begin(caller: "paired", peer: peer, now: now) != nil)
        #expect(consent.begin(caller: "paired", peer: peer, now: now + .milliseconds(999)) == nil)
        #expect(consent.begin(caller: "paired", peer: peer, now: now + .seconds(1)) != nil)
    }

    @Test func auditPairingLabelMatchesConsentAfterRestartInDifferentOrder() throws {
        let peers = [PairedObservationPeer(auditIdentity: Data([1])), .init(auditIdentity: Data([2]))]
        let callers = ["abcd1234abcdef", "abcd4321abcdef"]
        func labels(order: [Int]) throws -> [String] {
            let consent = PairedObservationConsent()
            for index in order { consent.registerPeer(peers[index], caller: callers[index]) }
            let displayed = consent.agents
            for agent in displayed { consent.setAllowed(true, for: agent.id) }
            return try callers.indices.map { index in
                let permit = try #require(consent.begin(caller: callers[index], peer: peers[index], now: .now))
                #expect(displayed.first { $0.id == permit.agentID }?.label == permit.agentLabel)
                return permit.agentLabel
            }
        }
        #expect(try labels(order: [0, 1]) == labels(order: [1, 0]))
    }

    @Test func nativeWindowPolicyDistinguishesPrivateWindowsAndSecureFields() {
        #expect(WindowCaptureScope.pairedWindowRestriction(
            role: "AXWindow", subrole: "", title: "Private Browsing", description: ""
        ) == .privateWindow)
        #expect(WindowCaptureScope.pairedWindowRestriction(
            role: "AXWindow", subrole: "", title: "Ｐｒｉｖａｔｅ Browsing", description: ""
        ) == .privateWindow)
        #expect(WindowCaptureScope.pairedWindowRestriction(
            role: "AXTextField", subrole: "AXSecureTextField", title: "", description: ""
        ) == .secretOnScreen)
        #expect(WindowCaptureScope.pairedWindowRestriction(
            role: "AXButton", subrole: "", title: "Save", description: ""
        ) == nil)
    }

    @Test func unknownTaskIsRefusedBeforeReadingAnything() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        _ = try fixture.submit()
        _ = try await fixture.allow()
        fixture.port.prepareObservation = { _, _, _ in
            Issue.record("Observation tried to read a task that the agent did not start")
            throw PairedObservationRefusal.notAllowed
        }
        let result = try await fixture.observe(UUID().uuidString)
        #expect(result["error_code"] as? String == "task_unavailable")
        #expect(result["steps"] == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func revokeAndRestoreDuringReadInvalidatesOldPermit(privateWindow: Bool) async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let task = try fixture.submit()
        let id = try await fixture.allow()
        let scan = SlowScan()
        fixture.port.prepareObservation = { _, rawID, _ in
            try await scan.read()
            if privateWindow { throw PairedObservationRefusal.privateWindow }
            return .init(payload: .init(taskID: rawID, description: "Never released"),
                         isCurrent: { true }, record: { _ in Issue.record("Unexpected audit"); return true })
        }
        let reading = Task {
            let outcome = try await fixture.observe(task, operation: "describe_window")
            return (outcome["error_code"] as? String, outcome["description"] == nil)
        }
        await scan.waitForStart()
        fixture.port.observationConsent.setAllowed(false, for: id)
        fixture.port.observationConsent.setAllowed(true, for: id)
        scan.resume.signal()
        let (code, withheld) = try await reading.value
        #expect(code == "not_allowed")
        #expect(withheld)
    }

    @Test(.timeLimit(.minutes(1))) func lateReplyAfterStopHasNoAuditOrPayload() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let task = try fixture.submit()
        _ = try await fixture.allow()
        let grant = try #require(fixture.grant)
        let scan = SlowScan()
        fixture.port.prepareObservation = { _, rawID, _ in
            try await scan.read()
            return .init(payload: .init(taskID: rawID, steps: []), isCurrent: { true },
                         record: { _ in Issue.record("Unexpected audit"); return true })
        }
        let reading = Task {
            let outcome = try await fixture.observe(task)
            return (outcome["error_code"] as? String, outcome["steps"] == nil)
        }
        await scan.waitForStart()
        fixture.owner.finish(grant, stopped: true)
        scan.resume.signal()
        let (code, withheld) = try await reading.value
        #expect(code == "task_unavailable")
        #expect(withheld)
    }

    @Test(arguments: [false, true])
    func secretOrFailedAuditWithholdsTheWholeReply(secret: Bool) async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let task = try fixture.submit()
        _ = try await fixture.allow()
        fixture.port.prepareObservation = { _, rawID, _ in
            let step = PairedObservationPayload.Step(summary: secret ? "Pass" : "Open editor",
                                                     result: secret ? "word 4821" : "Checked")
            return .init(payload: .init(taskID: rawID, steps: [step]), isCurrent: { true },
                         record: { _ in fixture.readCount += 1; return false })
        }
        let outcome = try await fixture.observe(task)
        #expect(outcome["error_code"] as? String == (secret ? "sensitive_task" : "not_allowed"))
        #expect(outcome["steps"] == nil)
        #expect(fixture.readCount == (secret ? 0 : 1))
    }

    @Test(arguments: [true, false])
    func windowPrivacyAndScopeAreRecheckedBeforeDelivery(privateWindow: Bool) async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let task = try fixture.submit()
        _ = try await fixture.allow()
        fixture.port.prepareObservation = { _, rawID, _ in
            if privateWindow { throw PairedObservationRefusal.privateWindow }
            await Task.yield()
            return .init(payload: .init(taskID: rawID, description: "Save button"),
                         isCurrent: { false }, record: { _ in Issue.record("Unexpected audit"); return true })
        }
        let outcome = try await fixture.observe(task, operation: "describe_window")
        #expect(outcome["error_code"] as? String == (privateWindow ? "private_window" : "task_unavailable"))
        #expect(outcome["description"] == nil)
    }

    @Test func oversizedReplyIsRefusedBeforeAudit() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let task = try fixture.submit()
        _ = try await fixture.allow()
        fixture.port.prepareObservation = { _, rawID, _ in
            .init(payload: .init(taskID: rawID, description: String(repeating: "control ", count: 300)),
                  isCurrent: { true }, record: { _ in Issue.record("Unexpected audit"); return true })
        }
        let outcome = try await fixture.observe(task, operation: "describe_window")
        #expect(outcome["error_code"] as? String == "not_allowed")
        #expect(outcome["description"] == nil)
    }

    @Test(arguments: [true, false])
    func windowClosesTheAgentsNextGateEvenIfTheWriteFails(writeSucceeds: Bool) async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let first = try #require(UUID(uuidString: fixture.submit()))
        let firstGrant = try #require(fixture.grant)
        #expect(!fixture.port.agentMayHaveRead(first))
        _ = try await fixture.allow()
        fixture.port.prepareObservation = { _, rawID, _ in
            .init(payload: .init(taskID: rawID, description: "Save button"),
                  isCurrent: { true }, record: { _ in true })
        }
        let request = try JSONEncoder().encode(["token": fixture.token, "operation": "describe_window",
                                                "taskID": first.uuidString])
        var received: Data?
        var handedOver = false
        await fixture.port.respond(to: request, peer: fixture.peer) { bytes, delivery in
            #expect(delivery?.view == .window)
            #expect(fixture.port.agentMayHaveRead(first))
            handedOver = true
            if writeSucceeds { received = bytes }
        }
        #expect(handedOver)
        if let received {
            let payload = try #require(JSONSerialization.jsonObject(with: received) as? [String: Any])
            #expect(payload["description"] as? String == "Save button")
        }
        #expect((received != nil) == writeSucceeds)
        fixture.owner.finish(firstGrant)
        let next = try #require(UUID(uuidString: fixture.submit(requestID: "next")))
        #expect(fixture.port.agentMayHaveRead(next))
    }

    @Test func nonReadingSocketCannotBlockOwnerAndHasABoundedWrite() async throws {
        var descriptors = [Int32](repeating: -1, count: 2)
        let pair = descriptors.withUnsafeMutableBufferPointer { socketpair(AF_UNIX, SOCK_STREAM, 0, $0.baseAddress) }
        try #require(pair == 0)
        defer { close(descriptors[1]) }
        var buffer: Int32 = 1024
        let resized = setsockopt(descriptors[0], SOL_SOCKET, SO_SNDBUF, &buffer,
                                socklen_t(MemoryLayout.size(ofValue: buffer)))
        try #require(resized == 0)
        let reply = LocalGoalReply(FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true))
        let started = ContinuousClock.now
        await withCheckedContinuation { continuation in
            reply.send(Data(repeating: 65, count: 1_048_576)) {
                #expect(!Thread.isMainThread)
                continuation.resume()
            }
            #expect(started.duration(to: .now) < .milliseconds(400))
        }
        #expect(started.duration(to: .now) < .seconds(2))
    }

    @Test func pairedAgentCannotApproveChangeConsentOrWidenAccess() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let task = try fixture.submit()

        let forbiddenOps = [
            "approve", "confirm", "answer", "grant", "deny",
            "set_consent", "enable_observation", "allow_observation", "revoke_observation",
            "share_window", "set_mode", "set_pace", "set_cursor_speed",
            "register_token", "pair", "revoke", "widen_access", "change_settings",
        ]
        for op in forbiddenOps {
            let frame = try JSONEncoder().encode([
                "token": fixture.token, "operation": op, "taskID": task,
                "approved": "true", "consent": "true", "allowed": "true", "mode": "drive",
            ])
            let handled = fixture.port.handle(frame, peer: fixture.peer)
            #expect(handled["error"] == "Unsupported", Comment(rawValue: op))
            var bytes = Data()
            await fixture.port.respond(to: frame, peer: fixture.peer) { response, _ in bytes = response }
            let reply = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            #expect(reply["error"] as? String == "Unsupported", Comment(rawValue: op))
        }
        // Consent remains strictly off after every escalation attempt.
        #expect(fixture.port.observationConsent.agents.allSatisfy { !$0.allowed })
        let denied = try await fixture.observe(task)
        #expect(denied["error_code"] as? String == "not_allowed")

        // A second paired agent cannot observe or cancel the first agent's task.
        let otherToken = String(repeating: "b", count: 32)
        let otherPeer = PairedObservationPeer(auditIdentity: Data([9]))
        try #require(fixture.port.registerScopedToken(otherToken))
        let cancelFrame = try JSONEncoder().encode([
            "token": otherToken, "operation": "cancel", "taskID": task,
        ])
        #expect(fixture.port.handle(cancelFrame, peer: otherPeer)["error"] == "Unknown task")
        let statusFrame = try JSONEncoder().encode([
            "token": otherToken, "operation": "status", "taskID": task,
        ])
        #expect(fixture.port.handle(statusFrame, peer: otherPeer)["error"] == "Unknown task")
        _ = try await fixture.allow()
        let crossObserve = try await fixture.observe(task, token: otherToken, peer: otherPeer)
        #expect(crossObserve["error_code"] as? String == "not_allowed")
    }
}
