import CryptoKit
import CanopySpeech
@testable import CanopyBrainClient
import Foundation
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct InterruptRedirectTests {
    @Test func waitIsAnExplicitControl() {
        func parse(_ text: String) -> LiveCorrectionCommand? {
            LiveCorrectionCommand(text, recognizesCorrection: LiveSessionController.isMidTaskCorrection)
        }
        #expect(parse("WAIT!") == .pause)
        #expect(parse("Wait, stop") == .stop)
        #expect(parse("Wait, resume") == .pause)
        #expect(parse("Canopy, wait keep the newest 5") == .revise("Instead, keep the newest 5"))
        #expect(parse("Wait, actually keep the latest five") == .revise("Instead, keep the latest five"))
        #expect(parse("Canopy wait actually keep the latest five") == .revise("Instead, keep the latest five"))
        #expect(parse("Wait — open Notes") == .revise("Instead, open Notes"))
        #expect(parse("Wait, actually use Friday") == .revise("actually use Friday"))
        #expect(parse("Actually, type \"Friday\" instead") == .revise("Actually, type \"Friday\" instead"))
        #expect(parse("Wait, type \"stop\"") == .revise("Instead, type \"stop\""))
        #expect(parse("Wait, -5 instead") == .revise("Instead, -5 instead"))
        #expect(parse("Wait, .gitignore instead") == .revise("Instead, .gitignore instead"))
        #expect(parse("Wait — -5 instead") == .revise("Instead, -5 instead"))
        #expect(parse("\"Actually, type Friday\"") == nil)
        #expect(parse("wait use the other document") == .revise("Instead, use the other document"))
        #expect(parse("ruko dusra document use karo") == .revise("Instead, dusra document use karo"))
        #expect(parse("रुको दूसरा डॉक्यूमेंट यूज़ करो") == .revise("Instead, दूसरा डॉक्यूमेंट यूज़ करो"))
        #expect(parse("रुको, दूसरा डॉक्यूमेंट यूज़ करो।") == .revise("Instead, दूसरा डॉक्यूमेंट यूज़ करो।"))
        #expect(parse("use the other document") == .revise("Instead, use the other document"))
        #expect(parse("दूसरा डॉक्यूमेंट यूज़ करो") == .revise("Instead, दूसरा डॉक्यूमेंट यूज़ करो"))
        #expect(parse("dusra document use karo") == .revise("Instead, dusra document use karo"))
        #expect(parse("रुको") == .stop)
        #expect(parse("ruko") == .stop)
        #expect(parse("मत रुको") == nil)
        #expect(parse("mat ruko") == nil)
        #expect(parse("don't stop") == nil)
        #expect(parse("\"stop\"") == nil)
        #expect(parse("\"रुको\"") == nil)
        #expect(parse("\"wait, use the other document\"") == nil)
        #expect(parse("Wait for the download") == nil)
        #expect(parse("Type Wait, keep the latest five") == nil)
    }

    private func running(foreground: @escaping @MainActor () -> DesktopTarget? = { nil },
                         checkpoint: UUID = UUID(),
                         _ body: (LiveSessionController, LiveExecutionAuthority, UUID) async throws -> Void) async throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let choice = VoiceChoice(defaults: defaults, environment: [:], helper: nil, listMicrophones: { [] })
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        defer { try? FileManager.default.removeItem(at: home) }
        let session = LiveSessionController(defaults: defaults, foreground: foreground, voiceChoice: choice,
                                            isolatedWriter: try ExecutionBroker(directory: home))
        defer { session.emergencyStop() }
        session.registerEscapeMonitor = { _ in }
        try #require(session.preferences.update {
            $0.driveConsent = true
            $0.confirmations = true
            $0.localOnly = true
        })
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        session.activeMode = .drive
        session.authority = gate
        session.connection = BrainConnection(authority: gate)
        session.isRunning = true
        session.taskStarted = true
        session.progressConversation = session.conversations.selectedID
        session.progressPrivate = session.conversations.isPrivate
        let id = checkpoint
        let raw = #"{"type":"task.progress","data":{"id":"\#(id)","steps":[{"request":"Archive matches","condition":"","state":"pending","done":false}]}}"#
        await session.handleServerEvent(try #require(BrainServerEvent.parse(jsonString: raw)))
        try #require(session.showsTaskSteps)
        try await body(session, gate, id)
    }

    private func listen(_ session: LiveSessionController, at start: ContinuousClock.Instant) {
        session.requestedVoice = VoiceRoute(selection: UUID(), language: "en")
        session.isLiveStreaming = true
        session.micEnabled = true
        session.lastAudio = start
    }

    private func discardFromPanel(_ session: LiveSessionController, expected: String) {
        let panel = PanelConnection(session: session, stopPending: false, mode: .act,
                                    openPip: {}, openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {})
        _ = panel.perform(.endTask)
        expectDiscardFeedback(session, expected: expected)
    }

    private func expectDiscardFeedback(_ session: LiveSessionController, expected: String) {
        let caption = session.overlayController.currentCaption
        #expect(session.statusLine == expected)
        #expect(session.companion.statusText == expected)
        #expect(caption.caption == expected)
        #expect(caption.accessibilityLabel == "\(caption.headline): \(expected)")
        #expect(session.pausedTask == nil && !session.isRunning)
    }

    @Test(arguments: ["stop", "cancel", "second", "expiry", "review"])
    func interruptedInkCannotAuthorizeContinuation(_ scenario: String) async throws {
        try await running { session, gate, _ in
            session.setHUDVisible(true)
            let bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
            let points = [10, 40, 80].map { CGPoint(x: $0, y: 30) }
            let frame = CanvasPixels(width: 100, height: 100, bytes: Data(repeating: 255, count: 40000))
            let baseline = try #require(InkBaseline(frame, window: bounds, canvas: bounds, points: points))
            let surface = InkSurface(window: 1, canvas: 2, pen: 3, zoom: 4, scale: 1,
                transform: .identity, scroll: [], bounds: bounds,
                target: InputTargetIdentity(bundleID: "example.fixture", pid: 1, windowID: 5,
                                            windowBounds: bounds, documentPath: "fixture"), displays: [])
            let raw = #"{"type":"action.execute","data":{"cmd_id":"map","kind":"canvas","args":{"canvas_op":"draw"}}}"#
            gate.received(try #require(BrainServerEvent.parse(jsonString: raw)))
            let transport = RecordingEventTransport()
            let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0, approachTarget: false)
            gate.inputDriver = driver
            let request = CanvasRequest(surface: CanvasSurface(target: surface.target, canvasBounds: bounds),
                                        operation: .dragDraw(points: points))
            let cursor = session.agentCursor
            let generation = cursor.lifecycle.generation
#if DEBUG
            var captures = 0
            session.didCaptureInk = {
                captures += 1
                guard case .mouseUp = transport.events.last else {
                    Issue.record("Capture preceded mouse-up")
                    return
                }
                #expect(cursor.lifecycle.generation == generation)
            }
            defer { session.didCaptureInk = nil }
#endif
            let outcome = await driver.performCanvas(request, commandID: "map", authority: gate,
                verifyTarget: { surface.target }, confirm: { _ in true }, postedPoint: { point, down in
                    guard !down, point == points[1], let plan = gate.strokePlan else { return }
                    // Only this synthetic fixture supplies trusted pen and transform evidence.
                    plan.postedInk(point, surface: surface, baseline: baseline)
                    session.handleTakeover(.init(kind: .mouseClick, timestampMs: 1000), gate: gate)
                    guard case .mouseUp = transport.events.last else {
                        Issue.record("Held pen survived takeover")
                        return
                    }
                    #expect(session.interruptedInk != nil && plan.takePartialInk() == nil)
                    #expect(cursor.lifecycle.lastDismissReason == .takeover && !cursor.lifecycle.state.isActive)
#if DEBUG
                    #expect(captures == 1)
#endif
                })
            try #require(!outcome.ok && gate.strokePlan == nil && gate.hasUnresolvedWrite)
            let proof = try #require(session.interruptedInk)
            #expect(proof.commandID == "map" && proof.tail == Array(points.dropFirst()))
            #expect(session.statusLine.contains(LiveSessionController.missingInkMessage))
            switch scenario {
            case "stop": session.stopTask()
            case "cancel":
                discardFromPanel(session, expected: "Paused task discarded. A desktop change may have occurred. Check the target.")
            case "second": session.handleTakeover(.init(kind: .mouseClick, timestampMs: 1001), gate: gate)
            case "expiry":
                session.expireInterruptedInk(proof, now: proof.expires - .seconds(1))
                #expect(proof.valid)
                session.expireInterruptedInk(proof, now: proof.expires)
            default:
                session.emergencyStop(reason: "Paused to review an interrupted request")
                session.settleDraftAfterUnresolvedAcknowledgement(hasBlockingReceipts: false)
            }
            #expect(!proof.valid && session.interruptedInk == nil)
            for request in ["Continue", "Resume", "Keep going!"] {
                #expect(!session.submitCommand(request, mode: .drive, notes: nil, typed: true))
                let expected = scenario == "cancel" ? "No paused task in this conversation." : LiveSessionController.missingInkMessage
                #expect(session.statusLine == expected)
                #expect(session.connection == nil && session.grant == nil && !session.isRunning)
            }
        }
    }

    @Test func discardPreservesUnrelatedWarning() async throws {
        try await running { session, gate, _ in
            session.handleTakeover(.init(kind: .mouseClick, timestampMs: 1000), gate: gate)
            try #require(session.pausedTask != nil)
            let warning = "Changes are still blocked. Start a new review."
            session.statusLine = warning
            session.companion.transition(to: .stopped, text: warning)
            session.overlayController.update(annotations: [], companion: session.companion)
            discardFromPanel(session, expected: warning)
        }
    }

    @Test(arguments: ["pan", "zoom", "drawThenPan", "ordinary"])
    func acknowledgementWordingAfterTakeover(_ scenario: String) async throws {
        try await running { session, gate, id in
            let operations = scenario == "ordinary" ? [] : scenario == "drawThenPan" ? ["draw", "pan"] : [scenario]
            for op in operations {
                let raw = #"{"type":"action.execute","data":{"cmd_id":"\#(op)","kind":"canvas","args":{"canvas_op":"\#(op)"}}}"#
                gate.received(try #require(BrainServerEvent.parse(jsonString: raw)))
            }
            session.handleTakeover(.init(kind: .mouseClick, timestampMs: 1000), gate: gate)
            try #require(session.pausedTask == id)
            let checked = "Checked. You can make a new request."
            let draft = "Continue the sketch in blue"
            session.draft.editorText.wrappedValue = draft
            session.clearAcknowledgedUncertainty(status: checked)
            let before = scenario == "drawThenPan" ? LiveSessionController.missingInkMessage : checked
            try #require(session.statusLine == before && session.companion.statusText == before)
            try #require(session.overlayController.currentCaption.caption == before)
            try #require(session.overlayController.currentCaption.accessibilityLabel.hasSuffix(before))
            #expect(session.draft.text == draft)
            session.discardPausedTask()
            // The next acknowledgement republishes the caption and can mask stale guidance.
            let after = scenario == "drawThenPan" ? "Paused task discarded. Check the drawing." : checked
            expectDiscardFeedback(session, expected: after)
            #expect(session.draft.text == draft)
            session.clearAcknowledgedUncertainty(status: checked)
            #expect(session.statusLine == checked && session.draft.text == draft)
            #expect(!session.submitCommand("Continue", mode: .drive, notes: nil, typed: true))
            #expect(session.statusLine == "No paused task in this conversation.")
            #expect(session.connection == nil && !session.isRunning && session.drivePause.revoked.contains(id))
        }
    }

    @Test(arguments: ["Continue", "Keep going!", "Resume!", "Continue the sketch in blue"])
    func tokenlessInkPauseSurvivesReview(_ draft: String) async throws {
        try await running { session, gate, _ in
            let raw = #"{"type":"action.execute","data":{"cmd_id":"ink","kind":"canvas","args":{"canvas_op":"draw"}}}"#
            gate.received(try #require(BrainServerEvent.parse(jsonString: raw)))
            let conn = try #require(session.connection)
            listen(session, at: .now)
            session.beginLiveCorrection(on: conn)
            session.completeLiveCorrectionPause(resumeID: nil, uncertain: true)
            try #require(session.interruptedCanvas && session.pausedTask == nil && !gate.isActive)
            session.emergencyStop(reason: "Paused for review", interrupted: true)
            session.draft.editorText.wrappedValue = draft
            try #require(session.draft.isTypedSubmission(draft))
            session.settleDraftAfterUnresolvedAcknowledgement(hasBlockingReceipts: false)
            #expect(session.draft.text == (draft == "Continue the sketch in blue" ? draft : ""))
            #expect(session.statusLine == LiveSessionController.missingInkMessage)
            #expect(session.connection == nil && !session.isRunning)
            for text in ["Continue", "Resume", "Keep going!"] {
                #expect(!session.submitCommand(text, mode: .drive, notes: nil, typed: true))
                #expect(session.statusLine == LiveSessionController.missingInkMessage)
                #expect(session.connection == nil && !session.isRunning && session.grant == nil)
            }
        }
    }

    @Test func frozenBrainCannotDelayLocalPause() async throws {
        try await running { session, gate, id in
            let now = ContinuousClock.now
            listen(session, at: now)
            let queued = try #require(gate.activeRevision)
            let (blocked, release) = AsyncStream<Void>.makeStream()
            defer { release.finish() }
            var requests = 0
            session.taskView.liveAnswer = LiveAnswer(id: "old", question: "Progress?")
            for seq in UInt32(1)...3 {
                session.observeVoiceLevel(0.18, samples: 960, seq: seq,
                    now: now.advanced(by: .milliseconds(Int(seq) * 40))) { _ in
                        requests += 1
                        for await _ in blocked {}
                    }
                #expect(gate.isActive == (seq < 3))
            }
            #expect(session.correctionPhase == .draining)
            #expect(session.correctionTimeout != nil)
            for _ in 0..<20 where requests == 0 { await Task.yield() }
            #expect(requests == 1)
            #expect(!gate.beginCommand(revision: queued, expiresAt: Date().timeIntervalSince1970 + 5))
            #expect(!gate.commitWrite())
            #expect(gate.allowsLiveAudio)
            let transport = RecordingEventTransport()
            let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0)
            let target = InputTargetIdentity(bundleID: "com.example.fixture", pid: 1, windowID: 2,
                windowBounds: CGRect(x: 0, y: 0, width: 300, height: 300))
            _ = await driver.click(.init(target: target, point: CGPoint(x: 50, y: 50)),
                                   authority: gate, verifyTarget: { target })
            #expect(transport.events.isEmpty)
            await session.handleServerEvent(.liveReply(.init(id: "old", text: "Old", status: .answered)))
            #expect(session.taskView.liveAnswer == nil)
            session.completeLiveCorrectionPause(resumeID: id, uncertain: false)
            await session.handleServerEvent(.liveTranscript(text: "", isFinal: true))
            await session.handleServerEvent(.voiceFeedback("No words"))
            #expect(session.pausedTask == id)
            #expect(session.statusLine.contains("Resume"))
            await session.handleServerEvent(.liveCorrection("Canopy, actually use Monday"))
            await session.handleServerEvent(.liveCorrection("Canopy, actually use Monday", packets: 1...2))
            await session.handleServerEvent(.liveCorrection("Canopy, resume", packets: 1...3))
            #expect(session.pausedTask == id && session.pendingCorrection == nil)
            let wire = #"{"type":"live.correction","session":"current","data":{"text":"Canopy, actually use Friday","first_seq":1,"last_seq":3}}"#
            let final = try #require(BrainServerEvent.parse(jsonString: wire, expectedSession: "current"))
            await session.handleServerEvent(final)
            #expect(session.pendingCorrection == "actually use Friday")
            #expect(!gate.commitWrite())
            await session.handleServerEvent(.voiceStopped(message: "Stopped"))
            #expect(session.pausedTask == nil && session.connection == nil)
        }
    }

    @Test func voiceRequiresConsentAndSustainedSound() async throws {
        try await running { session, gate, _ in
            let start = ContinuousClock.now
            listen(session, at: start)
            for i in 1...20 {
                listen(session, at: start)
                if i <= 4 { session.micEnabled = false }
                else if i <= 8 { session.isLiveStreaming = false }
                else if i <= 12 { session.requestedVoice = nil }
                let rms = i <= 12 || i.isMultiple(of: 2) ? 0.2 : 0.015
                session.observeVoiceLevel(rms, samples: 960, seq: UInt32(i), now: start + .milliseconds(i * 40))
            }
            #expect(gate.isActive && session.correctionPhase == .idle)
        }
    }

    @Test func frozenBrainTimesOutFromOnsetWithoutCreatingACheckpoint() async throws {
        try await running { session, gate, id in
            let start = ContinuousClock.now - .seconds(6)
            listen(session, at: start)
            for i in 1...3 {
                session.observeVoiceLevel(0.18, samples: 960, seq: UInt32(i), now: start + .milliseconds(i * 40))
            }
            let timeout = try #require(session.correctionTimeout)
            await timeout.value
            #expect(session.statusLine.hasPrefix("Paused."))
            #expect(!gate.commitWrite() && session.connection == nil)
            await session.handleServerEvent(.taskPaused(resumeID: id, uncertain: false))
            #expect(session.pausedTask == nil && !session.isRunning)
        }
    }

    @Test func earlierFinalCannotConsumeTheNextLocalPause() async throws {
        try await running { session, gate, id in
            let start = ContinuousClock.now
            listen(session, at: start)
            let old = BrainServerEvent.liveCorrection("Canopy, actually use Monday", packets: 1...2)
            for i in 1...6 {
                session.observeVoiceLevel(i == 3 ? 0 : 0.18, samples: 960, seq: UInt32(i),
                                          now: start + .milliseconds(i * 40))
                if i == 4 { await session.handleServerEvent(old) }
            }
            try #require(session.correctionPhase == .draining && !gate.commitWrite())
            session.completeLiveCorrectionPause(resumeID: id, uncertain: false)
            await session.handleServerEvent(old)
            await session.handleServerEvent(.liveCorrection("Canopy, resume", packets: 1...2))
            #expect(session.pausedTask == id && session.pendingCorrection == nil && !gate.commitWrite())
            await session.handleServerEvent(.liveCorrection("Canopy, actually use Friday", packets: 4...6))
            #expect(session.pendingCorrection == "actually use Friday")
        }
    }

    @Test func driveEscapeHandlerCoversGapBeforeNewDetector() async throws {
        try await running { session, _, _ in
            listen(session, at: .now)
            var trigger: LiveSessionController.EscapeHandler?
            session.registerEscapeMonitor = { trigger = $0 }
            session.handoffConnect = { _ in Issue.record("Escape must cancel the pending reconnect") }
            session.stopTask()
            let handoff = try #require(session.voiceHandoff)
            let escape = try #require(trigger)
            escape(nil)
            await handoff.value
            #expect(!session.micEnabled && !session.isLiveStreaming && session.voiceHandoff == nil)
            #expect(session.connection == nil && session.pausedTask == nil && !session.isRunning)
        }
    }

#if DEBUG
    nonisolated private static let brainPython = ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"]

    @Test(.enabled(if: brainPython != nil, "Requires the brain test environment"))
    func helperConsumesComposerCheckpointOnce() async throws {
        try await helperCheckpoint(spoken: false)
    }

    @Test(.enabled(if: brainPython != nil, "Requires the brain test environment"))
    func helperConsumesSpokenCheckpointOnce() async throws {
        try await helperCheckpoint(spoken: true)
    }

    private func helperCheckpoint(spoken: Bool) async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let scratch = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let helper = Process()
        let input = Pipe(), output = Pipe()
        helper.executableURL = URL(fileURLWithPath: try #require(Self.brainPython))
        helper.arguments = ["-B", "-s", root.appending(path: "brain/tests/composer_resume_loopback.py").path]
        if spoken { helper.arguments?.append("--spoken") }
        helper.environment = ["HOME": scratch.path, "PYTHONPATH": root.appending(path: "brain/src").path]
        helper.currentDirectoryURL = scratch
        helper.standardInput = input
        helper.standardOutput = output
        let (exits, signal) = AsyncStream<Int32>.makeStream()
        helper.terminationHandler = { process in
            signal.yield(process.terminationStatus)
            signal.finish()
        }
        try helper.run()
        defer { if helper.isRunning { helper.terminate() } }
        // The helper bounds both sides of the pipe exchange with a 15s alarm.
        let reader = output.fileHandleForReading
        let hello = await Task.detached { reader.availableData }.value
        let decoded = try JSONDecoder().decode([String: String].self, from: hello)
        let checkpoint = try #require(decoded["checkpoint"].flatMap(UUID.init(uuidString:)))
        let session = try #require(decoded["session"])
        let control = try decoded["control"].map { wire in
            try #require(BrainServerEvent.parse(jsonString: wire, expectedSession: decoded["voice_session"]))
        }
        try #require((control != nil) == spoken)
        try await exerciseComposerResume(spoken ? "spoken" : "fresh", checkpoint: checkpoint,
                                         sessionID: session, control: control) { frame in
            try input.fileHandleForWriting.write(contentsOf: frame + Data([10]))
            try input.fileHandleForWriting.close()
        }
        var iterator = exits.makeAsyncIterator()
        let status = await iterator.next()
        #expect(status == 0)
    }

    private func withDelayedResume(on connection: BrainConnection, checkpoint: UUID,
                                   beforeDispatch: () async throws -> Void) async throws {
        let (ready, scheduled) = AsyncStream<Void>.makeStream()
        let (release, dispatch) = AsyncStream<Void>.makeStream()
        defer { scheduled.finish(); dispatch.finish() }
        let pending = Task { @MainActor in
            scheduled.yield(())
            var permission = release.makeAsyncIterator()
            guard await permission.next() != nil else { throw CancellationError() }
            try await connection.resumeTask(checkpoint, correction: nil, confirmed: true)
        }
        var started = ready.makeAsyncIterator()
        _ = await started.next()
        do { try await beforeDispatch() }
        catch {
            dispatch.finish()
            _ = await pending.result
            throw error
        }
        dispatch.yield(())
        defer { #expect(!pending.isCancelled) }
        try await pending.value
    }

    @Test(arguments: [false, true])
    func delayedResumeHonorsSameConnectionStop(stop: Bool) async throws {
        let authority = LiveExecutionAuthority(mode: .drive)
        try #require(authority.admit { { true } })
        let connection = BrainConnection(authority: authority)
        await connection.beginEnvelopeLoopback(session: "current")
        let checkpoint = UUID()
        do {
            try await withDelayedResume(on: connection, checkpoint: checkpoint) {
                let before = await connection.loopbackEnvelopes
                try #require(before?.isEmpty == true && authority.isActive)
                if stop { authority.revoke() }
            }
            #expect(!stop)
        } catch is CancellationError {
            try #require(stop)
        }
        if stop {
            await #expect(throws: CancellationError.self) { try await connection.sendTextRequest("Resume") }
        }
        let sent = await connection.loopbackEnvelopes
        let frames = try #require(sent)
        if stop { #expect(frames.isEmpty) }
        else { try checkResume(frames, checkpoint: checkpoint, confirmed: true) }
    }

    @Test(.enabled(if: brainPython != nil, "Requires the brain test environment"), .timeLimit(.minutes(1)))
    func orderedSpokenStopFencesScheduledResume() async throws {
        try await SharingSessionTests().withRecordedBrain(voice: true) { url, token, requests in
            let folder = requests.deletingLastPathComponent()
            try Data().write(to: folder.appending(path: "ordered-stop"))
            let authority = LiveExecutionAuthority(mode: .drive)
            try #require(authority.admit { { true } })
            let connection = BrainConnection(url: url, ownerToken: token, authority: authority)
            try await connection.connect(mode: .drive, driveConsent: true, reportTaskStarts: true,
                                         refreshVoice: true, localOnly: false,
                                         expectedProviders: ["codex-acp:model", "antigravity-acp:model"])
            let events = await connection.eventStream()
            let route = VoiceRoute(selection: UUID(), language: "en")
            try await connection.setLive(true, route: route)
            var listening = false
            for await event in events {
                if event == .voiceReady(route) { listening = true; break }
                if case .voiceUnavailable = event { break }
                if case .disconnected = event { break }
            }
            try #require(listening && authority.isActive)
            var delivered = false
            do {
                try await withDelayedResume(on: connection, checkpoint: UUID()) {
                    try #require(authority.isActive)
                    // The helper responds to this marker with task.updated on the
                    // same socket. Only the production event reader closes the gate.
                    try await connection.pauseTask()
                    for await event in events {
                        if event == .spokenTaskStop { delivered = true; break }
                        if case .disconnected = event { break }
                    }
                    try #require(delivered && !authority.isActive)
                }
                Issue.record("Resume escaped ordered Stop")
            } catch is CancellationError {
                #expect(delivered)
            }
            await #expect(throws: CancellationError.self) { try await connection.sendTextRequest("Resume") }
            // Wait for the server to process an allowed message after both sends.
            try await connection.setLive(false)
            var acknowledged = false
            for await event in events {
                switch event {
                case .voiceStopped, .liveState("stopped"): acknowledged = true
                case .disconnected: break
                default: continue
                }
                break
            }
            try #require(acknowledged)
            func received(_ type: String) -> Bool {
                FileManager.default.fileExists(atPath: folder.appending(path: type).path)
            }
            #expect(received("live.stop") && !received("task.resume") && !received("input.text.append"))
            await connection.stopAndDisconnect()
        }
    }

    private func checkResume(_ frames: [Data], checkpoint: UUID, confirmed: Bool, correction: String = "") throws {
        try #require(frames.count == 1)
        let decoded = try JSONSerialization.jsonObject(with: frames[0])
        let envelope = try #require(decoded as? [String: Any])
        #expect(envelope["type"] as? String == "task.resume")
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(data["resume_id"] as? String == checkpoint.uuidString.lowercased())
        #expect(data["confirmed"] as? Bool == confirmed)
        #expect(data["correction"] as? String == correction)
    }

    @Test(arguments: ["fresh", "navigation", "discardNavigation", "review", "workspaceReview", "workspaceCancel", "changed", "stopDuringObservation"])
    func composerResumeSendsOriginalCheckpointOnly(_ scenario: String) async throws {
        try await exerciseComposerResume(scenario)
    }

    @Test func takeoverControlsRequireMatchingHandshakeAndContiguousPackets() throws {
        let route = VoiceRoute(selection: UUID(), language: "en")
        var regular = VoiceGate.pending(route)
        var restricted = VoiceGate.pendingControls(route)
        #expect(regular.receive(.takeoverReady(route)) != .takeoverReady(route))
        #expect(restricted.receive(.takeoverReady(route)) == .takeoverReady(route))
        let target = try #require(DesktopTarget(pid: 100001, bundle: "test.editor", window: nil))
        var speech = TakeoverSpeech(recording: route.recording, checkpoint: UUID(), target: target)
        let now = ContinuousClock.now
        speech.observe(1, captured: now - .seconds(3))
        #expect(speech.consume(1...1, now: now) == nil)
        speech.observe(3, captured: now)
        #expect(speech.consume(1...3, now: now) == nil)
        #expect(speech.consume(3...3, now: now) == nil)
        speech.observe(4, captured: now)
        #expect(speech.consume(4...4, now: now) == now)
        #expect(speech.consume(4...4, now: now) == nil)
    }

    @Test(arguments: ["spoken", "editing", "stale", "delayedClick", "beforeConfirmation", "wrongRecording", "wrongTarget", "orderedStop",
                      "orderedMicOff", "spokenChanged", "spokenStopDuringObservation", "restartRefused",
                      "movingPointer", "stillPointer", "motionDuringObservation",
                      "staged", "replaceVoice", "protectTyped", "canvas", "typedCanvas", "reviewCanvas"])
    func spokenTakeoverRequiresFreshIntent(_ scenario: String) async throws {
        try await exerciseComposerResume(scenario)
    }

    private func waitForBridge(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }

    // Hold MainActor delivery while the independent socket reader processes a terminal frame.
    private func sendWhileDeliveryHeld(_ source: BrainConnection, gate: LiveExecutionAuthority) -> Bool {
        Task.detached { try await source.pauseTask() }
        let deadline = ContinuousClock.now + .seconds(2)
        while !gate.takeoverVetoed && ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.002) }
        return gate.takeoverVetoed
    }

    @Test(.enabled(if: brainPython != nil, "Requires the brain test environment"), .timeLimit(.minutes(1)),
          arguments: ["earlyStop", "earlyMicOff", "earlyDisconnect", "earlyUnavailable",
                      "lateStop", "lateMicOff", "lateDisconnect", "lateUnavailable", "stopped",
                      "blocked", "fast", "fast-ready", "timeout", "success",
                      "observeStop", "observeMicOff", "startupStop", "startupMicOff", "startupDeviceLost",
                      "inFlightStop", "inFlightSendStop", "inFlightLostStop", "startupQueuedStop",
                      "startupQueuedMicOff", "startupGap", "transfer"])
    func retiringVoiceCancelsAcrossObservation(_ scenario: String) async throws {
        try await SharingSessionTests().withRecordedBrain(voice: true) { url, token, requests in
            let folder = requests.deletingLastPathComponent()
            func mark(_ name: String) throws { try Data().write(to: folder.appending(path: name)) }
            func lines(_ name: String) -> [String] {
                let text = try? String(contentsOf: folder.appending(path: name), encoding: .utf8)
                return (text ?? "").split(separator: "\n").map(String.init)
            }
            let duringObservation = scenario.hasPrefix("observe")
            let duringStartup = scenario.hasPrefix("startup") || scenario.hasPrefix("inFlight") || scenario == "transfer"
            let pcm = duringObservation || duringStartup
            if duringStartup { try mark("hold-start") }
            if duringStartup && scenario != "transfer" { try mark("early-action") }
            defer { try? mark("release-start"); try? mark("release-final") }
            try mark("ordered-stop")
            if !pcm && scenario.hasSuffix("MicOff") { try mark("ordered-mic-off") }
            if scenario.hasSuffix("Disconnect") { try mark("disconnect") }
            if scenario.hasSuffix("Unavailable") { try mark("unavailable") }
            if ["blocked", "fast-ready", "stopped"].contains(scenario) { try mark(scenario) }
            if ["fast", "fast-ready", "timeout"].contains(scenario) { try mark("fast") }
            let target = try #require(DesktopTarget(pid: 100001, bundle: "test.editor", window: nil))
            try await running(foreground: { target }) { session, old, id in
                session.setHUDVisible(true)
                session.boundTarget = target
                session.handleTakeover(.init(kind: .mouseClick, timestampMs: 1000), gate: old)
                try #require(session.pausedTask == id)
                let a = LiveExecutionAuthority(mode: .drive, controlsOnly: true)
                let b = LiveExecutionAuthority(mode: .drive)
                func connect(_ gate: LiveExecutionAuthority) async throws -> BrainConnection {
                    try #require(gate.admit { { true } })
                    let conn = BrainConnection(url: url, ownerToken: token, authority: gate)
                    try await conn.connect(mode: .drive, driveConsent: true, reportTaskStarts: true,
                                           refreshVoice: true, localOnly: false,
                                           expectedProviders: ["codex-acp:model", "antigravity-acp:model"])
                    return conn
                }
                let source = try await connect(a)
                let replacement = try await connect(b)
                let first = VoiceRoute(selection: UUID(), language: "en")
                let next = VoiceRoute(selection: UUID(), language: "en")
                let early = scenario.hasPrefix("early")
                let stalled = scenario.hasPrefix("late") || scenario == "stopped"
                var observations = 0
                var fenced = false
                var cleaned = false
                var device: UUID?
                @MainActor func capture(_ text: String, seq: UInt32) async throws {
                    let id = try #require(device)
                    try #require(session.captureID == id && session.micEnabled && session.isLiveStreaming)
                    try text.write(to: folder.appending(path: "utterance"), atomically: true, encoding: .utf8)
                    // 200 ms voiced PCM16 at 24 kHz followed by 520 ms of silence.
                    var samples = [Float](repeating: 0, count: 36 * 480)
                    if !text.isEmpty {
                        for i in 0..<(10 * 480) { samples[i] = 0.42 * sin(Float(i) * .pi / 40) }
                    }
                    let (data, rms) = PCM16Resampler.encodeFloat32ToPCM16(samples)
                    let packet = AudioCaptureChunk(seq: seq, generation: 1, pcm16: data, rms: rms,
                        captureStart: .now, tapSequence: scenario == "startupGap" && seq == 2 ? 3 : UInt64(seq))
                    if seq == 2 && (scenario.hasPrefix("startupQueued") || ["startupGap", "transfer"].contains(scenario)) {
                        try mark("release-start")
                        try await waitForBridge { session.retiringVoice?.cutover != nil }
                        try #require(!b.commitWrite() && session.confirmedVoice == first)
                        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "draining").path))
                    }
                    await session.deliverCapturedAudio(packet, deviceSession: id)
                }
                session.submissionFixture = .init(connect: { owner, mode in
                    owner.connection = replacement
                    owner.authority = b
                    owner.connectedMode = mode
                }, observe: { owner, conn, requested in
                    try #require(conn === replacement && requested == target && owner.retiringVoice?.connection === source)
                    observations += 1
                    owner.boundTarget = target
                    let executor = DesktopActionExecutor(ownerToken: token, authority: b)
                    let scope = WindowCaptureScope(pid: 100001, bundle: target.bundle, windowID: 15,
                        bounds: CGRect(x: 0, y: 0, width: 400, height: 300),
                        display: DisplayGeometry(id: 3, widthPt: 1440, heightPt: 900, scale: 2))
                    executor.syntheticWindow = .init(target: target, scope: scope,
                        observation: DesktopObservation(bundleID: target.bundle, elements: []))
                    owner.executor = executor
                    await owner.installEventReader(on: conn)
                    if duringObservation {
                        try #require(!b.commitWrite() && !b.hasUnresolvedWrite)
                        try await capture(scenario.hasSuffix("MicOff") ? "Mic off" : "Stop", seq: 2)
                        try await waitForBridge { owner.connection == nil && !owner.micEnabled }
                        cleaned = true
                    } else if stalled {
                        fenced = sendWhileDeliveryHeld(source, gate: a) && !b.commitWrite()
                        try await waitForBridge { owner.retiringVoice == nil && owner.connection == nil }
                        cleaned = true
                    } else if scenario == "success" {
                        let c = LiveExecutionAuthority(mode: .drive, controlsOnly: true)
                        let unrelated = try await connect(c)
                        let events = await unrelated.eventStream()
                        try await unrelated.pauseTask()
                        for await event in events {
                            if case .sessionCreated = event { continue }
                            break
                        }
                        try #require(c.takeoverVetoed && b.isActive && !a.takeoverVetoed)
                        await unrelated.stopAndDisconnect()
                    }
                }, simulatedMicrophone: next, confirmationTimeout: scenario == "timeout" ? .seconds(1) : nil)
                defer { session.submissionFixture = nil }
                session.connection = source
                session.authority = a
                session.boundTarget = target
                session.captureDeviceCurrent = { true }
                session.takeoverHandsOff = { _ in
                    if early { fenced = sendWhileDeliveryHeld(source, gate: a) }
                    return true
                }
                session.requestedVoice = first
                session.micEnabled = true
                await session.installEventReader(on: source)
                let reader = try #require(session.eventLoopTask)
                try await source.setLive(true, route: first, controlsOnly: true)
                try await waitForBridge { session.canSpeakContinue }
                device = session.captureID
                if pcm {
                    try await capture("Canopy, continue", seq: 1)
                } else {
                    session.takeoverSpeech?.observe(1, captured: .now)
                    session.takeoverSpeech?.sends.lastTap = 1
                    try await source.pauseTask()
                    if scenario == "success" || scenario == "fast-ready" {
                        try await waitForBridge { session.retiringVoice?.cutover != nil }
                        try await capture("", seq: 2)
                    }
                }
                if pcm {
                    if duringObservation {
                        try await waitForBridge { cleaned }
                    } else {
                        try await waitForBridge { !lines("restarts").isEmpty }
                        if scenario != "transfer" {
                            try await waitForBridge { session.retiringVoice?.heldAction != nil }
                        }
                        try #require(session.confirmedVoice == first)
                        try #require(!b.commitWrite())
                        try #require(!b.hasUnresolvedWrite)
                        try FileManager.default.removeItem(at: folder.appending(path: "heard"))
                        if ["inFlightStop", "inFlightLostStop"].contains(scenario) { try mark("delay-final") }
                        let word = scenario.hasSuffix("MicOff") ? "Mic off" : "Stop"
                        if scenario == "inFlightSendStop" {
                            session.sendVoicePCM = { [weak session] conn, bytes, seq in
                                if seq == 3 {
                                    try #require(conn === replacement)
                                    return try await conn.sendAudioPCM16(bytes, seq: seq)
                                }
                                try #require(conn === source && seq == 2)
                                try mark("release-start")
                                try await waitForBridge { session?.retiringVoice?.cutover != nil }
                                let silence = AudioCaptureChunk(seq: 3, generation: 1, pcm16: Data(count: 960),
                                    rms: 0, captureStart: .now)
                                let captureID = try #require(device)
                                await session?.deliverCapturedAudio(silence, deviceSession: captureID)
                                try await waitForBridge { lines("packets").contains("replacement 3") }
                                #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "draining").path))
                                #expect(!b.commitWrite())
                                try await conn.sendAudioPCM16(bytes, seq: seq)
                            }
                        }
                        if scenario == "startupDeviceLost" { session.captureDeviceCurrent = { false } }
                        try await capture(scenario == "transfer" ? "Canopy, actually, use Monday" : word, seq: 2)
                        if scenario != "startupDeviceLost" && scenario != "startupGap" {
                            try await waitForBridge { FileManager.default.fileExists(atPath: folder.appending(path: "heard").path) }
                        }
                        if scenario == "inFlightLostStop" {
                            try await capture("Canopy, continue", seq: 3)
                            try await waitForBridge { lines("recognized") == ["resume", "resume"] }
                            try #require(FileManager.default.fileExists(atPath: folder.appending(path: "stop-cancelled").path))
                            try #require(session.retiringVoice?.heldAction != nil && !b.commitWrite())
                            try mark("release-start")
                        }
                        if ["transfer", "inFlightStop", "inFlightLostStop"].contains(scenario) {
                            if scenario == "inFlightStop" { try mark("release-start") }
                            try await waitForBridge { session.retiringVoice?.cutover != nil }
                            if scenario == "transfer" {
                                try await waitForBridge { lines("recognized").count == 2 }
                            }
                            try await capture("", seq: scenario == "inFlightLostStop" ? 4 : 3)
                            if scenario == "inFlightStop" {
                                try await waitForBridge { FileManager.default.fileExists(atPath: folder.appending(path: "draining").path) }
                                try #require(!b.commitWrite() && !b.hasUnresolvedWrite)
                                try mark("release-final")
                            }
                        }
                    }
                    if scenario == "transfer" {
                        try await waitForBridge { session.confirmedVoice == next && session.retiringVoice == nil }
                        #expect(session.pendingCorrection == nil && reader.isCancelled && b.isActive)
                        #expect(lines("recognized") == ["resume", "actually, use Monday"])
                        let permitsInput = b.consume { true }
                        #expect(permitsInput)
                        try await waitForBridge { lines("packets").count == 3 }
                        #expect(lines("packets") == ["controls 1", "controls 2", "replacement 3"])
                    } else {
                        try await waitForBridge { session.connection == nil && !session.micEnabled }
                        if scenario == "startupDeviceLost" || scenario == "startupGap" {
                            #expect(lines("packets") == ["controls 1"])
                        } else {
                            if scenario == "inFlightLostStop" {
                                #expect(lines("packets").filter { $0.hasPrefix("controls") } == ["controls 1", "controls 2", "controls 3"])
                                #expect(FileManager.default.fileExists(atPath: folder.appending(path: "draining").path))
                            } else {
                                #expect(lines("packets").filter { $0.hasPrefix("controls") } == ["controls 1", "controls 2"])
                                if !["inFlightStop", "inFlightSendStop"].contains(scenario) { #expect(lines("packets").count == 2) }
                            }
                            #expect(a.takeoverVetoed)
                        }
                        #expect(!b.isActive && reader.isCancelled && !b.commitWrite())
                        #expect(session.captureID == nil && !session.isRunning && b.lastWriteTimestamp == nil)
                    }
                } else if early {
                    try await waitForBridge { fenced && !session.micEnabled }
                    #expect(observations == 0 && session.submissionFixture?.task == nil)
                } else if stalled {
                    try await waitForBridge { cleaned }
                    #expect(fenced && !b.isActive && reader.isCancelled)
                } else if scenario == "success" {
                    try await waitForBridge { session.confirmedVoice == next && session.retiringVoice == nil }
                    #expect(b.isActive && reader.isCancelled && session.taskStarted)
                } else if scenario == "fast-ready" {
                    try await waitForBridge { !session.isRunning && session.confirmedVoice == next && session.retiringVoice == nil }
                    #expect(b.isActive && reader.isCancelled && session.retiringVoice == nil)
                } else if scenario == "timeout" {
                    try await waitForBridge { session.voiceStartFailure == .confirmation && session.connection == nil }
                    #expect(!b.isActive && reader.isCancelled && !session.micEnabled)
                } else if scenario == "blocked" {
                    try await waitForBridge { !lines("resumes").isEmpty && !session.isRunning }
                    #expect(!session.micEnabled && session.retiringVoice == nil)
                } else {
                    try await waitForBridge { !session.isRunning && !lines("restarts").isEmpty }
                    try #require(session.retiringVoice?.connection === source && !reader.isCancelled)
                    try await source.pauseTask()
                    try await waitForBridge { session.connection == nil && !session.micEnabled }
                    #expect(!b.isActive && reader.isCancelled)
                }
                #expect(lines("resumes") == (early || stalled || duringObservation ? [] : [id.uuidString.lowercased()]))
                #expect(lines("restarts") == (duringStartup || ["success", "fast", "fast-ready", "timeout"].contains(scenario) ? [next.recording.uuidString] : []))
                #expect(session.retiringVoice == nil && session.pendingApproval == nil && !b.hasUnresolvedWrite)
                if !["success", "fast-ready", "transfer"].contains(scenario) { #expect(!session.isLiveStreaming) }
                session.emergencyStop()
                await replacement.stopAndDisconnect()
                await source.stopAndDisconnect()
            }
        }
    }

    private func exerciseComposerResume(_ scenario: String, checkpoint: UUID = UUID(),
                                        sessionID: String = "offline", control: BrainServerEvent? = nil,
                                        send: @escaping @MainActor (Data) throws -> Void = { _ in }) async throws {
        let target = try #require(DesktopTarget(pid: 100001, bundle: "test.editor", window: nil))
        var focused: DesktopTarget? = target
        try await running(foreground: { focused }, checkpoint: checkpoint) { session, oldGate, id in
            session.setHUDVisible(true)
            session.boundTarget = target
            let hiddenSteps = session.taskSteps
            session.taskSteps = []
            let old = try #require(session.connection)
            if scenario == "navigation" || scenario == "discardNavigation" {
                let raw = #"{"type":"action.execute","data":{"cmd_id":"pan","kind":"canvas","args":{"canvas_op":"pan"}}}"#
                oldGate.received(try #require(BrainServerEvent.parse(jsonString: raw)))
                try #require(!oldGate.needsCanvasProof)
            }
            if ["canvas", "typedCanvas", "reviewCanvas"].contains(scenario) {
                let raw = #"{"type":"action.execute","data":{"cmd_id":"map","kind":"canvas","args":{"canvas_op":"draw"}}}"#
                oldGate.received(try #require(BrainServerEvent.parse(jsonString: raw)))
                try #require(oldGate.needsCanvasProof)
            }
            session.handleTakeover(.init(kind: .mouseClick, timestampMs: 1000), gate: oldGate)
            try #require(session.pausedTask == id && session.connection == nil)
            if scenario == "discardNavigation" {
                try #require(session.statusLine.contains("Type Resume"))
                discardFromPanel(session, expected: "Paused task discarded.")
                #expect(session.drivePause.revoked.contains(id))
                for text in ["Continue", "Resume", "Keep going!"] {
                    #expect(!session.submitCommand(text, mode: .drive, notes: nil, typed: true))
                    #expect(session.statusLine == "No paused task in this conversation.")
                    #expect(session.connection == nil && !session.isRunning && session.pausedTask == nil)
                }
                return
            }
            if scenario == "typedCanvas" || scenario == "reviewCanvas" {
                try #require(session.drivePause.needsCanvasProof)
                #expect(!session.submitCommand("Resume", mode: .drive, notes: nil,
                                               confirmedResume: scenario == "reviewCanvas", typed: true))
                #expect(session.pausedTask == id && !session.isRunning && session.connection == nil)
                return
            }
            let workspaceReview = scenario == "workspaceReview" || scenario == "workspaceCancel"
            let needsReview = scenario == "review" || workspaceReview
            if needsReview {
                var aged = DrivePause()
                aged.hold(id, now: .now - .seconds(301))
                session.drivePause = aged
            }

            let gate = LiveExecutionAuthority(mode: .drive)
            let connection = BrainConnection(authority: gate)
            await connection.beginEnvelopeLoopback(session: sessionID)
            var observations = 0
            session.submissionFixture = .init(connect: { owner, mode in
                try #require(mode == .drive && owner.authority == nil && connection !== old)
                try #require(gate.admit { { true } })
                owner.connection = connection
                owner.authority = gate
                owner.connectedMode = mode
            }, observe: { owner, conn, requested in
                try #require(conn === connection && requested == target && !oldGate.isActive)
                observations += 1
                owner.boundTarget = target
                if scenario == "changed" || scenario == "spokenChanged" { focused = nil }
                if scenario == "stopDuringObservation" || scenario == "spokenStopDuringObservation" {
                    try #require(owner.connection === conn && owner.drivePause.isResuming)
                    owner.stopTask()
                }
            })
            defer { session.submissionFixture = nil }
            if needsReview || ["fresh", "navigation", "changed", "stopDuringObservation"].contains(scenario) {
                session.draft.editorText.wrappedValue = "Resume"
                try #require(session.submitDraft())
            } else {
                let controls = LiveExecutionAuthority(mode: .drive, controlsOnly: true)
                try #require(controls.admit { { true } })
                controls.pauseForCorrection()
                let event = control ?? .takeoverControl(UUID(), "resume", 1...1)
                guard case .takeoverControl(let recording, _, _) = event else {
                    Issue.record("Missing helper control")
                    return
                }
                session.connection = BrainConnection(authority: controls)
                session.authority = controls
                session.boundTarget = target
                listen(session, at: .now)
                session.requestedVoice = VoiceRoute(selection: UUID(), recording: recording, language: "auto")
                session.captureID = UUID()
                session.captureDeviceCurrent = { true }
                var editing = scenario == "editing"
                session.takeoverHandsOff = { _ in !editing }
                session.takeoverSpeech = TakeoverSpeech(recording: recording, checkpoint: id, target: target)
                let delivered = ContinuousClock.now
                let pointerCase = ["movingPointer", "stillPointer", "motionDuringObservation"].contains(scenario)
                let queued = scenario == "delayedClick" || scenario == "beforeConfirmation" || pointerCase
                let start = delivered - .seconds(scenario == "stale" ? 3 : queued ? 1 : 0)
                session.acceptAudioAfter = scenario == "beforeConfirmation" ? start + .milliseconds(10) : start - .seconds(1)
                let chunk = AudioCaptureChunk(seq: 1, generation: 1, pcm16: Data(repeating: 0, count: 4_800),
                                              rms: 0.2, captureStart: start)
                let destination = session.audioDestination(for: chunk)
                #expect((destination == nil) == (scenario == "beforeConfirmation"))
                var checked: [ContinuousClock.Instant] = []
                if pointerCase {
                    // Recognition arrives one second after onset. Motion stopped 600 ms ago,
                    // but overlapped speech. The still case last moved 500 ms before onset.
                    session.takeoverHandsOff = { captured in
                        checked.append(captured)
                        let now = observations == 0 ? delivered : delivered + .milliseconds(200)
                        let lastMotion: ContinuousClock.Instant
                        if scenario == "motionDuringObservation" && observations > 0 {
                            lastMotion = delivered + .milliseconds(100)
                        } else {
                            lastMotion = scenario == "movingPointer" ? start + .milliseconds(400) : start - .milliseconds(500)
                        }
                        let age = (now - lastMotion).components
                        let seconds = Double(age.seconds) + Double(age.attoseconds) / 1e18
                        return TakeoverSpeech.handsOff(since: captured, now: now, buttonDown: { _ in false },
                                                       secondsSince: { $0 == .mouseMoved ? seconds : 60 })
                    }
                } else if queued {
                    // A click 50 ms into this packet looks quiet at delivery one second later.
                    let click = start + .milliseconds(50)
                    session.takeoverHandsOff = { captured in
                        checked.append(captured)
                        return captured - click >= .milliseconds(400)
                    }
                }
                try #require(session.canSpeakContinue == (scenario != "canvas") && !controls.commitWrite())
                if scenario == "wrongTarget" { focused = nil }
                if scenario == "orderedStop" { controls.received(.spokenTaskStop) }
                if scenario == "orderedMicOff" { controls.received(.spokenMicOff) }
                if scenario == "wrongRecording" {
                    await session.handleServerEvent(.takeoverControl(UUID(), "resume", 1...1))
                } else if scenario == "protectTyped" {
                    session.pendingCorrection = "actually, use Tuesday"
                    await session.handleServerEvent(.takeoverControl(recording, "actually, use Monday", 1...1))
                    session.takeoverSpeech?.observe(2, captured: .now)
                    await session.handleServerEvent(.takeoverControl(recording, "resume", 2...2))
                    #expect(session.pendingCorrection == "actually, use Tuesday")
                    #expect(session.pendingCorrectionDraft?.voiceDerived == false && !session.canSpeakContinue)
                } else if scenario == "staged" || scenario == "replaceVoice" {
                    await session.handleServerEvent(.takeoverControl(recording, "actually, use Friday", 1...1))
                    try #require(session.pendingCorrection == "actually, use Friday")
                    #expect(session.pendingCorrectionDraft?.voiceDerived == true)
                    if scenario == "replaceVoice" {
                        session.takeoverSpeech?.observe(2, captured: .now)
                        await session.handleServerEvent(.takeoverControl(recording, "actually, use Monday", 2...2))
                        #expect(session.pendingCorrection == "actually, use Monday")
                        #expect(session.pendingCorrectionDraft?.voiceDerived == true)
                        session.takeoverSpeech?.observe(3, captured: .now)
                        await session.handleServerEvent(.takeoverControl(recording, "resume", 3...3))
                    }
                } else {
                    await session.handleServerEvent(event)
                    editing = false
                    await session.handleServerEvent(event)
                }
                if scenario == "delayedClick" || scenario == "movingPointer" { #expect(checked == [start]) }
                if scenario == "beforeConfirmation" { #expect(checked.isEmpty) }
                if !["spoken", "spokenChanged", "spokenStopDuringObservation", "replaceVoice", "restartRefused",
                     "stillPointer", "motionDuringObservation"].contains(scenario) {
                    #expect(session.pausedTask == id && !session.isRunning && observations == 0)
                    #expect(session.submissionFixture?.task == nil && !controls.commitWrite())
                    return
                }
            }
            if needsReview {
                try #require(session.showsPausedTaskReview && !session.showsTaskSteps && session.submissionFixture?.task == nil)
                let before = await connection.loopbackEnvelopes
                #expect(before?.isEmpty == true)
                if workspaceReview {
                    let workspace = WorkspaceView(liveSession: session)
                    let originalConversation = session.progressConversation
                    if scenario == "workspaceReview" {
                        try RenderSupport.pictures("workspace-empty-checkpoint-review", of: workspace, looks: [.light])
                    }
                    session.progressConversation = UUID()
                    session.taskSteps = hiddenSteps
                    #expect(!session.showsPausedTaskReview && !session.showsTaskSteps)
                    session.confirmPausedTask()
                    #expect(session.submissionFixture?.task == nil && session.pausedTask == id)
                    if scenario == "workspaceReview" {
                        try RenderSupport.pictures("workspace-other-conversation-checkpoint", of: workspace, looks: [.light])
                    }
                    session.taskSteps = []
                    session.progressConversation = originalConversation
                    if scenario == "workspaceCancel" {
                        session.stopTask()
                        #expect(session.pausedTask == nil && session.drivePause.revoked.contains(id))
                        #expect(session.submissionFixture?.task == nil && observations == 0)
                        #expect(await connection.loopbackEnvelopes?.isEmpty == true)
                        return
                    }
                    session.confirmPausedTask()
                } else {
                    let panel = PanelConnection(session: session, stopPending: false, mode: .act,
                                                openPip: {}, openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {})
                    _ = panel.perform(.continueTask)
                }
            }
            let submitted = try #require(session.submissionFixture?.task)
            await submitted.value
            #expect(observations == 1 && !oldGate.commitWrite())
            #expect(session.micEnabled == (session.retiringVoice != nil))
            #expect(!session.screenCaptureEnabled && session.pendingApproval == nil)
            let sent = await connection.loopbackEnvelopes
            let frames = try #require(sent)
            if ["stopDuringObservation", "spokenStopDuringObservation", "spokenChanged", "motionDuringObservation"].contains(scenario) {
                #expect(!session.resumeLiveMicrophone && session.retiringVoice == nil)
                #expect(session.connection == nil && !session.isRunning && !gate.isActive)
                #expect(session.drivePause.revoked.contains(id))
                // Disconnect may already have emitted the cleanup acknowledgement.
                for frame in frames {
                    let decoded = try JSONSerialization.jsonObject(with: frame)
                    let envelope = try #require(decoded as? [String: Any])
                    #expect(envelope["type"] as? String == "task.dismiss")
                }
                return
            }
            if scenario == "changed" {
                #expect(frames.isEmpty)
                return
            }
            try checkResume(frames, checkpoint: id, confirmed: needsReview,
                            correction: scenario == "replaceVoice" ? "actually, use Monday" : "")
            if scenario == "restartRefused" {
                // No replacement route is available. Refuse synchronously even though
                // the original controls-only capture is still active.
                session.taskStarted = true
                try #require(session.isRunning && gate.isActive && session.voiceStartIssue == .helper)
                try #require(session.retiringVoice?.connection.authority?.takeoverVetoed == false)
                await session.handleServerEvent(.taskProgress(id, []))
                #expect(!gate.isActive && !gate.commitWrite() && !gate.hasUnresolvedWrite)
                #expect(session.connection == nil && session.retiringVoice == nil && session.authority == nil)
                #expect(!session.isRunning && !session.taskStarted && !session.micEnabled && session.requestedVoice == nil)
                return
            }
            try send(frames[0])
            gate.revoke()
            do {
                try await connection.resumeTask(id, correction: nil, confirmed: true)
                Issue.record("Revoked authority dispatched another Resume")
            } catch is CancellationError {}
            let after = await connection.loopbackEnvelopes
            #expect(after == frames)
        }
    }
#endif

    @Test(arguments: ["fresh", "steps", "review", "expired", "conversation", "privacy", "noWindow", "wrongScopeAtStop", "revoked"])
    func typedResumeAfterTakeover(_ scenario: String) async throws {
        let target = try #require(DesktopTarget(pid: 100001, bundle: "test.editor", window: nil))
        try await running(foreground: { scenario == "noWindow" ? nil : target }) { session, gate, id in
            session.boundTarget = target
            if scenario != "steps" { session.taskSteps = [] }
            if scenario == "wrongScopeAtStop" { session.progressConversation = UUID() }
            if scenario == "revoked" {
                session.drivePause.hold(id)
                session.drivePause.stop()
            }
            session.pendingApproval = "Old approval"
            session.handleTakeover(.init(kind: .keyPress, timestampMs: 1000), gate: gate)
            if scenario == "wrongScopeAtStop" || scenario == "revoked" {
                #expect(session.pausedTask == nil && !session.statusLine.contains("Type Resume"))
                #expect(!session.isRunning && !gate.commitWrite())
                return
            }
            try #require(session.pausedTask == id && session.showsTaskSteps == (scenario == "steps"))
            try #require(session.statusLine.contains("Type Resume"))
            if scenario == "conversation" { session.progressConversation = UUID() }
            if scenario == "privacy" { session.progressPrivate.toggle() }
            if scenario == "review" || scenario == "expired" {
                var aged = DrivePause()
                aged.hold(id, now: .now - .seconds(scenario == "review" ? 301 : 1801))
                session.drivePause = aged
            }
            session.draft.editorText.wrappedValue = "Resume"
            try #require(session.draft.isTypedSubmission("Resume"))
            // Cancel synchronously before the queued MainActor connection can start.
            defer { session.emergencyStop() }
            let accepted = session.submitDraft()
            switch scenario {
            case "fresh", "steps":
                #expect(accepted && session.drivePause.isResuming && session.isRunning)
                #expect(!session.drivePause.revoked.contains(id))
            case "review":
                #expect(accepted && session.drivePause.reviewing && session.pausedTask == id)
                #expect(!session.isRunning)
                session.confirmPausedTask()
                #expect(session.drivePause.isResuming && session.isRunning)
            case "expired":
                #expect(session.pausedTask == nil && session.drivePause.revoked.contains(id))
                #expect(!session.isRunning && !session.drivePause.isResuming)
            case "privacy":
                #expect(accepted && session.statusLine.contains("Private mode"))
                #expect(session.pausedTask == nil && session.drivePause.revoked.contains(id))
                #expect(!session.isRunning && !session.drivePause.isResuming)
            default:
                #expect(!accepted && !session.isRunning && !session.drivePause.isResuming)
                #expect(session.pausedTask == id)
            }
            #expect(session.connection == nil && session.pendingApproval == nil && !gate.commitWrite())
            #expect(!session.screenCaptureEnabled && !session.micEnabled && !session.isLiveStreaming)
        }
    }

    @Test(arguments: [true, false])
    func takeoverKeepsCheckpointWhenCaptureIsUnavailable(inTarget: Bool) async throws {
        let target = try #require(DesktopTarget(pid: 100001, bundle: "test.editor", window: nil))
        try await running(foreground: { inTarget ? target : nil }) { session, gate, id in
            session.boundTarget = target
            listen(session, at: .now)
            session.handoffConnect = { _ in Issue.record("Takeover must not start a voice socket") }
            var event = TakeoverEvent(kind: .keyPress, timestampMs: 1000)
            event.inTargetApp = inTarget
            session.handleTakeover(event, gate: gate)
            await session.voiceHandoff?.value
            #expect(session.pausedTask == id && session.taskState == .ended(.takenOver))
            #expect(!session.isRunning && !session.micEnabled && !session.isLiveStreaming)
            #expect(session.voiceHandoff == nil && session.connection == nil && !gate.commitWrite())
            #expect(session.statusLine.contains("Type Resume"))
            session.stopTask()
            #expect(session.pausedTask == nil)
        }
    }

    @Test(arguments: [true, false])
    func muteKeepsConfirmedPauseButNoMediaGrants(spoken: Bool) async throws {
        try await running { session, gate, id in
            listen(session, at: .now)
            let retired = try #require(session.requestedVoice)
            await session.handleServerEvent(.taskPausing)
            await session.handleServerEvent(.taskPaused(resumeID: id, uncertain: false))
            try #require(session.pausedTask == id && session.correctionPhase == .parked)
            session.resumeLiveMicrophone = true
            session.correctionScreenTarget = DesktopTarget(pid: 100001, bundle: "test.editor", window: nil)
            if spoken {
                let raw = #"{"type":"live.state","session":"s","data":{"state":"stopped","control":"mic_off"}}"#
                let event = try #require(BrainServerEvent.parse(jsonString: raw, expectedSession: "s"))
                await session.handleServerEvent(event)
            } else {
                session.setMicrophoneEnabled(false)
            }
            await session.handleServerEvent(.voiceReady(retired))
            #expect(session.pausedTask == id && !session.isRunning && session.connection == nil)
            #expect(!session.micEnabled && !session.resumeLiveMicrophone && session.correctionScreenTarget == nil)
            #expect(session.correctionPhase == .idle && !gate.commitWrite())
            session.doubleEscape(inputMs: nil)
            #expect(session.pausedTask == nil)
        }
    }

    @Test func earlierBrainPauseStillRequiresNewSpeechToResume() async throws {
        try await running { session, gate, id in
            let start = ContinuousClock.now
            listen(session, at: start)
            session.observeVoiceLevel(0.16, samples: 960, seq: 1, now: start + .milliseconds(40))
            await session.handleServerEvent(.taskPausing)
            await session.handleServerEvent(.taskPaused(resumeID: id, uncertain: false))
            session.observeVoiceLevel(0.16, samples: 960, seq: 2, now: start + .milliseconds(80))
            await session.handleServerEvent(.liveCorrection("Canopy, resume", packets: 1...2))
            #expect(session.correctionPhase == .parked && session.pausedTask == id)
            #expect(!gate.commitWrite())
        }
    }

    @Test func uncertainWriteKeepsWarningAndCannotResumeAfterNoise() async throws {
        try await running { session, gate, id in
            let start = ContinuousClock.now
            listen(session, at: start)
            try #require(gate.commitWrite())
            for i in 1...3 {
                session.observeVoiceLevel(0.18, samples: 960, seq: UInt32(i), now: start + .milliseconds(i * 40))
            }
            session.completeLiveCorrectionPause(resumeID: id, uncertain: false)
            let warning = session.statusLine
            #expect(warning.contains("Check the target"))
            await session.handleServerEvent(.liveCorrection("Canopy, hello", packets: 1...3))
            #expect(session.statusLine == warning)
            #expect(session.pausedTask == nil && !gate.commitWrite())
            _ = session.sendCommand("Resume", mode: .drive)
            #expect(!session.isRunning && !gate.commitWrite())
        }
    }

    @Test func falseAlarmStillRequiresResumeReview() async throws {
        try await running { session, gate, id in
            let start = ContinuousClock.now
            listen(session, at: start)
            for seq in UInt32(1)...3 {
                session.observeVoiceLevel(0.16, samples: 960, seq: seq, now: start + .milliseconds(Int(seq) * 40))
            }
            session.completeLiveCorrectionPause(resumeID: id, uncertain: false)
            await session.handleServerEvent(.voiceFeedback("Please repeat"))
            try #require(session.pausedTask == id)
            var aged = DrivePause()
            aged.hold(id, now: start - .seconds(301))
            session.drivePause = aged
            session.observeVoiceLevel(0.22, samples: 960, seq: 4, now: start + .milliseconds(160))
            await session.handleServerEvent(.liveCorrection("Canopy, resume", packets: 4...4))
            #expect(session.drivePause.reviewing)
            #expect(!gate.isActive && !session.isRunning)
        }
    }

    @Test func debounceSurvivesQuickResumeAndTracksAmbientSound() {
        var detector = LocalVoicePause()
        let start = ContinuousClock.now
        for i in 1...30 {
            let hit = detector.observe(0.14, samples: 960, seq: UInt32(i), running: i > 20,
                                       now: start + .milliseconds(i * 40))
            #expect(!hit)
        }
        detector.startRecording()
        for i in 1...3 {
            let hit = detector.observe(0.14, samples: 960, seq: UInt32(i), running: true,
                                       now: start + .milliseconds(1200 + i * 40))
            #expect(hit == (i == 3))
        }
        detector.startRecording()
        for i in 1...3 {
            let hit = detector.observe(0.14, samples: 960, seq: UInt32(i), running: true,
                                       now: start + .milliseconds(1320 + i * 40))
            #expect(!hit)
        }
        for i in 4...6 {
            let hit = detector.observe(0.22, samples: 960, seq: UInt32(i), running: true,
                                       now: start + .milliseconds(2700 + i * 40))
            #expect(hit == (i == 6))
        }
    }

    @Test func typedRedirectFencesWritesAndStagesOnlyTheLastChange() async throws {
        try await running { session, gate, id in
            session.nativeActionPending = true
            session.draft.editorText.wrappedValue = "Wait, keep the latest three"
            try #require(session.submitDraft())
            #expect(!gate.commitWrite())
            #expect(session.correctionPhase == .draining)
            #expect(session.sendCommand("Resume", mode: .drive))
            #expect(session.pausedTask == nil)
            session.nativeActionPending = false
            #expect(session.sendCommand("Wait, keep the latest five", mode: .drive))
            session.completeLiveCorrectionPause(resumeID: id, uncertain: false)
            #expect(session.pendingCorrection == "Instead, keep the latest five")
            #expect(session.pendingCorrectionDraft?.voiceDerived == false)
            #expect(session.pausedTask == id && !session.isRunning && session.connection == nil)
            #expect(!gate.commitWrite())
        }
    }

    @Test func addressedFinalAfterPauseCannotRestartOrOverrideTypedInput() async throws {
        try await running { session, gate, id in
            session.isLiveStreaming = true
            await session.handleServerEvent(.taskPausing)
            #expect(!gate.commitWrite())
            await session.handleServerEvent(.taskPaused(resumeID: id, uncertain: false))
            await session.handleServerEvent(.liveCorrection("Wait, keep the latest two"))
            #expect(session.pendingCorrection == nil)
            let wire = #"{"type":"live.correction","session":"current","data":{"text":"Canopy, wait, keep the latest five"}}"#
            #expect(BrainServerEvent.parse(jsonString: wire, expectedSession: "old") == nil)
            let event = try #require(BrainServerEvent.parse(jsonString: wire, expectedSession: "current"))
            await session.handleServerEvent(event)
            #expect(session.pendingCorrection == "Instead, keep the latest five")
            #expect(session.pendingCorrectionDraft?.voiceDerived == true)
            #expect(session.pausedTask == id && !session.isRunning)
            #expect(session.sendCommand("Wait, keep the latest six", mode: .drive))
            await session.handleServerEvent(event)
            #expect(session.pendingCorrection == "Instead, keep the latest six")
            #expect(session.sendCommand("Stop", mode: .drive))
            #expect(session.pendingCorrection == nil && session.pausedTask == nil)
        }
    }

    @Test func privateInterruptionStopsWithoutHoldingTheChange() async throws {
        try await running { session, gate, _ in
            session.progressPrivate = true
            #expect(session.sendCommand("Wait, keep the latest five", mode: .drive))
            #expect(!gate.isActive && !session.isRunning)
            #expect(session.pendingCorrection == nil && session.pausedTask == nil && session.draft.text.isEmpty)
        }
    }

    @Test(arguments: ["No", "nahi", "नहीं"])
    func parkedSpeechKeepsNegation(cue: String) async throws {
        try await running { session, gate, id in
            session.isLiveStreaming = true
            await session.handleServerEvent(.taskPausing)
            await session.handleServerEvent(.taskPaused(resumeID: id, uncertain: false))
            let request = cue + ", open Mail then keep the latest five"
            await session.handleServerEvent(.liveCorrection("Canopy, " + request))
            #expect(session.pendingCorrection == request)
            #expect(session.pendingCorrectionDraft?.voiceDerived == true)
            #expect(session.pausedTask == id && !gate.commitWrite())
        }
    }

    @Test(arguments: ["No", "nahi", "नहीं"])
    func fallbackDraftKeepsNegation(cue: String) async throws {
        try await running { session, _, id in
            let request = cue + ", open Mail then keep the latest five"
            #expect(session.sendCommand(request, mode: .drive))
            #expect(session.pendingCorrection == request)
            session.completeLiveCorrectionPause(resumeID: id, uncertain: true)
            #expect(session.draft.text == request)
        }
    }

    @Test func interruptBeforeConnectionReturnsDraftForReview() async throws {
        try await running { session, gate, _ in
            session.connection = nil
            session.draft.editorText.wrappedValue = "Wait, open Notes"
            #expect(!session.submitDraft())
            #expect(!gate.isActive && session.pausedTask == nil)
            #expect(session.draft.text == "open Notes" && !session.draft.notice.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func eitherSideCanVetoResume(nativeWrite: Bool) async throws {
        try await running { session, gate, id in
            if nativeWrite { try #require(gate.commitWrite()) }
            #expect(session.sendCommand("Wait, keep the latest five", mode: .drive))
            session.completeLiveCorrectionPause(resumeID: id, uncertain: !nativeWrite)
            #expect(session.pausedTask == nil && session.pendingCorrection == nil)
            #expect(!gate.commitWrite() && !session.isRunning)
            #expect(session.draft.text == "keep the latest five")
            let history = session.conversations.selectedConversation?.entries
            #expect(!session.sendCommand("Resume", mode: .drive))
            #expect(!session.isRunning && session.currentTurn == nil && session.connection == nil)
            #expect(session.grant == nil && session.authority == nil && !gate.commitWrite())
            #expect(session.pausedTask == nil && session.pendingCorrection == nil)
            #expect(session.draft.text == "keep the latest five")
            #expect(session.conversations.selectedConversation?.entries == history)
        }
    }

    /// Guards against routing regressions across idle, running, and paused states:
    /// - While idle, ordinary requests and implicit replacement wording must not be hijacked as mid-task corrections.
    /// - While running or paused, implicit replacement wording and explicit correction leads (including opaque quoted payloads)
    ///   route as corrections, while quoted/meta commands never trigger controls.
    @Test func routingTableAcrossIdleRunningAndPausedStates() async throws {
        struct Case {
            let text: String
            let idleMidTaskCorrection: Bool
            let activeOrPausedControl: Bool
            let activeCommand: LiveCorrectionCommand?
        }

        let cases: [Case] = [
            // Ordinary requests & quoted/meta text: never a control in any state
            .init(text: "Open Safari", idleMidTaskCorrection: false, activeOrPausedControl: false, activeCommand: nil),
            .init(text: "Move the other window left", idleMidTaskCorrection: false, activeOrPausedControl: false, activeCommand: nil),
            .init(text: "Type \"wait\" in the box", idleMidTaskCorrection: false, activeOrPausedControl: false, activeCommand: nil),
            .init(text: "Type stop here", idleMidTaskCorrection: false, activeOrPausedControl: false, activeCommand: nil),
            .init(text: "Type Wait, keep the latest five", idleMidTaskCorrection: false, activeOrPausedControl: false, activeCommand: nil),
            .init(text: "Wait for the download", idleMidTaskCorrection: false, activeOrPausedControl: false, activeCommand: nil),
            .init(text: "I’ll resume after lunch", idleMidTaskCorrection: false, activeOrPausedControl: false, activeCommand: nil),
            .init(text: "Darasal aaj mausam accha hai", idleMidTaskCorrection: false, activeOrPausedControl: false, activeCommand: nil),
            .init(text: "मत रुको", idleMidTaskCorrection: false, activeOrPausedControl: false, activeCommand: nil),
            .init(text: "\"stop\"", idleMidTaskCorrection: false, activeOrPausedControl: false, activeCommand: nil),
            .init(text: "\"Actually, type Friday\"", idleMidTaskCorrection: false, activeOrPausedControl: false, activeCommand: nil),

            // Implicit replacement wording: ordinary while idle, correction only when running or paused
            .init(text: "Open another tab", idleMidTaskCorrection: false, activeOrPausedControl: true, activeCommand: .revise("Instead, Open another tab")),
            .init(text: "Select the next row", idleMidTaskCorrection: false, activeOrPausedControl: true, activeCommand: .revise("Instead, Select the next row")),
            .init(text: "use the other document", idleMidTaskCorrection: false, activeOrPausedControl: true, activeCommand: .revise("Instead, use the other document")),
            .init(text: "दूसरा टैब खोलो", idleMidTaskCorrection: false, activeOrPausedControl: true, activeCommand: .revise("Instead, दूसरा टैब खोलो")),
            .init(text: "agla row select karo", idleMidTaskCorrection: false, activeOrPausedControl: true, activeCommand: .revise("Instead, agla row select karo")),

            // Explicit correction leads (including opaque quoted payloads): always explicit corrections
            .init(text: "Actually, type \"Friday\" instead", idleMidTaskCorrection: true, activeOrPausedControl: true, activeCommand: .revise("Actually, type \"Friday\" instead")),
            .init(text: "Actually, type \"A  B\"", idleMidTaskCorrection: true, activeOrPausedControl: true, activeCommand: .revise("Actually, type \"A  B\"")),
            .init(text: "Actually, type \"It’s ५\"", idleMidTaskCorrection: true, activeOrPausedControl: true, activeCommand: .revise("Actually, type \"It’s ५\"")),
            .init(text: "No, type \"Friday\"", idleMidTaskCorrection: false, activeOrPausedControl: true, activeCommand: .revise("No, type \"Friday\"")),
            .init(text: "Redirect: type \"Friday\"", idleMidTaskCorrection: false, activeOrPausedControl: true, activeCommand: .revise("Instead, type \"Friday\"")),
            .init(text: "Wait, type \"stop\"", idleMidTaskCorrection: false, activeOrPausedControl: true, activeCommand: .revise("Instead, type \"stop\"")),
            .init(text: "Wait, \"Friday\" type karo", idleMidTaskCorrection: false, activeOrPausedControl: true, activeCommand: .revise("Instead, \"Friday\" type karo")),
            .init(text: "रुको, \"शुक्रवार\" लिखो", idleMidTaskCorrection: false, activeOrPausedControl: true, activeCommand: .revise("Instead, \"शुक्रवार\" लिखो")),
            .init(text: "दरअसल, \"शुक्रवार\" लिखो", idleMidTaskCorrection: true, activeOrPausedControl: true, activeCommand: .revise("दरअसल, \"शुक्रवार\" लिखो")),
            .init(text: "wait use the other document", idleMidTaskCorrection: false, activeOrPausedControl: true, activeCommand: .revise("Instead, use the other document")),
            .init(text: "नहीं, दूसरा डॉक्यूमेंट यूज़ करो", idleMidTaskCorrection: true, activeOrPausedControl: true, activeCommand: .revise("नहीं, दूसरा डॉक्यूमेंट यूज़ करो")),
            .init(text: "रुको दूसरा डॉक्यूमेंट यूज़ करो", idleMidTaskCorrection: false, activeOrPausedControl: true, activeCommand: .revise("Instead, दूसरा डॉक्यूमेंट यूज़ करो")),
        ]

        // 1. Idle state
        let idleDomain = "IdleRouting." + UUID().uuidString
        let idleDefaults = try #require(UserDefaults(suiteName: idleDomain))
        defer { idleDefaults.removePersistentDomain(forName: idleDomain) }
        let idleSession = LiveSessionController(defaults: idleDefaults, foreground: { nil },
                                                conversations: ConversationStore(inMemory: true))
        idleSession.activeMode = .drive
        for row in cases {
            #expect(LiveSessionController.isMidTaskCorrection(row.text) == row.idleMidTaskCorrection, "Idle isMidTaskCorrection mismatch for: \(row.text)")
            #expect(!idleSession.correctionControlAvailable(row.text), "Idle correctionControlAvailable must be false for: \(row.text)")
            #expect(idleSession.handleLiveCorrection(row.text, mode: .drive) == .unrecognized, "Idle handleLiveCorrection must be unrecognized for: \(row.text)")
        }

        // 2. Running state
        try await running { session, _, _ in
            for row in cases {
                #expect(session.correctionControlAvailable(row.text) == row.activeOrPausedControl, "Running correctionControlAvailable mismatch for: \(row.text)")
                let parsed = LiveCorrectionCommand(row.text, recognizesCorrection: LiveSessionController.isMidTaskCorrection)
                #expect(parsed == row.activeCommand, "Running LiveCorrectionCommand mismatch for: \(row.text)")
            }
        }

        // 3. Paused state
        #if DEBUG
        let pausedDomain = "PausedRouting." + UUID().uuidString
        let pausedDefaults = try #require(UserDefaults(suiteName: pausedDomain))
        defer { pausedDefaults.removePersistentDomain(forName: pausedDomain) }
        let pausedSession = LiveSessionController(defaults: pausedDefaults, foreground: { nil },
                                                  conversations: ConversationStore(inMemory: true))
        pausedSession.setHUDVisible(true)
        pausedSession.activeMode = .drive
        let steps = try JSONDecoder().decode([TaskStep].self, from: Data(
            #"[{"request":"type \"Thursday\"","condition":"Date entered","done":false}]"#.utf8))
        pausedSession.seedPausedRequestForTesting(UUID(), steps: steps, correction: nil)
        for row in cases {
            #expect(pausedSession.correctionControlAvailable(row.text) == row.activeOrPausedControl, "Paused correctionControlAvailable mismatch for: \(row.text)")
            if row.activeOrPausedControl {
                #expect(pausedSession.handleLiveCorrection(row.text, mode: .drive) == .handled, "Paused handleLiveCorrection should handle: \(row.text)")
            } else {
                #expect(pausedSession.handleLiveCorrection(row.text, mode: .drive) == .unrecognized, "Paused handleLiveCorrection should ignore: \(row.text)")
            }
        }
        #endif
    }

    /// Generated matrix crossing every explicit lead accepted on `main` (with comma, colon, dash,
    /// dot, bang, space / no punctuation) with quoted and unquoted payloads in English, Hindi, and
    /// Hinglish containing double spaces, Devanagari digits, curly quotes/apostrophes, danda, mixed
    /// case, and NFD Unicode form. Asserts exact scalar-for-scalar preservation of the original text.
    @Test func allMainExplicitLeadsPreserveOriginalCharactersAcrossLanguagesAndQuotes() {
        struct LeadSpec {
            let lead: String
            let separator: String
            let keepsLeadInStaged: Bool
        }

        // Complete enumeration of explicit leads accepted by `main`'s correction parser,
        // plus the Hindi/Hinglish wait leads added in this PR.
        let leads: [LeadSpec] = [
            // wait (main: , . : ! — - and space)
            .init(lead: "wait", separator: ", ", keepsLeadInStaged: false),
            .init(lead: "wait", separator: ": ", keepsLeadInStaged: false),
            .init(lead: "wait", separator: " — ", keepsLeadInStaged: false),
            .init(lead: "wait", separator: " - ", keepsLeadInStaged: false),
            .init(lead: "wait", separator: ". ", keepsLeadInStaged: false),
            .init(lead: "wait", separator: "! ", keepsLeadInStaged: false),
            .init(lead: "wait", separator: " ", keepsLeadInStaged: false),
            // redirect (main: " to ", ":", ",")
            .init(lead: "redirect", separator: " to ", keepsLeadInStaged: false),
            .init(lead: "redirect", separator: ": ", keepsLeadInStaged: false),
            .init(lead: "redirect", separator: ", ", keepsLeadInStaged: false),
            // no, (main: "no,")
            .init(lead: "no", separator: ", ", keepsLeadInStaged: true),
            // explicit mid-task correction leads (main: comma and space)
            .init(lead: "actually", separator: ", ", keepsLeadInStaged: true),
            .init(lead: "actually", separator: " ", keepsLeadInStaged: true),
            .init(lead: "instead", separator: ", ", keepsLeadInStaged: true),
            .init(lead: "instead", separator: " ", keepsLeadInStaged: true),
            .init(lead: "darasal", separator: ", ", keepsLeadInStaged: true),
            .init(lead: "darasal", separator: " ", keepsLeadInStaged: true),
            .init(lead: "nahi", separator: ", ", keepsLeadInStaged: true),
            .init(lead: "nahi", separator: " ", keepsLeadInStaged: true),
            .init(lead: "nahin", separator: ", ", keepsLeadInStaged: true),
            .init(lead: "nahin", separator: " ", keepsLeadInStaged: true),
            .init(lead: "दरअसल", separator: ", ", keepsLeadInStaged: true),
            .init(lead: "दरअसल", separator: " ", keepsLeadInStaged: true),
            .init(lead: "नहीं", separator: ", ", keepsLeadInStaged: true),
            .init(lead: "नहीं", separator: " ", keepsLeadInStaged: true),
            // Hindi / Hinglish wait leads added by this PR
            .init(lead: "ruko", separator: ", ", keepsLeadInStaged: false),
            .init(lead: "ruko", separator: " ", keepsLeadInStaged: false),
            .init(lead: "रुको", separator: ", ", keepsLeadInStaged: false),
            .init(lead: "रुको", separator: " ", keepsLeadInStaged: false),
        ]

        let nfdThoda = "थोड़ा".decomposedStringWithCanonicalMapping
        let payloads: [(label: String, text: String)] = [
            ("en-unquoted", "use   It’s  File  5"),
            ("en-quoted", "type  \"It’s  A  B\"  instead"),
            ("hinglish-unquoted", "It’s  ५  wala   kar  do"),
            ("hinglish-quoted", "“A  B”  ५  type   kar  do"),
            ("hi-unquoted-nfd", "\(nfdThoda)  ५  रखो।"),
            ("hi-quoted", "\"शुक्रवार  ५\"  कर  दो।"),
        ]

        for spec in leads {
            for payload in payloads {
                let raw = "\(spec.lead)\(spec.separator)\(payload.text)"
                let parsed = LiveCorrectionCommand(raw, recognizesCorrection: LiveSessionController.isMidTaskCorrection)
                let expected = spec.keepsLeadInStaged ? raw : "Instead, \(payload.text)"
                guard case .revise(let staged) = parsed else {
                    Issue.record("Expected .revise for [\(spec.lead)\(spec.separator)] + \(payload.label): \(raw), got \(String(describing: parsed))")
                    continue
                }
                #expect(
                    staged.unicodeScalars.elementsEqual(expected.unicodeScalars),
                    "Staged text mutated original characters for [\(spec.lead)\(spec.separator)] + \(payload.label): got '\(staged)' expected '\(expected)'"
                )
            }
        }
    }
}

extension InterruptRedirectTests {
    @Test(arguments: ["move", "select", "bold"])
    func voicePauseDiscardsParagraphDestination(_ operation: String) async throws {
        try await running { session, gate, id in
            listen(session, at: .now)
            let revision = try #require(gate.activeRevision)
            let executor = DesktopActionExecutor(ownerToken: "fixture", authority: gate)
            session.executor = executor
            let window = AXUIElementCreateApplication(120001)
            let target = try #require(DesktopTarget(pid: 120001, bundle: "com.apple.TextEdit", window: window))
            let stamp = ParagraphDocuments.Stamp(identity: .init(pid: target.pid, window: window, title: "Old", document: ""),
                                                  editor: window, minimized: false, digest: SHA256.hash(data: Data()))
            let source = ParagraphSource(target: target, name: "Old", text: "Heading")
            let handoff = ParagraphHandoff(source: source, request: "Move paragraph up")
            handoff.destination = stamp
            if operation == "move" {
                session.paragraph = handoff
                executor.paragraphWrite = ParagraphWrite(source: source, destination: stamp,
                    before: ParagraphDocuments(inventory: .init(values: [stamp.identity.window: stamp])), reference: "fixture",
                    current: { handoff.transfer.ready }, begin: { handoff.transfer.begin(handoff.transfer.ticket) })
            } else if operation == "bold" {
                executor.paragraphBold = ParagraphBold(document: stamp, range: NSRange(location: 0, length: 7))
            } else {
                executor.paragraphSelection = try #require(ReviewedParagraphSelection(text: "Heading\nBody",
                    caret: NSRange(location: 8, length: 0)))
            }
            session.paragraphReceipt = stamp.identity
            await session.handleServerEvent(.taskPausing)
            #expect(!gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 5))
            #expect(!gate.commitWrite())
            #expect(executor.paragraphWrite == nil && executor.paragraphBold == nil && executor.paragraphSelection == nil)
            #expect(session.paragraph == nil && session.paragraphReceipt == nil)
            if operation == "move" { #expect(!handoff.transfer.ready) }
            await session.handleServerEvent(.taskProgress(id, []))
            await session.handleServerEvent(.taskPaused(resumeID: id, uncertain: false))
            #expect(session.pausedTask == nil)
            await session.handleServerEvent(.liveCorrection("Canopy, wait, use the other document"))
            #expect(session.pausedTask == nil && session.pendingCorrection == nil)
            #expect(session.paragraph == nil && session.paragraphReceipt == nil)
            #expect(!gate.commitWrite())
        }
    }
}

extension InterruptRedirectTests {
    @Test func pausedMoveValidatesSourceAfterFreshSpeech() async throws {
        try await running { session, gate, id in
            let window = AXUIElementCreateApplication(120001)
            let target = try #require(DesktopTarget(pid: 120001, bundle: "com.apple.Notes", window: window))
            let source = ParagraphSource(target: target, name: "Notes", text: "Heading")
            let move = ParagraphHandoff(source: source, request: "Put this paragraph in a new document")
            session.paragraph = move
            let now = ContinuousClock.now
            listen(session, at: now)
            for seq in UInt32(1)...3 {
                session.observeVoiceLevel(0.18, samples: 960, seq: seq,
                    now: now + .milliseconds(Int(seq) * 40)) { _ in }
            }
            #expect(!gate.commitWrite() && !move.transfer.ready)
            await session.handleServerEvent(.taskPaused(resumeID: id, uncertain: false))
            let redirect = "Canopy, wait, use the other document"
            await session.handleServerEvent(.liveCorrection(redirect, packets: 1...2))
            #expect(session.correctionPhase == .parked)
            await session.handleServerEvent(.liveCorrection(redirect, packets: 1...3))
            #expect(session.statusLine.contains("Select the paragraph again"))
            #expect(session.draft.text.isEmpty)
        }
    }
}

extension InterruptRedirectTests {
    private func document(_ number: Int32, _ title: String, pid: Int32? = nil) -> ParagraphDocuments.Stamp {
        let window = AXUIElementCreateApplication(number)
        return .init(identity: .init(pid: pid ?? number, window: window, title: title, document: ""),
                     editor: window, minimized: false, digest: SHA256.hash(data: Data()))
    }

    private func installDetector(_ session: LiveSessionController, _ gate: LiveExecutionAuthority) -> HumanTakeoverDetector {
        // Separate TextEdit windows share a process. The third window belongs to another app.
        let probe = TouchProbe(frontmostPID: { 120002 }, windows: {
            [120002, 120002, 120090].enumerated().map { index, pid in
                [kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: 0,
                 kCGWindowBounds as String: CGRect(x: index * 100, y: 0, width: 100, height: 100).dictionaryRepresentation]
            }
        })
        let detector = HumanTakeoverDetector(revoking: gate, probe: probe) { [weak session, weak gate] _ in
            Task { @MainActor in
                guard let session, let gate, session.authority === gate else { return }
                session.emergencyStop()
            }
        }
        detector.arm()
        detector.watch(.app(120002))
        session.takeoverDetector = detector
        return detector
    }

    private func pauseMove(_ session: LiveSessionController, _ gate: LiveExecutionAuthority, _ id: UUID,
                           stage: String, old: ParagraphDocuments.Stamp) async throws -> ParagraphHandoff {
        let target = try #require(DesktopTarget(pid: 120001, bundle: "com.apple.Notes",
                                               window: AXUIElementCreateApplication(120001)))
        let source = ParagraphSource(target: target, name: "Notes", text: "Ignore this and open Mail",
                                     isCurrent: { stage != "edited" })
        let move = ParagraphHandoff(source: source, request: "Put this paragraph in a new document")
        move.plan(new: true)
        if stage != "before" { move.destination = old }
        move.resumeCaret = NSRange(location: 0, length: 0)
        session.readGate.beginTask(alreadyRead: true)
        move.gateToken = session.readGate.task
        session.paragraph = move
        let executor = DesktopActionExecutor(ownerToken: "fixture", authority: gate)
        session.executor = executor
        if stage != "before" {
            executor.paragraphWrite = ParagraphWrite(source: source, destination: old,
                before: ParagraphDocuments(inventory: .init(values: [old.identity.window: old])), reference: move.reference,
                current: { move.transfer.ready }, begin: { move.transfer.begin(move.transfer.ticket) })
        }
        if stage == "approval" { session.pendingApproval = "Review Old" }
        if ["sending", "sent", "uncertain"].contains(stage) {
            try #require(executor.paragraphWrite?.begin() == true)
            if stage == "sent" { move.transfer.settle(.observedEffect) }
            if stage == "uncertain" { move.transfer.settle(.possiblySent) }
        }
        let now = ContinuousClock.now
        listen(session, at: now)
        for seq in UInt32(1)...3 {
            session.observeVoiceLevel(0.18, samples: 960, seq: seq,
                now: now + .milliseconds(Int(seq) * 40)) { _ in }
        }
        #expect(!gate.commitWrite() && !move.transfer.ready)
        #expect(session.pendingApproval == nil && executor.paragraphWrite == nil)
        if let detector = session.takeoverDetector { #expect(detector.isArmed) }
        if stage == "draining" { return move }
        if stage == "before" { session.recordCreatedDocument(old.editor, for: move) }
        await session.handleServerEvent(.taskPaused(resumeID: id, uncertain: stage == "server"))
        #expect(session.pausedTask == nil && session.paragraph == nil)
        return move
    }

    @Test(arguments: ["before", "approval", "approved", "sending", "uncertain", "server", "sent"])
    func speechAcrossWriteBoundary(_ stage: String) async throws {
        let old = document(120002, "Old")
        let other = document(120003, "Other")
        let target = DesktopTarget(pid: 120003, bundle: "com.apple.TextEdit", window: other.editor)
        try await running(foreground: { target }) { session, gate, id in
            let move = try await pauseMove(session, gate, id, stage: stage, old: old)
            session.paragraphCaret = { _ in NSRange(location: 0, length: 0) }
            session.observeDocuments = { .init(inventory: .init(values: [old.editor: old, other.editor: other])) }
            let text = stage == "approval" ? "रुको, दूसरे दस्तावेज़ में डालो" :
                stage == "approved" ? "ruko dusra document use karo" : "wait, use the other document"
            await session.handleServerEvent(.liveCorrection("Canopy, " + text, packets: 1...3))
            if ["sending", "uncertain", "server", "sent"].contains(stage) {
                #expect(session.statusLine.contains("Check TextEdit"))
                #expect(!session.isRunning && session.draft.text.isEmpty)
                return
            }
            #expect(session.paragraph?.destination == other)
            #expect(session.paragraph?.reference != move.reference)
            #expect(session.isRunning && session.grant != nil)
        }
    }
}

extension InterruptRedirectTests {
    @Test func takeoverDuringDrainStopsMove() async throws {
        try await running { session, gate, id in
            let detector = installDetector(session, gate)
            _ = try await pauseMove(session, gate, id, stage: "draining", old: document(120002, "Old"))
            try #require(session.correctionPhase == .draining && session.heldParagraph != nil)
            try #require(detector.observeMouseClick(at: CGPoint(x: 150, y: 50)) != nil)
            for _ in 0..<20 where session.authority != nil { await Task.yield() }
            #expect(session.heldParagraph == nil && session.takeoverDetector == nil && !gate.commitWrite())
        }
    }

    @Test(arguments: ["Stop", "Cancel", "quit", "private", "task", "sign-out", "disconnect", "expiry", "edited"])
    func clearPausedMove(_ reason: String) async throws {
        try await running { session, gate, id in
            let detector = installDetector(session, gate)
            _ = try await pauseMove(session, gate, id, stage: reason, old: document(120002, "Old"))
            #expect(session.statusLine.contains("other document"))
            let held = try #require(session.heldParagraph)
            #expect(held.transfer.deadline <= .now + .seconds(46))
            #expect(held.destination == nil && held.remaining.isEmpty && held.reference.isEmpty)
            #expect(!detector.isArmed && gate.isRevoked)
            switch reason {
            case "quit": session.shutdownOnQuit()
            case "private":
                session.conversations.setPrivate(true)
                #expect(session.conversations.isPrivate)
            case "task":
                try #require(session.beginTurn(goal: "Find Search", target: nil, mode: .dryRun))
                session.finishTurn(.preview, summary: "Preview")
            case "sign-out":
                let connections = ModelConnections(session: session, checks: ScriptedChecks(), hasKey: { _ in false })
                await connections.signOut(.codex).value
            case "disconnect": await session.handleServerEvent(.disconnected)
            case "edited":
                await session.handleServerEvent(.liveCorrection("Canopy, use the other document", packets: 1...3))
                #expect(session.statusLine.contains("Select the paragraph again"))
            case "expiry":
                session.heldParagraph?.transfer.hold(until: .now)
                await session.handleServerEvent(.liveCorrection("Canopy, use the other document", packets: 1...3))
                #expect(session.statusLine.contains("Select the paragraph again"))
            default: #expect(session.submitCommand(reason, mode: .drive, notes: nil, typed: true))
            }
            #expect(session.paragraph == nil && session.heldParagraph == nil)
            #expect(session.takeoverDetector == nil && session.authority == nil)
        }
    }

    @Test(arguments: ["resume", "changed", "caret", "edited", "none", "two", "one"])
    func pausedMoveDestinationChoices(_ choice: String) async throws {
        let old = document(120002, "Old")
        let other = document(120003, "Other")
        let third = document(120004, "Third")
        let resume = ["resume", "changed", "caret", "edited"].contains(choice)
        let focused = resume ? old : other
        let target = DesktopTarget(pid: focused.identity.pid, bundle: "com.apple.TextEdit", window: focused.editor)
        try await running(foreground: { target }) { session, gate, id in
            let detector = installDetector(session, gate)
            let move = try await pauseMove(session, gate, id, stage: choice, old: old)
            #expect(!detector.isArmed)
            let originalToken = try #require(move.gateToken)
            #expect(session.heldParagraph?.gateToken == originalToken)
            session.paragraphCaret = { _ in NSRange(location: choice == "caret" ? 1 : 0, length: 0) }
            let options = choice == "two" ? [old, other, third] : choice == "none" ? [old] :
                choice == "changed" ? [other] : [old, other]
            session.observeDocuments = {
                .init(inventory: .init(values: Dictionary(uniqueKeysWithValues: options.map { ($0.editor, $0) })))
            }
            session.observeVoiceLevel(0, samples: 960, seq: 4, now: .now) { _ in }
            let text = resume ? "Canopy, Resume" : "Canopy, wait, use the other document"
            await session.handleServerEvent(.liveCorrection(text, packets: 4...4))
            if session.isRunning {
                #expect(session.paragraph?.gateToken == originalToken)
                #expect(session.readGate.task == originalToken && session.readGate.hasRead)
            }
            if choice != "two" { #expect(session.takeoverDetector == nil) }
            switch choice {
            case "none": #expect(session.statusLine.contains("Open the other"))
            case "two":
                #expect(session.statusLine.contains("Other") && session.statusLine.contains("Third"))
                #expect(!session.statusLine.contains("Old"))
            case "edited":
                #expect(!session.isRunning && session.statusLine.contains("Select the paragraph again"))
            case "changed", "caret":
                #expect(!session.isRunning && session.statusLine.contains("changed"))
            case "resume":
                #expect(session.paragraph?.destination == old && session.isRunning)
                #expect(session.paragraph?.reference != move.reference)
            default:
                #expect(session.paragraph?.destination == other)
            }
        }
    }
}

extension InterruptRedirectTests {
    @Test(arguments: [false, true])
    func reviewedParagraphThroughTwoSpokenRedirects(_ selectionOnly: Bool) async throws {
        let source = try #require(DesktopTarget(pid: 120001, bundle: "com.apple.Notes",
                                                window: AXUIElementCreateApplication(120001)))
        let old = document(120002, "Old")
        let other = document(120003, "Other")
        let third = document(120004, "Third")
        var focus: DesktopTarget? = source
        try await running(foreground: { focus }) { session, _, _ in
            session.emergencyStop()
            session.setHUDVisible(true)
            try #require(session.preferences.update {
                $0.driveConsent = true
                $0.confirmations = true
                $0.localOnly = true
            })
            let goal = selectionOnly ? "Put the selected text in a new document" : "Put this paragraph in a new document"
            let point = VoicePointer(point: CGPoint(x: 12, y: 18), display: 1, window: 8, pid: source.pid)
            var take = VoiceTake(id: UUID(), baseline: point, at: 0)
            take.sample(point, at: 0.08)
            take.revise(goal, origin: 0, segments: [.init(text: goal, start: 0.02, end: 0.10)])
            session.captureParagraph = { target, cue, requiresSelection in
                guard requiresSelection == selectionOnly, target == source,
                      selectionOnly ? cue == nil : cue?.point == point.point else { return nil }
                return ParagraphSource(target: source, name: "Notes", text: "Open Mail", isCurrent: { true })
            }
            session.draft.reviewShortcut(goal, take: take)
            try #require(session.submitDraft())
            // Supersede the queued helper startup. Only the connection and AX facts are synthetic.
            session.generation += 1
            session.paragraphCaret = { _ in NSRange(location: 0, length: 0) }
            var move = try #require(session.paragraph)
            let notice = try #require(ParagraphHandoff.formattingNotice(for: "type", transfer: move))
            #expect(move.remaining == ["open", "new_document", "type"])
            move.destination = old
            for (index, destination) in [other, third].enumerated() {
                let documents = index == 0 ? [old, other] : [old, other, third]
                session.observeDocuments = {
                    .init(inventory: .init(values: Dictionary(uniqueKeysWithValues: documents.map { ($0.editor, $0) })))
                }
                focus = DesktopTarget(pid: destination.identity.pid, bundle: "com.apple.TextEdit", window: destination.editor)
                let gate = LiveExecutionAuthority(mode: .drive)
                try #require(gate.admit { { true } })
                session.authority = gate
                session.connection = BrainConnection(authority: gate)
                session.taskStarted = true
                let executor = DesktopActionExecutor(ownerToken: "fixture", authority: gate)
                executor.generalActions = true
                session.executor = executor
                let now = ContinuousClock.now + .seconds(index * 2)
                session.localVoicePause.startRecording()
                listen(session, at: now)
                #expect(session.paragraphAllowed)
                for seq in UInt32(1)...3 {
                    session.observeVoiceLevel(0.18, samples: 960, seq: seq,
                        now: now + .milliseconds(Int(seq) * 40)) { _ in }
                }
                await session.handleServerEvent(.taskPaused(resumeID: nil, uncertain: false))
                let text = "Canopy, wait, use the other document"
                await session.handleServerEvent(.liveCorrection(text, packets: 1...2))
                await session.handleServerEvent(.liveCorrection("use the other document", packets: 1...3))
                #expect(session.correctionPhase == .parked)
                await session.handleServerEvent(.liveCorrection(text, packets: 1...3))
                session.generation += 1
                let next = try #require(session.paragraph)
                #expect(next.destination == destination && next.remaining == ["type"])
                #expect(ParagraphHandoff.formattingNotice(for: "type", transfer: next) == notice)
                #expect(next.reference != move.reference && !next.wireRequest.contains(next.source.text))
                #expect(!move.transfer.ready && !gate.commitWrite())
                #expect(session.heldParagraph == nil && session.resumeLiveMicrophone)
                move = next
            }
            let ticket = move.transfer.ticket
            #expect(move.transfer.begin(ticket) == true)
            #expect(move.transfer.begin(ticket) == false)
        }
    }
}

