import CanopyBrainClient
import CoreGraphics
import Foundation

/// Bound at controls-only confirmation. Never hold PCM, transcripts or a pending Resume.
struct TakeoverSpeech {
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

extension LiveSessionController {
    func receiveRetiringVoice(_ event: BrainServerEvent, on source: BrainConnection) {
        guard retiringVoice?.connection === source else { return }
        switch event {
        case .spokenTaskStop, .spokenMicOff, .voiceStopped, .disconnected, .voiceUnavailable, .liveState, .terminalBudget:
            emergencyStop(reason: event == .spokenMicOff ? "Microphone off." : "Stopped")
        default: break
        }
    }

    func finishRetiringVoice() -> Bool {
        guard let retired = retiringVoice else { return true }
        retiringVoice = nil
        let accepted = retired.connection.authority?.finishReplacement() == true
        retired.reader?.cancel()
        Task.detached { await retired.connection.stopAndDisconnect(preservingTask: true) }
        return accepted
    }
}
