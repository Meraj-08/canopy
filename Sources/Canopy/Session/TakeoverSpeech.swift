import CanopyBrainClient
import CoreGraphics
import Foundation

/// Shared by the paused and retiring phases of one capture.
@MainActor final class ControlAudioSends {
    nonisolated init() {}
    var count = 0
    var lastTap: UInt64?
    let finished = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
}

/// Bound at controls-only confirmation. Never hold PCM, transcripts or a pending Resume.
struct TakeoverSpeech {
    let sends = ControlAudioSends()
    let recording: UUID
    let checkpoint: UUID
    let target: DesktopTarget
    private var packets: [UInt32: ContinuousClock.Instant] = [:]
    private var last: UInt32?
    private var consumed: UInt32 = 0

    init(recording: UUID, checkpoint: UUID, target: DesktopTarget) {
        self.recording = recording
        self.checkpoint = checkpoint
        self.target = target
    }

    mutating func observe(_ seq: UInt32, captured: ContinuousClock.Instant) {
        guard seq > (last ?? 0) else { return }
        if let last, seq != last &+ 1 { packets.removeAll() }
        last = seq
        packets[seq] = captured
        if packets.count > 512 { packets = packets.filter { captured - $0.value < .seconds(6) } }
    }

    mutating func consume(_ range: ClosedRange<UInt32>, now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        guard let last, range.upperBound <= last, range.upperBound > consumed else { return nil }
        // Burn even rejected utterances. Releasing the mouse never replays Continue.
        let previous = consumed
        consumed = range.upperBound
        guard range.lowerBound > previous, let start = packets[range.lowerBound], let end = packets[range.upperBound],
              start <= end, end <= now, now - end < .seconds(2), now - start < .seconds(6)
        else { return nil }
        return start
    }

    static func handsOff(
        since start: ContinuousClock.Instant, now: ContinuousClock.Instant = .now,
        buttonDown: (CGMouseButton) -> Bool = { CGEventSource.buttonState(.combinedSessionState, button: $0) },
        secondsSince: (CGEventType) -> Double = {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0)
        }
    ) -> Bool {
        let elapsed = (now - start).components
        let quiet = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18 + 0.4
        let events: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp,
                                    .rightMouseDown, .rightMouseUp, .leftMouseDragged, .rightMouseDragged,
                                    .otherMouseDown, .otherMouseDragged, .otherMouseUp, .mouseMoved, .scrollWheel]
        return !buttonDown(.left) && !buttonDown(.right) && !buttonDown(.center)
            && events.allSatisfy { secondsSince($0) >= quiet }
    }
}

extension LiveSessionController {
    private var takeoverControlCurrent: Bool {
        guard let speech = takeoverSpeech else { return false }
        return listeningWhileTakenOver && voiceHandoff == nil && liveAudioIsCurrent()
            && confirmedVoice?.recording == speech.recording && pausedTask == speech.checkpoint
            && captureID != nil && connection != nil && boundTarget == speech.target
            && progressInCurrentConversation
            && authority?.acceptsTakeoverControl == true && !nativeActionPending && pendingApproval == nil
            && currentTurn == nil && !isRunning && !taskStarted && !external && !conversations.isPrivate && !progressPrivate
            && activeMode == .drive && !reviewedVoice.isActive && grant == nil
            && preferences.effective.driveConsent && hudVisible != false && !backgroundSchedule.running
            && lesson == nil && lessonResume == nil && heldParagraph == nil && correctionScreenTarget == nil
    }

    var canSpeakContinue: Bool {
        takeoverControlCurrent && drivePause.acceptsSpokenResume && pendingCorrectionDraft?.voiceDerived != false
    }

    static let missingInkMessage = "I can’t verify where the line ends or resume this task. Check the drawing and ask for any remaining step separately."

    var takeoverInstructions: String {
        if drivePause.needsCanvasProof { return Self.missingInkMessage + " Say Stop or Mic off." }
        return canSpeakContinue ? HUDPresentation.spokenContinueInstructions : HUDPresentation.controlsOnlyInstructions
    }

    func receiveTakeoverControl(_ recording: UUID, control: String, packets: ClosedRange<UInt32>) {
        guard takeoverSpeech?.recording == recording,
              let start = takeoverSpeech?.consume(packets, now: .now),
              let speech = takeoverSpeech, takeoverControlCurrent, captureDeviceCurrent() else { return }
        // The interrupted canvas receipt reports only a coverage estimate. Never
        // replan a whole drawing as though that were a verified suffix.
        guard !drivePause.needsCanvasProof else {
            return presentVoiceFeedback(Self.missingInkMessage)
        }
        guard canSpeakContinue else {
            return presentVoiceFeedback("Review the paused task before continuing.")
        }
        guard foreground() == speech.target else {
            return presentVoiceFeedback("Still paused. Return to the original window and try again.")
        }
        guard takeoverHandsOff(start) else {
            return presentVoiceFeedback("Still paused. Finish editing, then say Continue again.")
        }
        if control != "resume" {
            // canSpeakContinue protects typed drafts. A fresh voice revision supersedes the last one.
            guard Self.isMidTaskCorrection(control), admitRequest(control) else { return }
            pendingCorrectionDraft = LiveCorrectionDraft(text: control, voiceDerived: true)
            return presentVoiceFeedback("Change staged. Say Continue to check the remaining work.")
        }
        _ = submitCommand("Resume", mode: .drive, notes: nil, spokenTakeover: (speech, start))
    }
}

