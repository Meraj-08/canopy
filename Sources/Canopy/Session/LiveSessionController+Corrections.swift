import CanopyBrainClient
import CanopySpeech
import Foundation

enum LiveCorrectionPhase: Equatable {
    case idle, draining, parked
}

enum LiveCorrectionHandling: Equatable {
    case unrecognized, handled, reviewDraft
}

/// The replacement can arrive on either side of the pause acknowledgement.
/// Its source can differ from the input that initiated the pause.
struct LiveCorrectionDraft {
    let text: String
    let voiceDerived: Bool
}

enum LiveCorrectionCommand: Equatable {
    case stop, pause, resume, revise(String)

    init?(_ text: String, recognizesCorrection: (String) -> Bool) {
        // Bare stop words stop immediately on every path, at least as fast as today.
        if SpokenInterrupt.matches(text) || CommandIntentParser.isBareStop(text) {
            self = .stop
            return
        }
        let addressed = SpokenInterrupt.addressedText(text) ?? text
        let command = addressed.trimmingCharacters(in: .whitespacesAndNewlines)
        func revision(_ change: String) -> Self {
            // The intent parser returns the tail of “No, …”. Keep the cue for Brain's scope check.
            if command.range(of: #"^no\s*,"#, options: [.regularExpression, .caseInsensitive]) != nil {
                return .revise(command)
            }
            return .revise(CommandIntentParser.hasCorrectionLead(change) ? change : "Instead, " + change)
        }
        switch CommandIntentParser.parse(text) {
        case .stop:
            self = .stop
        case .pause:
            self = .pause
        case .resume:
            self = .resume
        case .correction(let change):
            if SpokenInterrupt.matches(change) || CommandIntentParser.isBareStop(change) {
                self = .stop
            } else {
                self = revision(change)
            }
        case .stroke:
            // When no drawing is active, an explicit correction lead like "Actually, a bit left"
            // still falls back to the pause-and-review revision path.
            guard recognizesCorrection(command) else { return nil }
            self = .revise(command)
        case .compound(let clauses):
            if clauses.first == .stop {
                self = .stop
            } else if clauses.contains(where: {
                if case .correction = $0 { return true }
                if case .stroke = $0 { return true }
                return false
            }) {
                self = revision(command)
            } else {
                return nil
            }
        case .continueHere, .unclear:
            guard recognizesCorrection(command) else { return nil }
            self = .revise(command)
        }
    }
}

extension LiveSessionController {
    var admitsLiveCorrections: Bool { !external && lesson == nil && lessonResume == nil }

    func correctionControlAvailable(_ text: String) -> Bool {
        if paragraph != nil, ParagraphIntent(text) == .other || CommandIntentParser.isBareStop(text) { return true }
        if admitsInFlightStrokeRevision,
           StrokeRevisionParser.parse(text) != nil || Self.isUnsupportedStrokeLengthRequest(text) {
            return true
        }
        guard isRunning || pausedTask != nil || correctionPhase != .idle,
              let command = LiveCorrectionCommand(text, recognizesCorrection: Self.isMidTaskCorrection) else {
            return false
        }
        if command == .stop { return true }
        return admitsLiveCorrections
    }

    // A document choice need not be a general revision. Only the parked
    // event consumer has both the addressed transcript and its packet range.
    func handleParkedParagraphSpeech(_ text: String, packets: ClosedRange<UInt32>?) -> Bool {
        guard let heldParagraph, correctionPhase == .parked,
              let addressed = SpokenInterrupt.addressedText(text) else { return false }
        let intent = ParagraphIntent(addressed)
        let resume = CommandIntentParser.parse(addressed) == .resume
        let recognized = intent == .other || intent == .here || resume
        // Stop remains immediate even without a packet range.
        if !recognized, LiveCorrectionCommand(text, recognizesCorrection: Self.isMidTaskCorrection) == .stop {
            return false
        }
        let choosing = heldParagraph.choices != nil
        guard localVoicePause.accepts(packets, resume: resume || choosing) else { return true }
        guard activeMode == .drive, micEnabled, admitsLiveCorrections, !backgroundSchedule.running,
              !conversations.isPrivate, !progressPrivate else {
            emergencyStop(reason: "Stopped")
            return true
        }
        guard recognized else {
            statusLine = choosing ? "Say “Canopy, use this document”."
                : "Say “Canopy, use the other document” or “Canopy, resume”."
            companion.displayReply(statusLine, listening: true)
            return true
        }
        _ = submitCommand(addressed, mode: activeMode, notes: nil)
        if isRunning, paragraph != nil { resumeLiveMicrophone = true }
        return true
    }

