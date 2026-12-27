@testable import CanopyBrainClient
import CoreGraphics
import Foundation
import Testing
@testable import Canopy

@MainActor
@Suite("In-flight stroke revision session seam", .serialized)
struct InFlightStrokeRevisionSessionTests {
    private let target = InputTargetIdentity(
        bundleID: "com.apple.freeform", pid: 4_201, windowID: 701,
        windowBounds: CGRect(x: 100, y: 100, width: 900, height: 650),
        documentPath: nil, requireDocumentIdentity: false, displayID: 1, captureGeneration: 8)
    private let wave = [CGPoint(x: 220, y: 300), CGPoint(x: 500, y: 360), CGPoint(x: 780, y: 300)]

    private func session() throws -> (LiveSessionController, () -> Void) {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.activeMode = .drive
        session.taskStarted = true
        session.isRunning = true
        return (session, { defaults.removePersistentDomain(forName: domain) })
    }

    @Test(arguments: ["", "Keep my unfinished request"])
    func noActiveDrawingFallsBackToPauseReview(existingDraft: String) throws {
        let (session, cleanup) = try session()
        defer { cleanup() }
        session.draft.text = existingDraft
        #expect(!session.admitsInFlightStrokeRevision)
        #expect(session.handleLiveCorrection("Actually, a bit left", mode: .drive) == .reviewDraft)
        #expect(!session.isRunning && session.correctionPhase == .idle)
        #expect(session.pausedTask == nil && session.pendingCorrection == nil)
        #expect(session.draft.text == (existingDraft.isEmpty ? "a bit left" : existingDraft))
        #expect(!session.draft.notice.isEmpty)
    }

    @Test(arguments: ["outlasts", "quieter", "stop", "revision", "straddles", "sameLevel", "cooldown", "room",
                      "late", "pending", "missing"])
    func meterDuringStroke(_ scenario: String) throws {
        let (session, cleanup) = try session()
        defer { session.emergencyStop(); cleanup() }
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        session.authority = gate
        session.connection = BrainConnection(authority: gate)
        session.requestedVoice = VoiceRoute(selection: UUID(), language: "en")
        session.isLiveStreaming = true
        session.micEnabled = true
        let plan = ActiveStrokePlan(strokes: [wave], safeRect: target.windowBounds, commandID: "a")
        gate.strokePlan = plan
        let start = ContinuousClock.now
        session.lastAudio = start
        func level(_ i: Int, _ rms: Double) {
            session.observeVoiceLevel(rms, samples: 960, seq: UInt32(i), now: start + .milliseconds(i * 40))
        }
        if scenario == "cooldown" {
            // A quick Resume starts a fresh recording with the prior cooldown.
            var prior = LocalVoicePause()
            for i in 1...3 {
                _ = prior.observe(0.18, samples: 960, seq: UInt32(i), running: true,
                                  now: start - .milliseconds(580 - i * 40))
            }
            prior.startRecording()
            session.localVoicePause = prior
        }
        if ["sameLevel", "cooldown", "room"].contains(scenario) {
            // One second of speech must not raise the floor, but quiet room
            // noise should raise it enough to ignore a small increase to 0.11.
            for i in 1...25 { level(i, scenario == "room" ? 0.06 : 0.18) }
            level(26, 0)
            plan.finish()
            gate.strokePlan = nil
            try #require(gate.isActive && session.correctionPhase == .idle)
            var first = 27
            if scenario == "room" {
                for i in 27...29 { level(i, 0.11) }
                try #require(gate.isActive)
                level(30, 0)
                first = 31
            }
            for i in first...first + 2 {
                level(i, 0.18)
                #expect(gate.isActive == (i < first + 2))
            }
            #expect(session.correctionPhase == .draining)
            #expect(!gate.commitWrite())
            return
        }
        session.receiveStrokeTranscript(command: "a", sequence: 1, final: nil)
        level(1, 0.35)
        level(2, 0.35)
        if scenario != "straddles" { level(3, 0.35) }
        try #require(gate.isActive && session.correctionPhase == .idle)
        switch scenario {
        case "stop":
            session.receiveStrokeTranscript(command: "a", sequence: 1, final: "Canopy, Stop")
            #expect(!gate.isActive && !session.isRunning)
            return
        case "revision", "late", "pending", "missing":
            if scenario == "late" || scenario == "pending" {
                level(4, 0)
                level(5, 0.35)
                if scenario == "pending" { level(6, 0.35); level(7, 0.35) }
            }
            session.receiveStrokeTranscript(command: "a", sequence: 1, final: "Canopy, a bit lower",
                                            packets: scenario == "missing" ? nil : 1...3)
            #expect(plan.revision == 1)
            if scenario == "late" { level(6, 0.35); level(7, 0.35) }
            if scenario == "revision" { level(4, 0.35) }
        case "quieter": level(4, 0)
        default: break
        }
        plan.finish()
        if scenario == "revision" {
            #expect(gate.isActive && session.correctionPhase == .idle)
            return
        }
        if scenario == "quieter" {
            try #require(gate.isActive)
            for i in 5...7 { level(i, 0.11) }
        } else if scenario == "straddles" {
            try #require(gate.isActive)
            level(3, 0.35)
        }
        #expect(session.correctionPhase == .draining)
        #expect(!gate.commitWrite())
    }

