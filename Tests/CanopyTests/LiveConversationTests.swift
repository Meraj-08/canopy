@testable import CanopyBrainClient
import CanopyOverlay
import Foundation
import Testing
@testable import Canopy

@MainActor
struct LiveConversationTests {
    // Supply the state after a verified handshake. The connection is never opened.
    private func withRecording(isPrivate: Bool = false,
                               _ test: (LiveSessionController, BrainConnection) async throws -> Void) async throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let target = try #require(DesktopTarget(pid: 100_001, bundle: "test.fixture", window: nil))
        let choice = VoiceChoice(defaults: defaults, environment: [:], helper: nil, listMicrophones: { [] })
        let session = LiveSessionController(defaults: defaults, foreground: { target }, voiceChoice: choice)
        defer { session.emergencyStop() }
        session.conversations.setPrivate(isPrivate)
        session.setHUDVisible(true)
        let conn = try installRecording(on: session, target: target)
        try await test(session, conn)
    }

    private func installRecording(on session: LiveSessionController, target: DesktopTarget) throws -> BrainConnection {
        session.activeMode = .guide
        let gate = LiveExecutionAuthority(mode: .guide)
        try #require(gate.admit(detector: nil))
        let conn = BrainConnection(authority: gate)
        session.connection = conn
        session.authority = gate
        session.connectedMode = .guide
        session.boundTarget = target
        #expect(!session.beginLiveVoiceTurn(requestID: "unsolicited", on: conn))
        session.micEnabled = true
        session.requestedVoice = VoiceRoute(selection: UUID(), language: "en")
        #expect(!session.beginLiveVoiceTurn(requestID: "unconfirmed", on: conn))
        session.lastAudio = .now
        session.isLiveStreaming = true
        return conn
    }

    @Test func lostBudgetReportKeepsChargeWithoutBlockingFreshRecording() async throws {
        try await withRecording { session, conn in
            let target = try #require(session.boundTarget)
            let generation = session.generation
            let allowance = session.remainingAllowance
            try #require(allowance > 0.10)
            try #require(session.beginLiveVoiceTurn(requestID: "first", on: conn))
            session.taskStarted = true
            // An unopened connection fails the acknowledgement, retiring this recording.
            await session.handleServerEvent(.budgetReservation(UUID(), committedUSD: 0.10))
            try #require(session.connection == nil && !session.micEnabled)
            #expect(session.unreportedReservationGeneration == generation)
            #expect(session.generation != generation)
            let fresh = try installRecording(on: session, target: target)
            try #require(session.beginLiveVoiceTurn(requestID: "next", on: fresh))
            #expect(session.committedUSD == 0.10 && session.unreportedReservation)
            #expect(abs(session.remainingAllowance - (allowance - 0.10)) < 0.00001)
        }
    }

    @Test(arguments: [false, true])
    func budgetBeforePlannerFailureSurvivesRecordingTeardown(unknownUsage: Bool) async throws {
        try await withRecording { session, conn in
            let target = try #require(session.boundTarget)
            try #require(session.beginLiveVoiceTurn(requestID: "lookup", on: conn))
            session.taskStarted = true
            session.committedUSD = 0.50
            session.unreportedReservationGeneration = session.generation
            let remaining = unknownUsage ? 1.50 : 1.90
            let spent = unknownUsage ? 0.0 : 0.10
            let report = try #require(BrainServerEvent.parse(jsonString:
                #"{"type":"budget.update","data":{"calls":1,"input_tokens":1,"output_tokens":1,"spent_usd":\#(spent),"max_usd":2,"remaining_usd":\#(remaining)}}"#))
            await session.handleServerEvent(report)
            await session.handleServerEvent(.plannerResult(status: "parse_error", summary: "Invalid plan"))
            #expect(!session.micEnabled && !session.isLiveStreaming && session.connection == nil)
            #expect(!session.unreportedReservation)
            let liability = unknownUsage ? 0.50 : 0.10
            session.lowerLimit(to: 1.0)
            #expect(abs(session.previousSpendUSD - liability) < 0.00001)
            let fresh = try installRecording(on: session, target: target)
            try #require(session.beginLiveVoiceTurn(requestID: "next", on: fresh))
            #expect(abs(session.remainingAllowance - (1.0 - liability)) < 0.00001)
        }
    }

    @Test(arguments: ["button", "spoken", "takeover"])
    func stopRetiresWorkBeforeVoiceCanReconnect(_ control: String) async throws {
        try await withRecording { session, conn in
            try #require(session.beginLiveVoiceTurn(requestID: "task", on: conn))
            session.taskStarted = true
            session.progressID = UUID()
            session.pendingApproval = "Review"
            session.draft.text = "Unsaved follow-up"
            session.screenCaptureEnabled = true
            session.livePartialTranscript = "unfinished"
            let screen = session.screenGeneration
            let observation = session.observationGeneration
            let media = session.mediaGeneration
            let gate = try #require(session.authority)
            switch control {
            case "spoken": await session.handleServerEvent(.spokenTaskStop)
            case "takeover": session.emergencyStop(takeover: true, keepListening: true)
            default: session.stopTask()
            }
            #expect(!gate.isActive && !session.taskStarted && !session.isRunning)
            #expect(session.pendingApproval == nil && session.connection == nil)
            #expect(session.screenGeneration != screen && session.observationGeneration != observation)
            #expect(!session.screenCaptureEnabled && session.frameProbe == nil)
            #expect(session.mediaGeneration != media && session.activeVoiceGeneration(on: conn) == nil)
            #expect(session.livePartialTranscript.isEmpty && session.draft.text == "Unsaved follow-up")
            #expect(session.micEnabled && session.isLiveStreaming && session.voiceHandoff != nil)
            let handoff = session.hudPresentation()
            #expect(session.hudLiveMic && !session.hudMicRequested)
            #expect(handoff.microphone == .live && handoff.canStop)
            #expect(handoff.activity != .listening && handoff.activity != .microphone)
            #expect(handoff.accessibilityValue.contains("Mic on · Reconnecting"))
            #expect(handoff.startupAwareTitle == handoff.accessibilityValue)
            #expect(handoff.compactLabel?.title == handoff.accessibilityValue)
            #expect((session.pausedTask != nil) == (control == "takeover"))
            // Hide or mic-off during the handshake must permanently retire capture.
            if control == "button" { session.setHUDVisible(false) }
            else { session.setMicrophoneEnabled(false) }
            await session.forwardCapturedAudio(Data([0, 0]), seq: 1, generation: media, on: conn)
            #expect(!session.isLiveStreaming && !session.micEnabled && session.voiceHandoff == nil)
            #expect(session.hudPresentation().microphone == .off)
            #expect(session.connection == nil && session.draft.text == "Unsaved follow-up")
        }
    }

    @Test func stopNeverStartsAPendingMicrophone() async throws {
        try await withRecording { session, _ in
            session.isLiveStreaming = false
            let old = try #require(session.requestedVoice)
            session.stopTask()
            await session.handleServerEvent(.voiceReady(old))
            #expect(!session.micEnabled && session.voiceHandoff == nil && session.connection == nil)
        }
    }

    @Test func ordinaryVoiceStopDoesNotSuppressAudioFailure() async throws {
        try await withRecording { session, conn in
            _ = await conn.prepareForOrderedDelivery(.voiceStopped(message: "Stopped"))
            await session.forwardCapturedAudio(Data([0, 0]), seq: 1, generation: session.mediaGeneration, on: conn)
            #expect(session.connection == nil && !session.micEnabled)
        }
    }

    @Test(arguments: [true, false])
    func exactCapOnlyAppliesPreviewForCurrentReservation(matching: Bool) async throws {
        try await withRecording { session, conn in
            try #require(session.beginLiveVoiceTurn(requestID: "lookup", on: conn))
            session.taskStarted = true
            session.committedUSD = 1
            if matching { session.unreportedReservationGeneration = session.generation }
            let event = try #require(BrainServerEvent.parse(jsonString: #"""
                {"type":"budget.update","data":{"calls":1,"input_tokens":0,"output_tokens":0,
                 "spent_usd":0,"reserved_usd":1,"max_usd":1,"remaining_usd":0,
                 "terminal_task":{"route":"planner","provider":"ollama:fixture","status":"preview","summary":"Test answer"}}}
                """#))
            let gate = try #require(conn.authority)
            let queued = await conn.prepareForOrderedDelivery(event)
            #expect(!gate.isActive && !gate.allowsLiveAudio)
            // Simulate a callback while earlier Guide markers are still being consumed.
            await session.forwardCapturedAudio(Data([0, 0]), seq: 1, generation: session.mediaGeneration, on: conn)
            try #require(session.connection === conn && session.isRunning && session.isLiveStreaming)
            #expect(session.unreportedReservation == matching)
            await session.handleServerEvent(queued)
            #expect(!session.unreportedReservation && session.committedUSD == 1 && session.remainingAllowance == 0)
            #expect(session.blocker == .spendingLimit(Decimal(session.maxUSD)))
            #expect(!session.micEnabled && !session.isLiveStreaming && session.connection == nil)
            #expect(!session.beginLiveVoiceTurn(requestID: "next", on: conn))
            let entry = try #require(session.conversations.selectedConversation?.entries.last)
            if matching {
                #expect(session.taskState == .ended(.reply("Test answer")))
                #expect(session.taskView.usedModel)
                #expect(entry.status == .preview && entry.reply == "Live voice request · Preview")
            } else {
                #expect(entry.status == .stopped)
            }
        }
    }

    @Test func capWithoutUsableResultStillStopsImmediately() async throws {
        try await withRecording { session, conn in
            try #require(session.beginLiveVoiceTurn(requestID: "lookup", on: conn))
            session.taskStarted = true
            session.unreportedReservationGeneration = session.generation
            let event = try #require(BrainServerEvent.parse(jsonString: #"""
                {"type":"budget.update","data":{"calls":1,"input_tokens":1,"output_tokens":1,
                 "spent_usd":1,"max_usd":1,"remaining_usd":0,"terminal_task":{"summary":"Missing status"}}}
                """#))
            await session.handleServerEvent(event)
            #expect(session.connection == nil && !session.micEnabled && session.spentUSD == 1)
            #expect(session.conversations.selectedConversation?.entries.last?.status == .stopped)
        }
    }

    @Test func sameConnectionStillWaitsForBudgetReport() async throws {
        try await withRecording { session, conn in
            session.unreportedReservationGeneration = session.generation
            #expect(!session.beginLiveVoiceTurn(requestID: "waiting", on: conn))
            #expect(session.currentTurn == nil)
            let report = try #require(BrainServerEvent.parse(jsonString:
                #"{"type":"budget.update","data":{"calls":1,"input_tokens":1,"output_tokens":1,"spent_usd":0.1,"max_usd":2,"remaining_usd":1.9}}"#))
            await session.handleServerEvent(report)
            #expect(!session.unreportedReservation)
            #expect(session.beginLiveVoiceTurn(requestID: "ready", on: conn))
        }
    }

    @Test(arguments: [false, true])
    func oneRecordingCreatesSeparateTurnsWithoutSavingSpeech(isPrivate: Bool) async throws {
        try await withRecording(isPrivate: isPrivate) { session, conn in
            let route = try #require(session.confirmedVoice)
            let generation = session.mediaGeneration
            session.readGate.pictureSent()
            for _ in 0..<2 {
                let query = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
                await session.handleServerEvent(.liveTranscript(text: "private partial", isFinal: false))
                try #require(session.beginLiveVoiceTurn(requestID: query, on: conn))
                #expect(!session.beginLiveVoiceTurn(requestID: "overlap", on: conn))
                #expect(session.replyTurn?.id == query && session.replyTurn?.sequence == 0)
                session.taskStarted = true
                await session.handleServerEvent(.assistantText("private answer"))
                await session.handleServerEvent(.taskUpdated(status: "response", summary: "private result"))
                #expect(session.connection === conn && session.confirmedVoice == route)
                #expect(session.mediaGeneration == generation && session.micEnabled && session.isLiveStreaming)
                #expect(!session.isRunning && !session.taskStarted && session.currentTurn == nil)
                #expect(session.livePartialTranscript.isEmpty && session.companion.state == .listening)
                #expect(session.replyTurn == nil && session.streamingReply == nil)
                #expect(session.readGate.hasRead && session.grant == nil)
                #expect(!session.beginLiveVoiceTurn(requestID: query, on: conn))
            }
            let entries = try #require(session.conversations.selectedConversation?.entries)
            try #require(entries.count == 2)
            #expect(entries[0].id != entries[1].id)
            #expect(entries.allSatisfy {
                $0.status == .completed && $0.goal == "Live voice request" && $0.reply == "Live voice request · Completed"
            })
            session.setMicrophoneEnabled(false)
            await session.handleServerEvent(.taskUpdated(status: "completed", summary: "late"))
            await session.handleServerEvent(.voiceObservation(requestID: "late", admittedText: nil))
            #expect(!session.micEnabled && !session.isLiveStreaming && session.liveVoiceQueries.isEmpty)
            #expect(!session.beginLiveVoiceTurn(requestID: "late", on: conn))
            if isPrivate {
                session.conversations.setPrivate(false)
                #expect(session.conversations.conversations.isEmpty)
            }
        }
    }

    @Test(arguments: ["stopped", "expired", "failed", "unverified", "partial", "cancelled", "stale", "blocked"])
    func invalidOutcomeCannotContinue(status: String) async throws {
        try await withRecording { session, conn in
            try #require(session.beginLiveVoiceTurn(requestID: "first", on: conn))
            session.taskStarted = true
            await session.handleServerEvent(.taskUpdated(status: status, summary: "Completed"))
            #expect(!session.micEnabled && !session.isLiveStreaming && session.connection == nil)
            #expect(!session.beginLiveVoiceTurn(requestID: "next", on: conn))
        }
    }

    @Test(arguments: ["expired", "revoked", "uncertain", "pending", "neverStarted"])
    func successCannotOverrideSafetyFences(fence: String) async throws {
        try await withRecording { session, conn in
            try #require(session.beginLiveVoiceTurn(requestID: "first", on: conn))
            session.taskStarted = fence != "neverStarted"
            switch fence {
            case "expired": session.lastAudio = .now - .seconds(3)
            case "revoked": session.authority?.revoke()
            case "uncertain":
                session.currentTurn?.record(id: "edit", kind: "type", verified: false, certainty: .possiblySent)
            case "pending": session.pendingApproval = "Review"
            default: break
            }
            await session.handleServerEvent(.taskUpdated(status: "completed", summary: "Done"))
            #expect(!session.micEnabled && !session.isLiveStreaming)
            #expect(!session.beginLiveVoiceTurn(requestID: "next", on: conn))
        }
    }

    @Test(arguments: [false, true])
    func stopFencesQueuedAudioAndReorderedEvents(readyFirst: Bool) async throws {
        try await withRecording { session, conn in
            let route = try #require(session.confirmedVoice)
            let generation = session.mediaGeneration
            try #require(session.beginLiveVoiceTurn(requestID: "first", on: conn))
            session.taskStarted = true
            session.setMicrophoneEnabled(false)
            let ready = BrainServerEvent.voiceReady(route)
            let done = BrainServerEvent.taskUpdated(status: "completed", summary: "Late completion")
            for event in readyFirst ? [ready, done] : [done, ready] {
                await session.handleServerEvent(event)
                #expect(!session.micEnabled && !session.isLiveStreaming && session.requestedVoice == nil)
            }
            await session.handleServerEvent(.liveTranscript(text: "late partial", isFinal: false))
            await session.handleServerEvent(.voiceObservation(requestID: "second", admittedText: nil))
            await LiveSessionController.sendCapturedAudio(generation: generation, activeGeneration: {
                session.connection === conn && session.isLiveStreaming ? session.mediaGeneration : nil
            }, send: { Issue.record("Sent queued audio after Stop") },
               onFailure: { Issue.record("An old callback affected the stopped recording") })
            #expect(session.livePartialTranscript.isEmpty && session.currentTurn == nil)
            #expect(session.connection == nil && session.mediaGeneration != generation)
            #expect(session.conversations.selectedConversation?.entries.count == 1)
        }
    }

    @Test func detachingBetweenRequestsInvalidatesCapture() async throws {
        try await withRecording { session, conn in
            let generation = session.mediaGeneration
            session.detachSession()
            #expect(session.mediaGeneration != generation)
            #expect(session.connection == nil && session.requestedVoice == nil)
            #expect(!session.micEnabled && !session.isLiveStreaming)
            await session.handleServerEvent(.voiceObservation(requestID: "late", admittedText: nil))
            #expect(!session.beginLiveVoiceTurn(requestID: "late", on: conn))
            #expect(session.currentTurn == nil)
        }
    }

    @Test func stoppedWhileIdleRetiresTheRecording() async throws {
        try await withRecording { session, conn in
            await session.handleServerEvent(.taskUpdated(status: "stopped", summary: "Stopped"))
            #expect(session.connection == nil && !session.micEnabled)
            #expect(!session.beginLiveVoiceTurn(requestID: "late", on: conn))
        }
    }

    @Test func staleAudioAndParkedCorrectionsCannotStartATurn() async throws {
        try await withRecording { session, conn in
            #expect(session.liveAudioIsCurrent(at: session.lastAudio + .milliseconds(2999)))
            #expect(!session.liveAudioIsCurrent(at: session.lastAudio + .seconds(3)))
            session.correctionPhase = .parked
            await session.handleServerEvent(.taskUpdated(status: "completed", summary: "late"))
            #expect(session.correctionPhase == .parked && session.isLiveStreaming)
            #expect(!session.beginLiveVoiceTurn(requestID: "parked", on: conn))
            await session.handleServerEvent(.liveState("stopped"))
            #expect(session.connection == nil && !session.micEnabled)
        }
    }
}