    func handleLiveCorrection(_ text: String, mode: BrainExecutionMode,
                              spoken: Bool = false, stopInputMs: Double? = nil,
                              confirmedResume: Bool = false) -> LiveCorrectionHandling {
        if !spoken, !SpokenInterrupt.matches(text), !CommandIntentParser.isBareStop(text),
           let handled = handleTypedStrokeRevision(text, mode: mode) {
            return handled
        }
        guard mode == activeMode, correctionControlAvailable(text),
              let command = LiveCorrectionCommand(text, recognizesCorrection: Self.isMidTaskCorrection) else {
            return .unrecognized
        }
        if backgroundSchedule.running {
            emergencyStop(reason: "Background queue stopped. Review the last app before continuing.",
                          stopTiming: command == .stop ? .init(inputMs: spoken ? nil : stopInputMs) : nil)
            return .handled
        }
        if conversations.isPrivate || progressPrivate {
            emergencyStop(reason: "Stopped. Start a new request in Private mode.",
                          stopTiming: command == .stop ? .init(inputMs: spoken ? nil : stopInputMs) : nil)
            return .handled
        }
        if drivePause.needsCanvasProof, command != .stop {
            statusLine = Self.missingInkMessage
            return .handled
        }
        switch command {
        case .stop:
            stopTask(stopTiming: .init(inputMs: spoken ? nil : stopInputMs))
        case .pause, .revise:
            if case .revise(let correction) = command {
                guard admitRequest(correction) else { return .handled }
                let replacement = LiveCorrectionDraft(text: correction,
                    voiceDerived: spoken || draft.reviewingVoice || draft.pendingTranscript != nil)
                if correctionPhase == .parked, pausedTask == nil {
                    let replaceDraft = draft.text.isEmpty || !spoken
                    emergencyStop(reason: "Paused. Check the target before continuing.")
                    stageLiveCorrectionDraft(replacement, replace: replaceDraft)
                    return .reviewDraft
                }
                // Queued progress can only acknowledge the previously submitted revision.
                awaitingCorrection = false
                pendingCorrectionDraft = replacement
            }
            if !spoken {
                if correctionPhase == .parked {
                    emergencyStop(reason: "Paused. Type Resume to continue.", preservingCorrection: pausedTask != nil)
                } else if isRunning || correctionPhase == .draining {
                    correctionFromText = true
                }
            }
            if correctionPhase == .idle, isRunning {
                guard let conn = connection else {
                    let replacement = awaitingCorrection ? nil : pendingCorrectionDraft
                    emergencyStop(reason: "Paused before a resumable plan was available.")
                    if let replacement {
                        stageLiveCorrectionDraft(replacement, replace: draft.text.isEmpty || draft.text == text)
                        return .reviewDraft
                    }
                    return .handled
                }
                beginLiveCorrection(on: conn)
                Task { @MainActor in
                    do { try await conn.pauseTask() }
                    catch {
                        if connection === conn { emergencyStop(reason: "Couldn’t confirm the pause.") }
                    }
                }
            } else if pausedTask != nil {
                if correctionPhase == .parked {
                    statusLine = pendingCorrection == nil ? "Paused. Say “Canopy, resume” or type Resume."
                        : "Change staged. Say “Canopy, resume” or type Resume."
                } else {
                    statusLine = pendingCorrection == nil ? "Paused. Type Resume." : "Change staged. Type Resume to continue."
                }
            }
        case .resume:
            if correctionPhase == .draining || nativeActionPending {
                statusLine = "Still pausing. Try Resume after the current action settles."
            } else if pausedTask != nil {
                if correctionPhase == .parked {
                    resumeLiveMicrophone = isLiveStreaming
                    emergencyStop(reason: "Resuming with a fresh observation", preservingCorrection: true)
                } else if text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "resume" {
                    return .unrecognized // The submission path owns the checkpoint checks.
                }
                _ = submitCommand("Resume", mode: mode, notes: nil, confirmedResume: confirmedResume)
            } else if correctionPhase == .parked || isRunning {
                statusLine = correctionPhase == .parked ? "No safe checkpoint. Check the window and start a new request."
                    : "The task is already running."
            }
        }
        return .handled
    }

    private func stageLiveCorrectionDraft(_ correction: LiveCorrectionDraft, replace: Bool) {
        let revised = correction.text.replacingOccurrences(
            of: #"^(?:actually|instead|darasal|balki|दरअसल|बल्कि)[,\s]+"#,
            with: "", options: [.regularExpression, .caseInsensitive])
        if replace { draft.load(revised, voiceDerived: correction.voiceDerived) }
        draft.notice = replace ? "Check the unfinished action and review the full revised request."
            : "Check the unfinished action before submitting the revised request."
    }

