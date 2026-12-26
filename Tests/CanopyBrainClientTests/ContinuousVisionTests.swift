import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
@Suite("Continuous vision")
struct ContinuousVisionTests {
    nonisolated private static let python = ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"]
    private static let scope = WindowCaptureScope(
        pid: 42, bundle: "com.example.app", windowID: 15, bounds: CGRect(x: 0, y: 0, width: 400, height: 300),
        display: .init(id: 3, widthPt: 1440, heightPt: 900, scale: 2))

    private func frame(_ seq: UInt32, _ name: String = "picture", luma: UInt8? = nil, generation: UInt64 = 8,
                       scope: WindowCaptureScope = Self.scope, at time: Double? = nil) -> CapturedObservationFrame {
        CapturedObservationFrame(seq: seq, jpeg: Data([0xff, 0xd8]) + Data(name.utf8), captureGeneration: generation,
                                 scope: scope, sample: Array(repeating: luma ?? UInt8(truncatingIfNeeded: seq * 60), count: 256),
                                 timestamp: time ?? Double(seq))
    }

    /// The Mac side of one observation. `latest` is what the capture stream holds.
    @MainActor private final class Window {
        var latest: CapturedObservationFrame?
        var bound: UInt32 = 1
        var sent: [UInt32] = [], bindings: [UInt32] = [], reobserved = 0, checks = 0
        var expired = 0
        var needsObservation = false, bindSucceeds = true, sendFails = false
        var onSend: (VisionFramePump, UInt32) -> Void = { pump, seq in pump.receive(seq: seq, accepted: true, reason: nil) }
        let updates = AsyncStream.makeStream(of: ObservationWakeup.self, bufferingPolicy: .bufferingNewest(4))
        private(set) var pump: VisionFramePump!

        init(interval: Duration = .milliseconds(20), replyLimit: Duration = .seconds(2)) {
            pump = VisionFramePump(source: .init(candidate: { [unowned self] in
                checks += 1
                if needsObservation { return .needsObservation }
                if latest != nil, expired > 0 { expired -= 1; return .expired }
                guard let latest, latest.seq > bound else { return .unchanged }
                return .frame(latest)
            }, send: { [unowned self] frame in
                if sendFails { throw CancellationError() }
                sent.append(frame.seq)
                onSend(pump, frame.seq)
            }, bind: { [unowned self] frame in
                guard bindSucceeds else { return false }
                bound = frame.seq
                bindings.append(frame.seq)
                return true
            }, observeAgain: { [unowned self] in reobserved += 1 }), interval: interval, replyLimit: replyLimit)
        }

        func show(_ frame: CapturedObservationFrame) {
            latest = frame
            updates.continuation.yield(.freshSnapshot(frame, layoutChanged: false))
        }

        func settle(_ check: () -> Bool) async throws {
            for _ in 0..<400 where !check() { try await Task.sleep(for: .milliseconds(5)) }
            try #require(check())
        }
    }

    @Test func anUpdateReachesTheBrainAndIsBoundOnlyWhenAccepted() async throws {
        let window = Window()
        window.onSend = { _, _ in }
        window.pump.start(window.updates.stream)
        window.show(frame(2))
        try await window.settle { window.sent == [2] }
        #expect(window.bindings.isEmpty && window.bound == 1)
        window.pump.receive(seq: 9, accepted: true, reason: nil)
        #expect(window.bindings.isEmpty)
        window.pump.receive(seq: 2, accepted: true, reason: nil)
        #expect(window.bindings == [2] && window.pump.acceptedCount == 1)
        window.pump.receive(seq: 2, accepted: true, reason: nil)
        #expect(window.bindings == [2])
        window.pump.stop()
    }

    @Test func aChangeFromBeforeTheSubscriptionIsStillSent() async throws {
        let window = Window()
        window.latest = frame(2)
        window.pump.start(window.updates.stream)
        try await window.settle { window.bindings == [2] }
        window.pump.stop()
    }

