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

    private static let pauses = ["pause", "pause here", "pause the task", "hold on", "wait", "wait a moment"]
    private static let resumes = ["resume", "resume the task", "continue", "keep going"]

    private static func phrase(_ text: String) -> String {
        text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .,!?:।"))
    }

    init?(_ text: String, recognizesCorrection: (String) -> Bool) {
        let addressed = SpokenInterrupt.addressedText(text) ?? text
        let command = addressed.trimmingCharacters(in: .whitespacesAndNewlines)
        let phrase = Self.phrase(command)
        if SpokenInterrupt.matches(text) { self = .stop }
        else if Self.pauses.contains(phrase) { self = .pause }
        else if Self.resumes.contains(phrase) { self = .resume }
        // Dictation can omit the comma. Require a separator for arbitrary redirects
        // so a request like "wait for the download" isn't rewritten as a new goal.
        else if let match = command.firstMatch(of: #/^wait(?:[\s,.:!—-]+(?:(?:actually|instead)[,\s]+)?(?=keep\s+)|\s*[,.:!—-]\s*)(\S.*)$/#.ignoresCase()) {
            let change = String(match.1)
            if SpokenInterrupt.matches(change) { self = .stop }
            else if Self.resumes.contains(Self.phrase(change)) || Self.pauses.contains(Self.phrase(change)) {
                self = .pause
            } else {
                self = .revise(recognizesCorrection(change) ? change : "Instead, " + change)
            }
        } else if let match = command.firstMatch(of: #/^redirect(?:\s+to\s+|\s*[:,]\s*)(\S.*)$/#.ignoresCase()) {
            self = .revise("Instead, " + match.1)
        } else if recognizesCorrection(command) {
            self = .revise(command)
        } else if let match = command.firstMatch(of: #/^no,\s*(\S.*)$/#.ignoresCase()) {
            self = .revise("Instead, " + match.1)
        } else { return nil }
    }
}

extension LiveSessionController {
    var admitsLiveCorrections: Bool { !external && lesson == nil && lessonResume == nil }

    func correctionControlAvailable(_ text: String) -> Bool {
        if admitsInFlightStrokeRevision, StrokeRevisionParser.parse(text) != nil { return true }
        guard isRunning || pausedTask != nil || correctionPhase != .idle,
              let command = LiveCorrectionCommand(text, recognizesCorrection: Self.isMidTaskCorrection) else {
            return false
        }
        if command == .stop { return true }
        return admitsLiveCorrections
    }

    func handleLiveCorrection(_ text: String, mode: BrainExecutionMode,
                              spoken: Bool = false) -> LiveCorrectionHandling {
        if !spoken, !SpokenInterrupt.matches(text), let handled = handleTypedStrokeRevision(text, mode: mode) {
            return handled
        }
        guard mode == activeMode, correctionControlAvailable(text),
              let command = LiveCorrectionCommand(text, recognizesCorrection: Self.isMidTaskCorrection) else {
            return .unrecognized
        }
        if backgroundSchedule.running {
            emergencyStop(reason: "Background queue stopped. Review the last app before continuing.")
            return .handled
        }
        if conversations.isPrivate || progressPrivate {
            emergencyStop(reason: "Stopped. Start a new request in Private mode.")
            return .handled
        }
        switch command {
        case .stop:
            emergencyStop(reason: "Stopped")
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
                _ = submitCommand("Resume", mode: mode, notes: nil)
            } else if correctionPhase == .parked || isRunning {
                statusLine = correctionPhase == .parked ? "No safe checkpoint. Check the window and start a new request."
                    : "The task is already running."
            }
        }
        return .handled
    }

    private func stageLiveCorrectionDraft(_ correction: LiveCorrectionDraft, replace: Bool) {
        let revised = correction.text.replacingOccurrences(
            of: #"^(?:actually|instead|darasal|nahi|nahin|दरअसल|नहीं)[,\s]+"#,
            with: "", options: [.regularExpression, .caseInsensitive])
        if replace { draft.load(revised, voiceDerived: correction.voiceDerived) }
        draft.notice = replace ? "Check the unfinished action and review the full revised request."
            : "Check the unfinished action before submitting the revised request."
    }

    func beginLiveCorrection(on conn: BrainConnection) {
        guard connection === conn, correctionPhase == .idle else { return }
        // Speech onset can arrive before the final transcript or any typed control.
        guard !conversations.isPrivate, !progressPrivate else {
            emergencyStop(reason: "Stopped. Start a new request in Private mode.")
            return
        }
        authority?.pauseForCorrection()
        clearStreamingReply()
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
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, self.connection === conn, self.correctionPhase == .draining else { return }
            self.emergencyStop(reason: "Couldn’t confirm the pause. Check the window.", interrupted: true)
        }
    }

    func completeLiveCorrectionPause(resumeID: UUID?, uncertain: Bool) {
        guard correctionPhase == .draining, !nativeActionPending else { return }
        correctionTimeout?.cancel()
        correctionTimeout = nil
        let unresolved = uncertain || authority?.hasUnresolvedWrite == true || currentTurn?.uncertain == true
        guard !unresolved, !external, activeMode == .drive, currentTurn?.usedAppNotes != true,
              let resumeID, progressID == resumeID, showsTaskSteps else {
            // A stroke transcript can deliver the replacement before the pause settles.
            // A previously submitted correction awaiting acceptance belongs to the old turn.
            let receivedReplacement = pendingCorrection != nil && !awaitingCorrection
            guard isLiveStreaming, !correctionFromText, !receivedReplacement else {
                let message = unresolved ? "Paused." : "Paused. No safe checkpoint is available. Start a new request."
                let staged = pendingCorrectionDraft
                emergencyStop(reason: message, interrupted: true, unresolvedEffect: unresolved)
                if let staged { stageLiveCorrectionDraft(staged, replace: draft.text.isEmpty) }
                return
            }
            // A partial stroke or other ambiguous effect can still receive the
            // user's final correction. The old writer stays revoked and no checkpoint is shown.
            let message = unresolved
                ? "A desktop change may have occurred. Check the target before submitting a revised request."
                : "No safe checkpoint. Say a correction to stage it for review, or type a new request."
            finishTurn(.interrupted, summary: message, unresolved: unresolved)
            taskStarted = false
            isRunning = false
            correctionPhase = .parked
            release(stopped: true)
            statusLine = message
            companion.finishTask(status: "stopped", text: message, listening: true)
            correctionTimeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(45)) } catch { return }
                guard let self, self.correctionPhase == .parked, self.pausedTask == nil else { return }
                self.emergencyStop(reason: message, interrupted: true)
            }
            return
        }
        drivePause.hold(resumeID)
        progressID = nil
        taskStarted = false
        isRunning = false
        correctionPhase = .parked
        let message = pendingCorrection == nil ? "Paused. Say “Canopy, resume” or type Resume."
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