    func beginLiveCorrection(on conn: BrainConnection, at now: ContinuousClock.Instant = .now) {
        guard connection === conn, correctionPhase == .idle else { return }
        // Speech onset can arrive before the final transcript or any typed control.
        guard !conversations.isPrivate, !progressPrivate else {
            emergencyStop(reason: "Stopped. Start a new request in Private mode.")
            return
        }
        authority?.pauseForCorrection()
        pauseParagraphIfNeeded(at: now)
        settleLiveAnswer()
        livePartialTranscript = ""
        clearStreamingReply()
        taskView.notice = nil
        if draft.notice == Self.unsupportedStrokeLengthClarification {
            draft.notice = ""
        }
        correctionPhase = .draining
        correctionScreenTarget = screenCaptureEnabled ? boundTarget : nil
        nativeExecution?.cancel()
        pendingApproval = nil
        editReviews.invalidate()
        executor?.clearReview()
        reviewPanel.dismiss()
        inputDriver.releaseAllHeldInputs()
        observationWatch?.cancel()
        observationWatch = nil
        endSharing()
        agentCursor.dismiss(.stopped)
        writtenHints.cancel()
        overlayController.clearGuidance()
        statusLine = "Pausing…"
        correctionTimeout = Task { [weak self] in
            do { try await Task.sleep(until: now + .seconds(5), clock: .continuous) } catch { return }
            guard let self, self.connection === conn, self.correctionPhase == .draining else { return }
            self.emergencyStop(reason: "Paused. Pip didn’t hear back. Check the window before starting again.", interrupted: true)
        }
    }

    func completeLiveCorrectionPause(resumeID: UUID?, uncertain: Bool) {
        guard correctionPhase == .draining, !nativeActionPending else { return }
        if activeMode == .drive, authority?.needsCanvasProof == true { interruptedCanvas = true }
        localVoicePause.park()
        correctionTimeout?.cancel()
        correctionTimeout = nil
        let unresolved = uncertain || authority?.hasUnresolvedWrite == true || currentTurn?.uncertain == true
        if pausedParagraph && (paragraphSent || unresolved) {
            emergencyStop(reason: "Check TextEdit before trying again.", interrupted: true, unresolvedEffect: unresolved)
            return
        }
        guard !unresolved, !pausedParagraph, !external, activeMode == .drive, currentTurn?.usedAppNotes != true,
              let resumeID, progressID == resumeID, showsTaskSteps else {
            // A stroke transcript can deliver the replacement before the pause settles.
            // A previously submitted correction awaiting acceptance belongs to the old turn.
            let receivedReplacement = pendingCorrection != nil && !awaitingCorrection
            guard isLiveStreaming, !correctionFromText, !receivedReplacement else {
                let message = interruptedCanvas ? Self.missingInkMessage
                    : unresolved ? "Paused." : "Paused. No safe checkpoint is available. Start a new request."
                let staged = pendingCorrectionDraft
                emergencyStop(reason: message, interrupted: true, unresolvedEffect: unresolved)
                if let staged { stageLiveCorrectionDraft(staged, replace: draft.text.isEmpty) }
                return
            }
            // A partial stroke or other ambiguous effect can still receive the
            // user's final correction. The old writer stays revoked and no checkpoint is shown.
            let message = heldParagraph != nil
                ? "Paused. Say “Canopy, use the other document” or “Canopy, resume”."
                : unresolved
                ? "A desktop change may have occurred. Check the target before submitting a revised request."
                : interruptedCanvas ? Self.missingInkMessage
                : "No safe checkpoint. Say a correction to stage it for review, or type a new request."
            finishTurn(.interrupted, summary: message, unresolved: unresolved)
            taskStarted = false
            isRunning = false
            correctionPhase = .parked
            // The writer has drained. Allow the user to focus a document while
            // the live monitor still handles double Escape.
            if heldParagraph != nil { takeoverDetector?.disarm() }
            release(stopped: true)
            statusLine = message
            companion.finishTask(status: unresolved ? "unverified" : "stopped", text: message, listening: true)
            // A selection already has its own (possibly earlier) expiry.
            if heldParagraph != nil { return }
            correctionTimeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(45)) } catch { return }
                guard let self, self.correctionPhase == .parked, self.pausedTask == nil else { return }
                self.emergencyStop(reason: message, interrupted: true)
            }
            return
        }
        drivePause.hold(resumeID, needsCanvasProof: authority?.needsCanvasProof == true)
        progressID = nil
        taskStarted = false
        isRunning = false
        correctionPhase = .parked
        let message = drivePause.needsCanvasProof ? Self.missingInkMessage
            : pendingCorrection == nil ? "Paused. Say “Canopy, resume” or type Resume."
            : "Change staged. Say “Canopy, resume” or type Resume."
        finishTurn(.interrupted, summary: message)
        taskView.state = .ended(.paused(until: Date().addingTimeInterval(TimeInterval(DrivePause.lifetime.components.seconds))))
        release(stopped: true)
        statusLine = message
        companion.finishTask(status: "stopped", text: message, listening: isLiveStreaming)
        pauseExpiry?.cancel()
        pauseExpiry = Task { [weak self] in
            do { try await Task.sleep(for: DrivePause.lifetime) } catch { return }
            guard let self, self.pausedTask == resumeID else { return }
            self.emergencyStop(reason: "The paused task expired.")
        }
        if !isLiveStreaming || correctionFromText {
            let typedMessage = pendingCorrection == nil ? "Paused. Type Resume."
                : "Change staged. Type Resume to continue."
            emergencyStop(reason: typedMessage, preservingCorrection: true)
        }
    }
}