    @Test func aBurstCollapsesToTheNewestPictureWithOneInFlight() async throws {
        let window = Window()
        window.onSend = { _, _ in }
        window.pump.start(window.updates.stream)
        window.show(frame(2))
        try await window.settle { window.sent == [2] }
        for seq in UInt32(3)...60 { window.show(frame(seq)) }
        try await Task.sleep(for: .milliseconds(80))
        #expect(window.sent == [2])
        window.pump.receive(seq: 2, accepted: true, reason: nil)
        try await window.settle { window.sent.count == 2 }
        #expect(window.sent == [2, 60])
        window.pump.stop()
    }

    @Test func sendsAreSpacedOut() async throws {
        let window = Window(interval: .milliseconds(150))
        var times: [ContinuousClock.Instant] = [.now]
        window.onSend = { pump, seq in
            times.append(.now)
            pump.receive(seq: seq, accepted: true, reason: nil)
        }
        window.pump.start(window.updates.stream)
        for seq in UInt32(2)...4 {
            window.show(frame(seq))
            try await window.settle { window.bound == seq }
        }
        for (earlier, later) in zip(times, times.dropFirst()) { #expect(later - earlier >= .milliseconds(145)) }
        window.pump.stop()
    }

    @Test(arguments: ["rate_limited", "stale_frame", "action_pending"])
    func aPassingRefusalIsRetriedAndBounded(_ reason: String) async throws {
        let window = Window(interval: .milliseconds(5))
        window.onSend = { pump, seq in pump.receive(seq: seq, accepted: false, reason: reason) }
        window.pump.start(window.updates.stream)
        window.show(frame(2))
        try await window.settle { window.reobserved == 1 }
        #expect(window.sent.count == VisionFramePump.maxAttempts && window.bindings.isEmpty && !window.pump.isActive)
    }

    /// One change, then a still window: no other update will ever come.
    @Test(arguments: [1, 99]) func aPictureThatExpiresDuringTheCheckIsTakenAgain(_ times: Int) async throws {
        let window = Window(interval: .milliseconds(5))
        window.expired = times
        window.pump.start(window.updates.stream)
        window.show(frame(2))
        if times == 1 {
            try await window.settle { window.bindings == [2] }
            #expect(window.reobserved == 0)
            window.pump.stop()
        } else {
            try await window.settle { window.reobserved == 1 }
            #expect(window.sent.isEmpty && !window.pump.isActive)
        }
    }

    enum Failure: CaseIterable { case refused, unknown, silent, bindFailed, controlsChanged }

    @Test(arguments: Failure.allCases) func anythingElseAsksForANewObservationOnce(_ failure: Failure) async throws {
        let window = Window(replyLimit: .milliseconds(40))
        switch failure {
        case .refused: window.onSend = { $0.receive(seq: $1, accepted: false, reason: "stale_observation") }
        case .unknown: window.onSend = { $0.receive(seq: $1, accepted: false, reason: nil) }
        case .silent: window.onSend = { _, _ in }
        case .bindFailed: window.bindSucceeds = false
        case .controlsChanged: window.needsObservation = true
        }
        window.pump.start(window.updates.stream)
        window.show(frame(2))
        try await window.settle { window.reobserved == 1 }
        #expect(window.bindings.isEmpty && !window.pump.isActive)
        #expect(window.sent == (failure == .controlsChanged ? [] : [2]))
        window.show(frame(3))
        try await Task.sleep(for: .milliseconds(60))
        #expect(window.sent.count <= 1 && window.reobserved == 1)
    }

    @Test func stoppingEndsDeliveryAndIgnoresALateReply() async throws {
        let window = Window()
        window.onSend = { _, _ in }
        window.pump.start(window.updates.stream)
        window.show(frame(2))
        try await window.settle { window.sent == [2] }
        window.pump.stop()
        window.pump.receive(seq: 2, accepted: true, reason: nil)
        window.show(frame(3))
        try await Task.sleep(for: .milliseconds(60))
        #expect(window.sent == [2] && window.bindings.isEmpty && window.reobserved == 0 && !window.pump.isActive)
    }

    @Test func adaptiveCadenceGrowsOnIdleAndBackpressureAndBoostsOnAction() async throws {
        let updates = AsyncStream.makeStream(of: ObservationWakeup.self, bufferingPolicy: .bufferingNewest(4))
        var latest: CapturedObservationFrame?
        var bound: UInt32 = 1
        var replyReason: String? = "rate_limited"
        let cadence = VisionFramePump.Cadence(
            minInterval: .milliseconds(20),
            baseInterval: .milliseconds(40),
            maxInterval: .milliseconds(120),
            actionBoostWindow: .milliseconds(200),
            backoffFactor: 2.0,
            idleFactor: 2.0
        )
        var pump: VisionFramePump!
        pump = VisionFramePump(source: .init(candidate: {
            guard let frame = latest, frame.seq > bound else { return .unchanged }
            return .frame(frame)
        }, send: { frame in
            if let reason = replyReason {
                replyReason = nil
                pump.receive(seq: frame.seq, accepted: false, reason: reason)
            } else {
                pump.receive(seq: frame.seq, accepted: true, reason: nil)
            }
        }, bind: { frame in
            bound = frame.seq
            return true
        }, observeAgain: {}), cadence: cadence)

        pump.start(updates.stream)
        // Initial start check returns .unchanged and grows currentInterval toward maxInterval.
        for _ in 0..<200 where pump.unchangedCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(pump.unchangedCount == 1)
        #expect(pump.currentInterval == .milliseconds(80))

        // Backpressure backs off cleanly and is bounded by maxInterval.
        latest = frame(2)
        updates.continuation.yield(.freshSnapshot(frame(2), layoutChanged: false))
        for _ in 0..<200 where pump.acceptedCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(pump.backpressureCount == 1)
        #expect(pump.droppedCount == 1)
        #expect(pump.acceptedCount == 1)

        // Action completion boosts cadence back down to minInterval.
        pump.noteActionCompleted()
        #expect(pump.actionBoostCount == 1)
        #expect(pump.currentInterval == cadence.minInterval)

        pump.stop()
        #expect(pump.currentInterval == cadence.baseInterval)
    }

    @Test func unchangedFramesBeyondMaxAttemptsKeepObservationAliveAndSupportActionBoost() async throws {
        let updates = AsyncStream.makeStream(of: ObservationWakeup.self, bufferingPolicy: .bufferingNewest(8))
        var latest: CapturedObservationFrame?
        var bound: UInt32 = 1
        var sent: [UInt32] = []
        var bindings: [UInt32] = []
        var reobserved = 0
        var acceptNext = false
        let cadence = VisionFramePump.Cadence(
            minInterval: .milliseconds(10),
            baseInterval: .milliseconds(20),
            maxInterval: .milliseconds(60),
            actionBoostWindow: .seconds(5),
            backoffFactor: 2.0,
            idleFactor: 2.0
        )
        var pump: VisionFramePump!
        pump = VisionFramePump(source: .init(candidate: {
            guard let frame = latest, frame.seq > bound else { return .unchanged }
            return .frame(frame)
        }, send: { frame in
            sent.append(frame.seq)
            if acceptNext {
                pump.receive(seq: frame.seq, accepted: true, reason: nil)
            } else {
                pump.receive(seq: frame.seq, accepted: false, reason: "unchanged_frame")
            }
        }, bind: { frame in
            bound = frame.seq
            bindings.append(frame.seq)
            return true
        }, observeAgain: {
            reobserved += 1
        }), cadence: cadence)

        pump.start(updates.stream)
        // Drain the initial lookup before enqueuing one wakeup per sample.
        for _ in 0..<200 where pump.unchangedCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try #require(pump.unchangedCount == 1)
        let unchangedTotal = VisionFramePump.maxAttempts + 2
        for i in 0..<unchangedTotal {
            let seq = UInt32(2 + i)
            let sampleFrame = frame(seq, "still")
            latest = sampleFrame
            updates.continuation.yield(.freshSnapshot(sampleFrame, layoutChanged: false))
            for _ in 0..<200 where pump.droppedCount < i + 1 { try await Task.sleep(for: .milliseconds(5)) }
        }

        // Observation stays alive across repeated unchanged_frame replies beyond maxAttempts.
        #expect(pump.isActive)
        #expect(reobserved == 0)
        #expect(bindings.isEmpty)
        #expect(pump.backpressureCount == 0)
        #expect(pump.droppedCount == unchangedTotal)
        #expect(pump.currentInterval == cadence.maxInterval)

        // Action boost restores fast cadence and resets idle/backpressure counters.
        pump.noteActionCompleted()
        #expect(pump.actionBoostCount == 1)
        #expect(pump.unchangedCount == 0)
        #expect(pump.backpressureCount == 0)
        #expect(pump.currentInterval == cadence.minInterval)

        // A changed frame after the unchanged streak binds cleanly at the boosted cadence.
        acceptNext = true
        let changedSeq = UInt32(2 + unchangedTotal)
        let changedFrame = frame(changedSeq, "changed")
        latest = changedFrame
        updates.continuation.yield(.freshSnapshot(changedFrame, layoutChanged: false))
        for _ in 0..<200 where pump.acceptedCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(pump.isActive)
        #expect(reobserved == 0)
        #expect(bindings == [changedSeq])
        #expect(pump.acceptedCount == 1)
        #expect(pump.currentInterval == cadence.minInterval)
        #expect(sent.last == changedSeq)

        // A queued wakeup for the just-bound picture must not cancel the boost.
        updates.continuation.yield(.freshSnapshot(changedFrame, layoutChanged: false))
        for _ in 0..<200 where pump.unchangedCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try #require(pump.unchangedCount == 1)
        #expect(pump.currentInterval == cadence.minInterval)

        // The Brain can also report an unchanged JPEG after a local change.
        acceptNext = false
        let duplicate = frame(changedSeq + 1, "changed")
        latest = duplicate
        updates.continuation.yield(.freshSnapshot(duplicate, layoutChanged: false))
        for _ in 0..<200 where pump.droppedCount == unchangedTotal { try await Task.sleep(for: .milliseconds(5)) }
        try #require(pump.droppedCount == unchangedTotal + 1)
        #expect(pump.currentInterval == cadence.minInterval)
        #expect(bindings == [changedSeq])

        pump.stop()
    }

    @Test func withdrawnPermissionSendsNothingAndEndsQuietly() async throws {
        let window = Window()
        window.sendFails = true
        window.pump.start(window.updates.stream)
        window.show(frame(2))
        try await window.settle { !window.pump.isActive }
        #expect(window.sent.isEmpty && window.bindings.isEmpty && window.reobserved == 0)
    }

    /// The real stream: a moved window belongs to the watch, and closing the share ends the pump.
    @Test(arguments: [true, false]) func aMovedOrClosedWindowEndsTheSubscription(_ moved: Bool) async throws {
        let app = AXUIElementCreateApplication(getpid())
        let target = try #require(DesktopTarget(pid: 42, bundle: "com.example.app", window: app))
        let stream = WindowFrameStream(target: target, authorized: { true }, lostConsent: {})
        let window = Window()
        window.pump.start(stream.observationUpdates())
        try await window.settle { window.checks == 1 }
        #expect(window.pump.isActive)
        if moved { _ = stream.handleObservedLayoutChange(Self.scope) } else { stream.close() }
        try await window.settle { !window.pump.isActive }
        #expect(window.sent.isEmpty && window.reobserved == 0)
    }

    @Test func onlyANewerPictureOfTheSameSourceReplacesTheBoundOne() {
        let first = frame(1)
        let bound = VisualFrameBinding(first, layoutRevision: 4), probe = WindowPlanProbe(first, layoutRevision: 4)
        #expect(bound.canAdvance(to: frame(2), layoutRevision: 4) && probe.isReplaced(by: frame(2)))
        #expect(!bound.canAdvance(to: frame(2), layoutRevision: 5))
        #expect(!probe.isReplaced(by: frame(2, luma: 60)))
        var moved = Self.scope
        moved = WindowCaptureScope(pid: moved.pid, bundle: moved.bundle, windowID: 16, bounds: moved.bounds, display: moved.display)
        for other in [first, frame(2, generation: 9), frame(2, scope: moved), frame(2, at: 0.5)] {
            #expect(!bound.canAdvance(to: other, layoutRevision: 4) && !probe.isReplaced(by: other))
        }
    }

    @Test func aPictureNeedsTheSameCompleteControls() {
        let id = UUID()
        func observation(_ label: String = "Next", scope: UUID, status: AXScanStatus = .complete, layer: String? = nil,
                         extra: [AXElementSnapshot] = []) -> DesktopObservation {
            DesktopObservation(bundleID: "com.example.app", elements: [
                AXElementSnapshot(ref: 1, role: "AXButton", label: label, frame: [1, 2, 30, 40])] + extra,
                scopeID: scope, scanStatus: status.rawValue, layer: layer)
        }
        let before = observation(scope: id)
        #expect(DesktopActionExecutor.describesSameControls(before, observation(scope: id)))
        let added = AXElementSnapshot(ref: 2, role: "AXButton", label: "Delete", frame: [1, 60, 30, 40])
        for after in [observation("Retry", scope: id), observation(scope: UUID()), observation(scope: id, extra: [added]),
                      observation(scope: id, status: .truncated), observation(scope: id, layer: "AXSheet")] {
            #expect(!DesktopActionExecutor.describesSameControls(before, after))
        }
        let partial = observation(scope: id, status: .truncated)
        #expect(!DesktopActionExecutor.describesSameControls(partial, partial))
    }

    @Test func repliesParseStrictly() {
        func parse(_ data: String) -> BrainServerEvent? {
            BrainServerEvent.parse(jsonString: #"{"v":2,"type":"media.frame.ack","session":"s","seq":1,"data":\#(data)}"#)
        }
        #expect(parse(#"{"seq":7,"accepted":true}"#) == .visionFrame(seq: 7, accepted: true, reason: nil))
        #expect(parse(#"{"seq":7,"accepted":false,"reason":"rate_limited"}"#)
            == .visionFrame(seq: 7, accepted: false, reason: "rate_limited"))
        for bad in [#"{"accepted":true}"#, #"{"seq":0,"accepted":true}"#, #"{"seq":-1,"accepted":true}"#, #"{"seq":7}"#] {
            #expect(parse(bad) == nil)
        }
    }

    // MARK: - Real Brain

    /// Production pump, socket and Brain. The scripted model answers from the last picture it is sent.
    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"),
          .timeLimit(.minutes(2)))
    func aLaterPictureChangesTheModelRequestAndTheSignedAction() async throws {
        try await withBrain { url, token, requests in
            let gate = LiveExecutionAuthority(mode: .drive)
            let admitted = gate.admit(startMonitor: { { true } })
            try #require(admitted)
            let client = BrainConnection(url: url, ownerToken: token, authority: gate)
            try await client.connect(mode: .drive, driveConsent: true, reportTaskStarts: true, generalActions: true,
                                     screenAuthorized: true, localOnly: false, integrationMode: .canopyUsesPlanner)
            let supported = await client.supportsContinuousVision
            try #require(supported)
            let events = await client.eventStream()
            let scopeID = UUID()
            let observation = DesktopObservation(bundleID: Self.scope.bundle, elements: [
                AXElementSnapshot(ref: 1, role: "AXButton", label: "Next", frame: [1, 2, 30, 40])],
                scopeID: scopeID, scanStatus: AXScanStatus.complete.rawValue)
            let binding = CaptureGrantBinding(captureGeneration: 5, windowID: 15, displayID: 3, displayScale: 2,
                                              windowBounds: [0, 0, 400, 300], mediaRequirement: .imageRequired)
            var sharing = SharingChoices()
            for kind in SharingKind.allCases { sharing.set(kind, .anthropic, true) }
            let now = Date().timeIntervalSince1970
            let first = frame(1, "start", at: now)
            var probe = WindowPlanProbe(first)
            var latest = first
            let pump = VisionFramePump(source: .init(candidate: {
                // Each look takes a new picture, as the live window does, so a slow machine cannot age it.
                latest = frame(latest.seq + 1, "finished", at: Date().timeIntervalSince1970)
                return .frame(latest)
            }, send: { frame in
                try await client.sendLaterFrame(frame, replacing: probe.sequence, scopeID: scopeID, binding: binding) { true }
            }, bind: { frame in
                probe = WindowPlanProbe(frame)
                return true
            }, observeAgain: {
                Issue.record("The Brain refused a valid picture")
                await client.stopAndDisconnect()
            }))

            try await client.sendAXElements(observation.elements, activeApp: observation.bundleID, binding: binding,
                                            screenAuthorized: true, windowShared: true, sharing: sharing, observation: observation)
            try await client.sendScreenFrame(jpeg: first.jpeg, seq: first.seq, timestamp: first.timestamp)
            try await client.sendTextRequest("Press Next when the export has finished")
            let updates = AsyncStream.makeStream(of: ObservationWakeup.self)
            var action: DesktopAction?
            for await event in events {
                switch event {
                case .taskStarted:
                    pump.start(updates.stream)
                case .visionFrame(let seq, let accepted, let reason):
                    pump.receive(seq: seq, accepted: accepted, reason: reason)
                case .execute(let command):
                    // Bound before the action that was decided from it.
                    #expect(probe.sequence == latest.seq && probe.sequence > first.seq)
                    #expect(command.permit?.frameSeq == Int(probe.sequence))
                    action = command
                case .taskUpdated(let status, let summary): Issue.record("Ended early: \(status) \(summary)")
                default: break
                }
                if action != nil { break }
                if case .taskUpdated = event { break }
            }
            pump.stop()
            await client.stopAndDisconnect()
            let sent = try #require(action)
            #expect(sent.kind == "ax_press")
            let log = try JSONDecoder().decode([[String]].self, from: Data(contentsOf: requests))
            #expect(log.first == ["start"] && log.last == ["start", "finished"])
        }
    }

    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"))
    func anExternalAgentSessionNeverGetsLaterPictures() async throws {
        try await withBrain { url, token, _ in
            let client = BrainConnection(url: url, ownerToken: token)
            try await client.connect(reportTaskStarts: true, localOnly: false, integrationMode: .externalAgentUsesCanopy)
            let supported = await client.supportsContinuousVision
            #expect(!supported)
            await #expect(throws: CancellationError.self) {
                try await client.sendLaterFrame(frame(2), replacing: 1, scopeID: UUID(), binding: CaptureGrantBinding(
                    captureGeneration: 1, windowID: 15, displayID: 3, mediaRequirement: .imageRequired)) { true }
            }
            await client.stopAndDisconnect()
        }
    }

    private func withBrain(_ body: (URL, String, URL) async throws -> Void) async throws {
        let scratch = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let token = String(repeating: "v", count: 43)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: try #require(Self.python))
        server.currentDirectoryURL = scratch
        server.environment = ["PYTHONPATH": root.appending(path: "brain/src").path, "HOME": scratch.path,
                              "ANTHROPIC_API_KEY": "fixture", "TOKEN": token]
        server.arguments = ["-c", """
        import asyncio, base64, json, os, pathlib
        import httpx, websockets
        from canopy_brain.providers import parse_provider_spec
        from canopy_brain.server import CanopyBrainServer
        log = []
        def model(request):
            parts = json.loads(request.content)["messages"][0]["content"]
            shown = [base64.b64decode(p["source"]["data"])[2:].decode() for p in parts if p["type"] == "image"]
            log.append(shown)
            pathlib.Path("requests").write_text(json.dumps(log))
            line = "ax_press #1" if shown and shown[-1] == "finished" else "wait 1500"
            events = [{"type": "content_block_delta", "delta": {"text": line + "\\n"}},
                      {"type": "message_delta", "delta": {"stop_reason": "end_turn"}}, {"type": "message_stop"}]
            return httpx.Response(200, content="".join("data: " + json.dumps(e) + "\\n\\n" for e in events).encode())
        async def serve():
            brain = CanopyBrainServer(providers=[parse_provider_spec("anthropic:claude-sonnet-5-6")],
                                      owner_token=os.environ["TOKEN"], transport=httpx.MockTransport(model))
            async with websockets.serve(brain.handle_connection, "127.0.0.1", 0) as listener:
                pathlib.Path("bound").write_text(str(listener.sockets[0].getsockname()[1]))
                os.replace("bound", "port")
                await asyncio.Future()
        asyncio.run(serve())
        """]
        try server.run()
        defer {
            if server.isRunning { server.terminate() }
            server.waitUntilExit()
        }
        let port = scratch.appending(path: "port")
        for _ in 0..<600 where server.isRunning && !FileManager.default.fileExists(atPath: port.path) {
            try await Task.sleep(for: .milliseconds(25))
        }
        let number = try #require(UInt16(String(contentsOf: port, encoding: .utf8)))
        try await body(try #require(URL(string: "ws://127.0.0.1:\(number)/v1/session")), token, scratch.appending(path: "requests"))
    }
}
