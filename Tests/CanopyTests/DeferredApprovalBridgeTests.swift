#if DEBUG
import Foundation
import Testing
@testable import CanopyBrainClient
@testable import Canopy

@MainActor
@Suite(.serialized)
struct DeferredApprovalBridgeTests {
    nonisolated private static let python = ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"]
    nonisolated private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    nonisolated private static let paired = FileManager.default.fileExists(
        atPath: root.appending(path: "brain/tests/test_deferred_bridge.py").path)
    private enum Failure: Error { case missingControl, noAction }

    /// Exercise the real decoded token in policy only. No broker or effect callback.
    private func checkClock(_ permit: DispatchPermitToken, issued: Double,
                            context: ApprovalSession.Context, rounded: Bool = false) throws {
        let lower = issued - 0.0001, upper = issued + 0.0001
        if !rounded { #expect(permit.issuedAt == issued) }
        let cases: [(Double, Double, Bool, Bool)] = rounded ? [(lower, upper, false, false)] : [
            (lower, upper, true, false),
            (issued, upper, true, false),
            (lower, issued, true, false),
            (issued, issued, true, false),
            (issued.nextUp, issued.nextUp, false, false),
            (issued.nextDown, issued.nextDown, false, false),
            (issued, permit.expiresAt, false, false),
            (issued, issued, false, true)
        ]
        for (start, end, allowed, expireDuringValidation) in cases {
            var wall = start
            var pending: UUID?
            var validations = 0, effects = 0
            var answers: [ApprovalAnswer] = []
            let settlement = ApprovalSession.Settlement(owner: context)
            try #require(settlement.accept(.deferred(.refused("Wait"))))
            let session = try #require(ApprovalSession(reviewing: context, mode: .timed,
                settlement: settlement, current: { context }, requestFresh: { _, id in pending = id },
                wallTime: { wall }, decision: { _, answer in
                    answers.append(answer)
                    if answer == .allowed { effects += 1 }
                }))
            session.becameVisible()
            session.read(length: 100, seenTo: 100, visible: 100)
            session.respond("yes", for: try #require(session.responseID))
            wall = end
            let request = try #require(pending)
            for _ in 0..<2 {
                session.complete(request, action: context, permit: permit) { _, _ in
                    validations += 1
                    if expireDuringValidation { wall = permit.expiresAt }
                    return true
                }
                #expect(answers == [allowed ? .allowed : .withdrawn])
                #expect(validations == (allowed || expireDuringValidation ? 1 : 0))
                #expect(effects == (allowed ? 1 : 0))
            }
        }
    }

    private func checkWireClocks(_ fixtures: [String: String], context: ApprovalSession.Context) throws {
        for (name, issued, rounded) in [("down", 1700000000.0003, 1700000000.0),
                                        ("up", 1700000000.0007, 1700000000.001)] {
            for legacy in [false, true] {
                let key = name + (legacy ? "Rounded" : "Exact")
                let json = try #require(fixtures[key])
                guard case .execute(let action) = BrainServerEvent.parse(jsonString: json,
                                                                        expectedSession: context.session)
                else { throw Failure.noAction }
                let token = try #require(action.permit)
                #expect(action.id == key && token.cmdID == key)
                #expect(token.issuedAt == (legacy ? rounded : issued))
                #expect(token.expiresAt == rounded + 35)
                try checkClock(token, issued: issued, context: context, rounded: legacy)
            }
        }
    }