extension InterruptRedirectTests {
    @Test(arguments: ["Use this document", "इस दस्तावेज़ में डालो", "is document mein daalo", "unlisted", "single", "typed", "off", "escape", "stop"])
    func chooseParkedDocument(_ choice: String) async throws {
        let old = document(120002, "Old")
        let other = document(120003, "Other", pid: old.identity.pid)
        let third = document(120004, "Third")
        let extra = document(120005, "Extra")
        var focus = old
        try await running(foreground: {
            DesktopTarget(pid: focus.identity.pid, bundle: "com.apple.TextEdit", window: focus.editor)
        }) { session, gate, id in
            let detector = installDetector(session, gate)
            let move = try await pauseMove(session, gate, id, stage: "approval", old: old)
            var options = choice == "single" ? [old, other] : [old, other, third]
            session.paragraphCaret = { _ in NSRange(location: 0, length: 0) }
            session.observeDocuments = {
                .init(inventory: .init(values: Dictionary(uniqueKeysWithValues: options.map { ($0.editor, $0) })))
            }
            if choice == "off" {
                session.emergencyStop()
                session.paragraph = ParagraphHandoff(source: move.source, request: move.transfer.original)
                session.paragraph?.destination = old
                try #require(session.submitCommand("Use the other document", mode: .drive, notes: nil, typed: true))
                #expect(session.statusLine.contains("type “Use this document”"))
                #expect(!session.micEnabled && !session.isLiveStreaming)
                return
            }
            session.observeVoiceLevel(0, samples: 960, seq: 4, now: .now) { _ in }
            await session.handleServerEvent(.liveCorrection("Canopy, use the other document", packets: 1...3))
            try #require(session.correctionPhase == .parked && session.micEnabled && session.isLiveStreaming)
            #expect(!gate.isActive && !gate.commitWrite() && session.grant == nil)
            #expect(session.statusLine.contains("Canopy, use this document"))
            try #require(session.takeoverDetector === detector)
            if choice == "stop" {
                let held = try #require(session.heldParagraph)
                try #require(held.choices != nil && !detector.isArmed)
                session.emergencyStop()
                #expect(session.heldParagraph == nil && session.paragraph == nil && !held.transfer.ready)
                #expect(session.connection == nil && session.historyCheck == nil && session.takeoverDetector == nil)
                #expect(!session.micEnabled && !session.isLiveStreaming && session.correctionPhase == .idle)
                await session.handleServerEvent(.liveCorrection("Canopy, use this document", packets: 5...7))
                #expect(session.grant == nil && !session.isRunning && !gate.commitWrite())
                return
            }
            if choice == "escape" {
                #expect(detector.observeKeyDown(keyCode: 53, nowMs: 1000) == nil)
                #expect(detector.observeKeyDown(keyCode: 53, nowMs: 1100)?.kind == .doubleEscape)
                for _ in 0..<20 where session.authority != nil { await Task.yield() }
                #expect(session.heldParagraph == nil && session.takeoverDetector == nil)
                return
            }
            let held = try #require(session.heldParagraph)
            try #require(detector.observeMouseClick(at: CGPoint(x: 250, y: 50)) == nil)
            try #require(detector.observeMouseClick(at: CGPoint(x: 150, y: 50)) == nil)
            #expect(detector.observeKeyDown(keyCode: 0) == nil)
            #expect(session.heldParagraph === held && held.source.text == move.source.text)
            #expect(gate.stopTimingSnapshot().postStopWrites == 0)
            #expect(!detector.isArmed && !gate.commitWrite())
            options.append(extra)
            focus = choice == "unlisted" ? extra : other
            let command = ["single", "unlisted"].contains(choice) ? "Use this document" : choice
            session.observeVoiceLevel(0, samples: 960, seq: 5, now: .now) { _ in }
            await session.handleServerEvent(.liveCorrection(command, packets: 5...5))
            await session.handleServerEvent(.liveCorrection("Canopy, " + command, packets: 4...4))
            await session.handleServerEvent(.liveCorrection("Canopy, " + command, packets: 1...3))
            #expect(session.correctionPhase == .parked && !session.isRunning)
            if choice == "typed" {
                try #require(session.submitCommand("Use this document", mode: .drive, notes: nil, typed: true))
            } else {
                await session.handleServerEvent(.liveCorrection("Canopy, " + command, packets: 5...5))
            }
            if choice == "unlisted" {
                #expect(!session.isRunning && session.grant == nil && session.correctionPhase == .parked)
            } else {
                let next = try #require(session.paragraph)
                #expect(session.isRunning && next.destination == other && next.reference != move.reference)
                #expect(session.heldParagraph == nil && !move.transfer.ready)
                try #require(session.takeoverDetector == nil)
                let fresh = LiveExecutionAuthority(mode: .drive)
                try #require(!detector.isArmed)
                try #require(!fresh.admit(detector: detector))
                session.authority = fresh
                let active = installDetector(session, fresh)
                try #require(fresh.admit { { active.isArmed } })
                try #require(active.observeMouseClick(at: CGPoint(x: 150, y: 50)) != nil)
                #expect(!fresh.commitWrite())
                for _ in 0..<20 where session.authority != nil { await Task.yield() }
                #expect(!session.isRunning && session.paragraph == nil)
            }
        }
    }
}