/// The original recording stays authoritative for negative controls only.
@MainActor final class RetiringVoice {
    let connection: BrainConnection
    let reader: Task<Void, Never>?
    let checkpoint: UUID
    let token = UUID()
    let drained = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let sends: ControlAudioSends
    var next: VoiceRoute?
    var cutover: ContinuousClock.Instant?
    let crossed = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var draining = false
    var timeout: Task<Void, Never>?
    var heldAction: BrainServerEvent?

    init(connection: BrainConnection, reader: Task<Void, Never>?, speech: TakeoverSpeech) {
        self.connection = connection
        self.reader = reader
        checkpoint = speech.checkpoint
        sends = speech.sends
    }
}

extension LiveSessionController {
    var controlsCaptureCurrent: Bool {
        guard captureID != nil, captureDeviceCurrent(), liveAudioIsCurrent(), hudVisible != false,
              let route = confirmedVoice else { return false }
#if DEBUG
        if submissionFixture != nil { return true }
#endif
        return voiceAccessBlocker() == nil && voiceChoice.liveRoute(recording: route.recording) == route
    }

    // Only accepted progress can start the replacement. Keep the device watchdog
    // running independently from the confirmation timeout.
    func startReplacementVoice(_ old: RetiringVoice) {
        guard controlsCaptureCurrent, old.connection.authority?.takeoverVetoed == false,
              let conn = connection, let target = boundTarget, foreground() == target else {
            return emergencyStop(reason: "Voice continuation cancelled.")
        }
        guard old.next == nil else { return }
        var route = voiceChoice.liveRoute()
        var timeout = Duration.seconds(30)
#if DEBUG
        if let fixture = submissionFixture {
            route = fixture.simulatedMicrophone
            timeout = fixture.confirmationTimeout ?? timeout
        }
#endif
        guard let route, route.recording != requestedVoice?.recording else {
            return stopVoiceStart(.confirmation)
        }
        old.next = route
        old.timeout = Task { [weak self, weak old] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, let old, retiringVoice === old else { return }
            stopVoiceStart(.confirmation)
        }
        Task { [weak self, weak old] in
            guard let self, let old, retiringVoice === old, connection === conn else { return }
            do { try await conn.setLive(true, route: route, liveCorrections: true, strokeRevisions: true) }
            catch { if retiringVoice === old { stopVoiceStart(.connection) } }
        }
    }

    func confirmReplacementVoice(_ route: VoiceRoute, retiring old: RetiringVoice) async {
        guard old.next == route, old.cutover == nil, controlsCaptureCurrent,
              let conn = connection, let target = boundTarget, foreground() == target,
              authority?.isActive == true, old.connection.authority?.takeoverVetoed == false else {
            return stopVoiceStart(.confirmation)
        }
        // Wait for a contiguous tap captured strictly after confirmation.
        // Older callbacks can still be queued on either main-actor hop.
        old.cutover = .now
        for await _ in old.crossed.stream { break }
        guard retiringVoice === old else { return }
        guard old.draining, controlsCaptureCurrent else { return stopVoiceStart(.confirmation) }
        if old.sends.count != 0 {
            for await _ in old.sends.finished.stream where old.sends.count == 0 { break }
            guard retiringVoice === old else { return }
        }
        do { try await old.connection.drainControls(old.token) }
        catch {
            if retiringVoice === old { stopVoiceStart(.connection) }
            return
        }
        for await _ in old.drained.stream {
            guard retiringVoice === old else { return }
            guard connection === conn, authority?.isActive == true, controlsCaptureCurrent,
                  foreground() == target, boundTarget == target, finishRetiringVoice(confirmed: true) else {
                return stopVoiceStart(.confirmation)
            }
            inputDriver.removeEscapeMonitors()
            if let action = old.heldAction { await handleServerEvent(action) }
            return
        }
        if retiringVoice === old { stopVoiceStart(.confirmation) }
    }

    func receiveRetiringVoice(_ event: BrainServerEvent, on source: BrainConnection) {
        guard let old = retiringVoice, old.connection === source else { return }
        switch event {
        case .controlsDrained(let token) where old.draining && token == old.token:
            old.drained.continuation.yield()
        case .spokenTaskStop, .spokenMicOff, .voiceStopped, .disconnected, .voiceUnavailable, .liveState, .terminalBudget:
            emergencyStop(reason: event == .spokenMicOff ? "Microphone off." : "Stopped")
        default: break
        }
    }

    func finishRetiringVoice(confirmed: Bool = false) -> Bool {
        guard let retired = retiringVoice else { return true }
        retiringVoice = nil
        retired.timeout?.cancel()
        retired.crossed.continuation.finish()
        retired.sends.finished.continuation.finish()
        retired.drained.continuation.finish()
        let accepted = retired.connection.authority?.finishReplacement(confirmed: confirmed) == true
        retired.connection.authority?.revoke()
        retired.reader?.cancel()
        Task.detached { await retired.connection.stopAndDisconnect(preservingTask: true) }
        return accepted
    }
}