    /// Synchronous parser and policy path, independent of the Python process and control pipe.
    @Test func immediateClockBoundaries() throws {
        let context = ApprovalSession.Context(question: UUID(), task: UUID(), session: "fixture",
            command: "original", permit: "retired", turn: UUID(), generation: 1, authority: UUID(),
            revision: 1, action: Data("type".utf8),
            classification: .init(kind: .type, privacy: .nonprivate, count: 1),
            card: .init(situation: .type("fixture", isPrivate: false), app: "Fixture"),
            target: .init(bundleID: "test.notes", pid: 101, windowID: 41,
                          windowBounds: CGRect(x: 0, y: 0, width: 400, height: 300),
                          displayID: 1, captureGeneration: 2),
            object: UUID(), contents: Data("fixture".utf8),
            scope: .init(captureGeneration: 2, windowID: 41, displayID: 1))
        var fixtures: [String: String] = [:]
        for (name, precise, rounded, expiry) in [
            ("down", "1700000000.0003", "1700000000.000", "1700000035.000"),
            ("up", "1700000000.0007", "1700000000.001", "1700000035.001")
        ] {
            for (suffix, issued) in [("Exact", precise), ("Rounded", rounded)] {
                let id = name + suffix
                fixtures[id] = """
                {"type":"action.execute","session":"fixture","data":{
                  "cmd_id":"\(id)","kind":"type","args":{"text":"fixture"},
                  "permit":{"cmd_id":"\(id)","permit_id":"fresh","session_id":"fixture",
                    "target_app":"test.notes","frame_seq":2,"signature":"fixture",
                    "window_id":41,"display_id":1,"capture_generation":2,
                    "issued_at":\(issued),"expires_at":\(expiry)}}}
                """
            }
        }
        try checkWireClocks(fixtures, context: context)
    }