    @Test func replayTranscriptDuringRealDriverDispatch() async throws {
        let (session, cleanup) = try session()
        defer { cleanup() }
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        session.authority = gate
        session.isLiveStreaming = true
        session.connection = BrainConnection(authority: gate)
        session.requestedVoice = VoiceRoute(selection: UUID(), language: "en")
        session.micEnabled = true
        defer { session.emergencyStop() }
        let transport = RecordingEventTransport()
        let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0, approachTarget: false)
        let surface = CanvasSurface(target: target, canvasBounds: target.windowBounds)
        let request = CanvasRequest(surface: surface, operation: .drawStrokes(strokes: [wave]))
        let onset = #"{"type":"live.stroke","session":"s","data":{"cmd_id":"a","seq":1}}"#
        let final = #"{"type":"live.stroke","session":"s","data":{"cmd_id":"a","seq":1,"first_seq":1,"last_seq":3,"text":"Canopy, a bit lower"}}"#
        #expect(BrainServerEvent.parse(jsonString: final, expectedSession: "other") == nil)
        #expect(BrainServerEvent.parse(jsonString: final) == nil)
        for invalid in ["false", "0", "3.5", "4294967296"] {
            let wire = final.replacingOccurrences(of: #""last_seq":3"#, with: #""last_seq":"# + invalid)
            #expect(BrainServerEvent.parse(jsonString: wire, expectedSession: "s") == nil)
        }
        func deliver(_ wire: String) {
            guard case .strokeTranscript(let id, let seq, let text, let packets) = BrainServerEvent.parse(
                jsonString: wire, expectedSession: "s") else { Issue.record("Missing stroke event"); return }
            session.receiveStrokeTranscript(command: id, sequence: seq, final: text, packets: packets)
        }
        var drags = 0
        transport.onPost = { event, _ in
            guard case .mouseDragged = event else { return }
            drags += 1
            switch drags {
            case 1: deliver(final) // No onset
            case 2:
                deliver(onset)
                let start = ContinuousClock.now
                session.lastAudio = start
                for i in 1...3 {
                    session.observeVoiceLevel(0.18, samples: 960, seq: UInt32(i), now: start + .milliseconds(i * 40))
                }
                #expect(session.admitsInFlightStrokeRevision && gate.isActive)
            case 3:
                #expect(gate.strokePlan?.revision == 0)
                deliver(final)
            case 4:
                deliver(onset)
                deliver(final)
                #expect(gate.strokePlan?.revision == 1)
            default: break
            }
        }
        let result = await driver.performCanvas(request, commandID: "a", authority: gate,
                                                verifyTarget: { target }, confirm: { _ in true })
        #expect(result.ok && session.isRunning && session.correctionPhase == .idle)
        #expect(session.statusLine == "Moving the rest of the drawing down.")
        let original = CanvasStrokePlanner.streamingWaypoints(wave)
        let shift = max(4, (wave[2].x - original[3].x) * 0.05)
        let expectedTail = original.dropFirst(3).map { CGPoint(x: $0.x, y: $0.y + shift) }
        var segments: [[CGPoint]] = []
        var penDown = false
        for event in transport.events {
            switch event {
            case .mouseDown(_, let point, _, _):
                #expect(!penDown)
                penDown = true
                segments.append([point])
            case .mouseDragged(_, let point, _):
                try #require(penDown)
                segments[segments.count - 1].append(point)
            case .mouseUp(_, let point, _, _):
                #expect(penDown && point == segments.last?.last)
                penDown = false
            default: break
            }
        }
        #expect(!penDown && gate.strokePlan == nil)
        #expect(segments == [Array(original.prefix(4)), expectedTail])
        transport.onPost = { event, _ in
            guard case .mouseDragged = event else { return }
            deliver(onset)
            deliver(final)
            #expect(gate.strokePlan?.revision == 0)
        }
        let next = await driver.performCanvas(request, commandID: "b", authority: gate,
                                              verifyTarget: { target }, confirm: { _ in true })
        #expect(next.ok && gate.strokePlan == nil)
    }