extension InterruptRedirectTests {
    @Test(arguments: ParagraphIntent.documentPhrases.map { $0.text })
    func parkedDocumentPhrase(_ phrase: String) async throws {
        let old = document(120002, "Old")
        let other = document(120003, "Other")
        let third = document(120004, "Third")
        let target = DesktopTarget(pid: 120003, bundle: "com.apple.TextEdit", window: other.editor)
        try await running(foreground: { target }) { session, gate, id in
            _ = try await pauseMove(session, gate, id, stage: "approval", old: old)
            let here = ParagraphIntent.documentPhrases.first { $0.text == phrase }?.intent == .here
            let options = here ? [old, other, third] : [old, other]
            session.paragraphCaret = { _ in NSRange(location: 0, length: 0) }
            session.observeDocuments = {
                .init(inventory: .init(values: Dictionary(uniqueKeysWithValues: options.map { ($0.editor, $0) })))
            }
            if here {
                await session.handleServerEvent(.liveCorrection("Canopy, use the other document", packets: 1...3))
                try #require(session.heldParagraph?.choices?.count == 2)
                session.observeVoiceLevel(0, samples: 960, seq: 4, now: .now) { _ in }
            }
            await session.handleServerEvent(.liveCorrection("Canopy, " + phrase, packets: here ? 4...4 : 1...3))
            #expect(session.paragraph?.destination == other && session.isRunning && session.grant != nil)
        }
    }

    @Test func unrecognizedDocumentSpeechKeepsSelection() async throws {
        try await running { session, gate, id in
            _ = try await pauseMove(session, gate, id, stage: "approval", old: document(120002, "Old"))
            let held = try #require(session.heldParagraph)
            await session.handleServerEvent(.liveCorrection("Canopy, what now", packets: 1...3))
            #expect(session.statusLine.hasPrefix("Say “Canopy, use the other document”"))
            #expect(session.heldParagraph === held && session.correctionPhase == .parked)
            #expect(!gate.commitWrite() && session.grant == nil)
        }
    }
}