    @Test(.enabled(if: python != nil && paired, "Requires the paired Brain test owner and Python environment"),
          arguments: ["remoteVeto", "repeatWait", "replacementSelection", "replacementBytes",
                      "disconnect", "wrongTask", "wrongPermit", "wrongCommand", "wrongRequest",
                      "wrongSession", "staleQuestion", "missing", "valid", "replacement",
                      "selection", "stop", "task", "edit", "lost", "proof", "lateStop",
                      "decline", "stale", "clean", "edit_stamp", "appended_to", "postCommit"])
    func loopback(_ scenario: String) async throws {
        let root = Self.root
        let scratch = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let token = BrainProcessManager.generateOwnerToken()
        let server = Process(), controls = Pipe()
        let log = scratch.appending(path: "owner")
        try Data().write(to: log)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        server.standardOutput = output
        server.standardInput = controls
        server.currentDirectoryURL = scratch
        server.environment = ["HOME": scratch.path, "CANOPY_OWNER_TOKEN": token,
                              "PYTHONPATH": root.appending(path: "brain/src").path]
        server.executableURL = URL(fileURLWithPath: try #require(Self.python))
        server.arguments = ["-B", "-s", root.appending(path: "brain/tests/swift_deferred_loopback.py").path, scenario]
        try server.run()
        defer { if server.isRunning { server.terminate() } }
        var index = 0
        func next() async throws -> [String: String] {
            let limit = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < limit {
                let lines = try Data(contentsOf: log).split(separator: 10, omittingEmptySubsequences: false)
                if lines.count > index + 1 {
                    defer { index += 1 }
                    return try JSONDecoder().decode([String: String].self, from: Data(lines[index]))
                }
                if !server.isRunning { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw Failure.missingControl
        }
        func signal(_ value: String) throws {
            try controls.fileHandleForWriting.write(contentsOf: Data((value + "\n").utf8))
        }
        let startup = try await next()
        let port = try #require(UInt16(startup["port"] ?? ""))
        let url = try #require(URL(string: "ws://127.0.0.1:\(port)/v1/session"))
        let gate = LiveExecutionAuthority(mode: .drive)
        let admitted = gate.admit(startMonitor: { { true } })
        try #require(admitted)
        let client = BrainConnection(url: url, ownerToken: token, authority: gate)
        try await client.connect(mode: .drive, driveConsent: true, reportTaskStarts: true,
                                 generalActions: true, localOnly: true, integrationMode: .canopyUsesPlanner)
        let sid = await client.sessionID
        let session = try #require(sid)
        let revision = try #require(gate.activeRevision)
        let app = "com.apple.finder"
        let binding = CaptureGrantBinding(captureGeneration: 2, windowID: 41, displayID: 1)
        let probe = try await client.claimApprovalProbe(directory: scratch.appending(path: "broker"),
                                                        bundle: app, binding: binding)
        defer { probe.close() }
        do {
            _ = try await client.claimApprovalProbe(directory: scratch, bundle: app, binding: binding)
            Issue.record("Duplicate owner")
        } catch is CancellationError {}
        let field = AXElementSnapshot(ref: 1, role: "AXTextField", label: "Draft", frame: [1, 2, 3, 4], focused: true)
        let observation = DesktopObservation(bundleID: app, elements: [field], scopeID: UUID())
        func observe(_ after: String? = nil) async throws {
            try await client.sendAXElements([field], activeApp: app, after: after, binding: binding,
                                            observation: observation)
        }
        let stream = await client.eventStream()
        func finish() async throws {
            await client.stopAndDisconnect(preservingTask: true)
            let limit = ContinuousClock.now + .seconds(5)
            while server.isRunning && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
            try #require(!server.isRunning)
            #expect(server.terminationStatus == 0)
        }
        func terminalStatus() async throws -> String {
            for await event in stream {
                if case .taskUpdated(let value, _) = event.lifecycleEvent { return value }
            }
            throw Failure.noAction
        }
        func command() async throws -> DesktopAction {
            for await event in stream {
                switch event {
                case .execute(let action): return action
                case .error(let reason): throw BrainProtocolError.invalidEnvelope(reason)
                case .disconnected, .taskUpdated: throw Failure.noAction
                default: continue
                }
            }
            throw Failure.noAction
        }
        try await observe()
        try await client.sendTextRequest("Write a reply")
        let action = try await command()
        let bound = try await next()
        let question = try #require(UUID(uuidString: bound["question"] ?? ""))
        let permit = try #require(action.permit)
        try #require(bound["session"] == session && bound["command"] == action.id &&
                     bound["permit"] == permit.permitID && bound["task"]?.isEmpty == false)
        try await observe(action.id)
        if scenario == "decline" {
            let refusal = try #require(probe.decline(action))
            try await client.sendActionResult(id: action.id, result: refusal)
            let status = try await terminalStatus()
            #expect(status != "completed")
            #expect(probe.permitConsumes == 1 && probe.brokerConsumes == 1 && probe.effects == 0)
            try await finish()
            return
        }
        let replacement = scenario.hasPrefix("replacement")
        let before = Data("old".utf8)
        let context = ApprovalSession.Context(question: question, task: UUID(), session: session,
            command: action.id, permit: permit.permitID, turn: UUID(), generation: 1, authority: UUID(),
            revision: revision, action: try #require(DeferredCommandProbe.content(of: action)),
            classification: .init(kind: replacement ? .replace(before: before) : .type, privacy: .nonprivate, count: 1),
            card: .init(situation: replacement ? .replace(before: "old", after: "fixture")
                : .type("fixture", isPrivate: false), app: "Fixture"),
            target: .init(bundleID: app, pid: 101, windowID: 41,
                          windowBounds: CGRect(x: 0, y: 0, width: 400, height: 300),
                          displayID: 1, captureGeneration: 2),
            object: UUID(), contents: Data("fixture".utf8), scope: binding)
        var selection = NSRange(location: 0, length: replacement ? 3 : 0)
        var fieldBytes = before
        var taskID = try #require(bound["task"])
        var lost = false
        func snapshot() -> DeferredApprovalBridge.Snapshot {
            .init(context: context, taskID: taskID, field: fieldBytes, selection: selection)
        }
        let bridge = DeferredApprovalBridge(original: snapshot(), current: { lost ? nil : snapshot() }, authority: gate, commands: probe)
        defer { bridge.withdraw() }
        var now = ContinuousClock.now
        var samples: [Double] = []
        try #require(bridge.deferOriginal(action, raw: .refused("Wait"), mode: .timed, wallTime: {
            let value = Date().timeIntervalSince1970
            samples.append(value)
            return value
        }, now: { now }))
        #expect(!bridge.deferOriginal(action, raw: .refused("Wait"), mode: .timed))
        #expect(probe.rejectsReplay())
        #expect(probe.permitConsumes == 1 && probe.brokerConsumes == 1 && probe.effects == 0)
        try signal("clean " + action.id)
        try await client.sendDeferredResult()
        do {
            try await client.sendDeferredResult()
            Issue.record("Duplicate deferred receipt")
        } catch is CancellationError {}
        let waiting = try await next()
        try #require(waiting["waiting"] == bound["question"])
        let review = try #require(bridge.review)
        let stale = try #require(review.responseID)
        review.respond("yes", for: stale)
        #expect(review.isWaiting && bridge.request == nil && probe.effects == 0)
        try signal("continue " + question.uuidString.lowercased())
        let refresh = try await next()
        let refreshID = try #require(refresh["refresh"])
        if scenario == "stale" {
            try await client.sendAXElements([field], activeApp: app, after: refreshID,
                binding: .init(captureGeneration: 1, windowID: 41, displayID: 1), observation: observation)
            let status = try await terminalStatus()
            #expect(status != "completed")
            bridge.withdraw()
            try await observe(refreshID)
            for await event in stream {
                if case .error = event { break }
                if case .execute = event { Issue.record("Replayed stale refresh") }
            }
            #expect(bridge.request == nil && probe.effects == 0)
            try await finish()
            return
        }
        try await observe(refreshID)
        let asked = try await next()
        var fresh = try #require(asked["new_question"])
        let accepted = try JSONDecoder().decode(DeferredApprovalBridge.Binding.self,
                                                from: JSONEncoder().encode(asked))
        var freshID = try #require(UUID(uuidString: fresh))
        for key in ["task", "permit"] {
            var wrong = asked
            wrong[key] = "different"
            let mismatch = try JSONDecoder().decode(DeferredApprovalBridge.Binding.self,
                                                     from: JSONEncoder().encode(wrong))
            #expect(!bridge.refreshed(mismatch, question: freshID))
        }
        #expect(!bridge.refreshed(accepted, question: question))
        try #require(bridge.refreshed(accepted, question: freshID))
        #expect(!bridge.refreshed(accepted, question: freshID))
        #expect(bridge.request == nil && probe.effects == 0)
        #expect(probe.permitConsumes == 1 && probe.brokerConsumes == 1)
        if scenario == "repeatWait" {
            let first = try #require(review.responseID)
            now += .seconds(4)
            review.respond("wait", for: first)
            try signal("wait " + fresh)
            #expect(review.isWaiting && review.secondsLeft == 6)
            now += .seconds(96)
            try signal("continue " + question.uuidString.lowercased())
            let again = try await next()
            let nonce = try #require(again["refresh"])
            try #require(nonce != refreshID)
            try await observe(nonce)
            let secondAsk = try await next()
            #expect(!bridge.refreshed(accepted, question: freshID))
            fresh = try #require(secondAsk["new_question"])
            freshID = try #require(UUID(uuidString: fresh))
            let repeated = try JSONDecoder().decode(DeferredApprovalBridge.Binding.self,
                                                     from: JSONEncoder().encode(secondAsk))
            try #require(bridge.refreshed(repeated, question: freshID))
            #expect(review.deadline == now + .seconds(6))
            review.read(length: 100, seenTo: 100, visible: 100)
            review.respond("yes", for: first)
            #expect(bridge.request == nil && probe.permitConsumes == 1 && probe.effects == 0)
        }
        review.read(length: 100, seenTo: 100, visible: 100)
        review.respond("yes", for: stale)
        #expect(bridge.request == nil)
        let id = try #require(review.responseID)
        review.respond("yes", for: id)
        review.respond("yes", for: id)
        let request = try #require(bridge.request)
        try signal("yes " + fresh)
        let second = try await command()
        let receivedAt = Date().timeIntervalSince1970
        try #require(second.id != action.id && second.permit?.permitID != permit.permitID)
        await Task.yield()
        if scenario == "selection" { selection.location += 1 }
        if scenario == "stop" { gate.revoke() }
        if scenario == "task" { taskID += "-replaced" }
        if scenario == "edit" { fieldBytes.append(0) }
        if scenario == "lost" { lost = true }
        let precommit = ["clean", "edit_stamp", "appended_to"].contains(scenario)
        if precommit { bridge.withdraw() }
        #expect(!bridge.prepare(second, for: request, question: question))
        let ready = bridge.prepare(second, for: request, question: freshID)
        #expect(!bridge.prepare(second, for: request, question: freshID))
        let changed = ["selection", "stop", "task", "edit", "lost", "proof"].contains(scenario)
        #expect(ready == (!changed && !precommit))
        let consumes = ready ? 2 : 1
        #expect(probe.permitConsumes == consumes && probe.brokerConsumes == consumes)
        try signal((ready ? "paced " : "veto ") + request.uuidString.lowercased())
        if scenario == "disconnect" {
            var disconnected = false
            for await event in stream {
                if case .disconnected = event { disconnected = true; break }
            }
            let limit = ContinuousClock.now + .seconds(2)
            while !probe.isClosed && ContinuousClock.now < limit { await Task.yield() }
            try #require(disconnected && probe.isClosed && !gate.isActive)
        }
        let reply = try await next()
        typealias Decision = DeferredCommandProbe.Decision
        func decode(_ fields: [String: String]) throws -> Decision {
            try JSONDecoder().decode(Decision.self, from: JSONEncoder().encode(fields))
        }
        let remoteVeto = scenario == "remoteVeto"
        #expect(reply["vote"] == (ready && !remoteVeto ? "commit" : "veto"))
        var delivered = reply
        switch scenario {
        case "lateStop": gate.revoke()
        case "replacementSelection": selection.length = 0
        case "replacementBytes": fieldBytes = Data("new".utf8)
        case "wrongTask": delivered["task"] = "other"
        case "wrongSession": delivered["session"] = "other"
        case "wrongPermit": delivered["permit"] = permit.permitID
        case "wrongCommand": delivered["command"] = action.id
        case "wrongRequest": delivered["request"] = UUID().uuidString
        case "staleQuestion": delivered["question"] = question.uuidString
        default: break
        }
        let decision = scenario == "missing" ? nil : try decode(delivered)
        let outcome = bridge.complete(decision)
        #expect(probe.isClosed)
        var replay = reply
        replay["vote"] = "commit"
        let duplicate = try decode(replay)
        #expect(bridge.complete(duplicate) == nil)
        if precommit || remoteVeto || scenario == "postCommit" {
            let committed = scenario == "postCommit"
            #expect(probe.effects == (committed ? 1 : 0))
            #expect((outcome != nil) == committed)
            if remoteVeto { #expect(review.answer == .withdrawn && gate.lastWriteTimestamp == nil) }
            try await client.sendActionResult(id: second.id, result: .refused("Unsent"))
            let status = try await terminalStatus()
            #expect(status != "completed")
        } else if ["valid", "replacement", "repeatWait"].contains(scenario) {
            let token = try #require(second.permit)
            let issued = try #require(reply["issuer_time"].flatMap(Double.init))
            #expect(gate.isActive && !Task.isCancelled && server.isRunning)
            #expect(review.deadline.map { $0 > now } == true)
            #expect(samples.count == 3)
            let requestedAt = try #require(samples.first)
            let completedAt = try #require(samples.last)
            #expect(requestedAt <= receivedAt && receivedAt <= completedAt)
            #expect(requestedAt <= token.issuedAt)
            for sample in samples.dropFirst() {
                #expect(token.issuedAt <= sample && sample < token.expiresAt)
            }
            try checkClock(token, issued: issued, context: context)
            let verified = try #require(outcome)
            #expect(verified.verified && probe.effects == 1)
            try await observe(second.id)
            try await client.sendActionResult(id: second.id, result: verified)
            let status = try await terminalStatus()
            #expect(status == "completed")
            if scenario == "valid" { try checkWireClocks(try await next(), context: context) }
        } else {
            #expect(outcome == nil && probe.effects == 0 && gate.lastWriteTimestamp == nil)
            #expect(review.answer == .withdrawn)
        }
        try await finish()
    }
}
#endif