    @Test(arguments: [false, true])
    func speechWhileQueuedOrAwaitingApprovalPausesOnlyTheMatchingDispatch(nativePending: Bool) throws {
        let (session, cleanup) = try session()
        defer { cleanup() }
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        session.authority = gate
        session.isLiveStreaming = true
        // The socket reader records the command before the ordered consumer can mark it pending.
        session.nativeActionPending = nativePending
        let action = try JSONDecoder().decode(DesktopAction.self, from: Data(
            #"{"cmd_id":"a","kind":"canvas","args":{"canvas_op":"draw"}}"#.utf8))
        gate.received(.execute(action))
        session.receiveStrokeTranscript(command: "other", sequence: 1, final: nil)
        #expect(session.isRunning && gate.isActive)
        session.receiveStrokeTranscript(command: "a", sequence: 2, final: nil)
        #expect(!gate.isActive && !session.isRunning)
    }

    @Test(arguments: ["", "Keep my unfinished request"])
    func spokenReplacementAfterFirstWriteStagesReviewWithoutResuming(existingDraft: String) throws {
        let (session, cleanup) = try session()
        defer { session.emergencyStop(); cleanup() }
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        session.authority = gate
        session.connection = BrainConnection(authority: gate)
        session.isLiveStreaming = true
        session.draft.text = existingDraft
        let plan = ActiveStrokePlan(strokes: [wave], safeRect: target.windowBounds, commandID: "a")
        gate.strokePlan = plan
        // Record the write boundary without posting an input event.
        try #require(gate.commitWrite())
        session.receiveStrokeTranscript(command: "a", sequence: 1, final: nil)
        session.receiveStrokeTranscript(command: "a", sequence: 1, final: "Canopy, actually draw a cat")
        try #require(session.correctionPhase == .draining)
        #expect(session.pendingCorrection == "actually draw a cat")
        session.completeLiveCorrectionPause(resumeID: nil, uncertain: true)
        #expect(session.draft.text == (existingDraft.isEmpty ? "draw a cat" : existingDraft))
        #expect(!session.draft.notice.isEmpty)
        #expect(session.pausedTask == nil && session.pendingCorrection == nil)
        #expect(session.correctionTimeout == nil && session.correctionPhase == .idle)
        #expect(!gate.isActive && !session.isRunning && !session.isLiveStreaming)
        #expect(plan.revision == 0)
    }

    @Test(arguments: [false, true])
    func pauseWithoutSpokenFinalStillWaitsForCorrection(previousRevisionPending: Bool) throws {
        let (session, cleanup) = try session()
        defer { session.emergencyStop(); cleanup() }
        session.isLiveStreaming = true
        if previousRevisionPending {
            session.pendingCorrection = "Actually draw a dog"
            session.awaitingCorrection = true
        }
        session.correctionPhase = .draining
        session.completeLiveCorrectionPause(resumeID: nil, uncertain: true)
        #expect(session.correctionPhase == .parked && session.isLiveStreaming)
        #expect(session.draft.text.isEmpty)
        #expect(session.handleLiveCorrection("Canopy, actually draw a cat", mode: .drive, spoken: true) == .reviewDraft)
        #expect(session.draft.text == "draw a cat")
    }

    @Test func staleSpeechCannotOverwriteTypedChangeOrBypassStop() throws {
        let (session, cleanup) = try session()
        defer { cleanup() }
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        session.authority = gate
        let plan = ActiveStrokePlan(strokes: [wave], safeRect: target.windowBounds, commandID: "a")
        gate.strokePlan = plan
        session.receiveStrokeTranscript(command: "a", sequence: 1, final: nil)
        session.isLiveStreaming = true
        session.receiveStrokeTranscript(command: "a", sequence: 1, final: "Canopy, bigger")
        session.receiveStrokeTranscript(command: "a", sequence: 2, final: nil)
        session.receiveStrokeTranscript(command: "a", sequence: 2, final: "bigger")
        #expect(plan.revision == 0)
        session.receiveStrokeTranscript(command: "a", sequence: 3, final: nil)
        #expect(session.correctionControlAvailable("Actually, a bit left"))
        #expect(session.handleLiveCorrection("Actually, a bit left", mode: .drive) == .handled)
        session.receiveStrokeTranscript(command: "a", sequence: 3, final: "Canopy, bigger")
        #expect(plan.revision == 1 && session.correctionPhase == .idle && session.pendingCorrection == nil)
        session.receiveStrokeTranscript(command: "a", sequence: 4, final: nil)
        session.receiveStrokeTranscript(command: "a", sequence: 4, final: "Canopy, Stop")
        #expect(!session.isRunning && !gate.isActive && plan.revision == 1)
    }

    @Test func ambientQuotedAndNegatedHindiSpeechCannotSteerOrStopActiveStroke() throws {
        let (session, cleanup) = try session()
        defer { cleanup() }
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        session.authority = gate
        session.isLiveStreaming = true
        let plan = ActiveStrokePlan(strokes: [wave], safeRect: target.windowBounds, commandID: "a")
        gate.strokePlan = plan

        // Ambient (unaddressed) Hindi/Hinglish stroke text must not steer the stroke.
        session.receiveStrokeTranscript(command: "a", sequence: 1, final: nil)
        session.receiveStrokeTranscript(command: "a", sequence: 1, final: "थोड़ा ऊपर")
        #expect(plan.revision == 0 && session.isRunning)

        // Addressed Hindi stroke edit steers the stroke.
        session.receiveStrokeTranscript(command: "a", sequence: 2, final: nil)
        session.receiveStrokeTranscript(command: "a", sequence: 2, final: "Canopy, थोड़ा ऊपर")
        #expect(plan.revision == 1 && session.isRunning && session.correctionPhase == .idle)

        // Quoted text and mixed app name cannot steer the typed stroke path.
        #expect(!session.correctionControlAvailable("\"थोड़ा ऊपर\""))
        #expect(!session.correctionControlAvailable("Safari थोड़ा ऊपर करो"))
        #expect(!session.correctionControlAvailable("मत रुको"))
        #expect(plan.revision == 1 && session.isRunning)

        // Bare Hindi stop still stops immediately.
        session.receiveStrokeTranscript(command: "a", sequence: 3, final: nil)
        session.receiveStrokeTranscript(command: "a", sequence: 3, final: "Canopy, रुको")
        #expect(!session.isRunning && !gate.isActive && plan.revision == 1)
    }
}
