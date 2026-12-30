import AppKit
import Combine
import CryptoKit
import CanopyBrainClient
import CanopyCursor
import CanopyOverlay
import CanopySpeech
import Foundation
import os
import SwiftUI

extension LiveSessionController {
    func requestUndo() {
        guard canRequestUndo, let target = boundTarget, canStart(activeMode, target: target), targetIsCurrent,
              let conn = connection, let gate = authority, let turn = gate.activeRevision,
              let executor, let broker = localWriter,
              reserve("undo", mode: activeMode) else { return }
        guard let grant, executor.bindUndo(grant, broker: broker, target: target, authority: gate),
              beginTurn(goal: "Undo window placement", target: target, mode: activeMode) else {
            release(stopped: true)
            return
        }
        beginHandoffProgress(goal: "", mode: activeMode)
        isRunning = true
        statusLine = "Undo requested"
        companion.transition(to: .thinking, text: statusLine)
        Task { @MainActor in
            let session = await conn.sessionID
            guard connection === conn, self.grant == grant else { return }
            guard let session, !Task.isCancelled, authority === gate, gate.activeRevision == turn,
                  self.executor === executor, boundTarget == target, targetIsCurrent,
                  executor.readyUndo(grant, broker: broker, session: session, target: target) else {
                emergencyStop(reason: "The window changed before Undo.")
                return
            }
            do { try await conn.sendUndoRequest() }
            catch {
                if connection === conn { emergencyStop(reason: "Could not request undo") }
            }
        }
    }

    func expireWindowRestore(_ expected: ExecutionBroker.Grant) {
        guard grant == expected, executor?.awaitingWindowRestore == true else { return }
        emergencyStop(reason: "Undo confirmation timed out. Check the window.", unresolvedEffect: true)
    }

    func stopTask(stopTiming: ResponseTiming.StopTimingContext? = nil) {
        // The first Stop already retired the writer. A repeat while replacing
        // its socket must neither open another connection nor mute the device.
        if voiceHandoff != nil, pausedTask == nil, !isRunning, !taskStarted, pendingApproval == nil,
           !screenCaptureEnabled, !nativeActionPending {
            return
        }
        emergencyStop(reason: "Stopped", stopTiming: stopTiming, keepListening: true)
    }

    func doubleEscape(inputMs: Double?) {
        emergencyStop(reason: "Emergency Stop (Esc×2)", stopTiming: .init(inputMs: inputMs))
    }

    func emergencyStop(reason: String = "Stopped (Esc×2)", interrupted: Bool = false, takeover: Bool = false,
                       preservingCorrection: Bool = false, unresolvedEffect: Bool = false,
                       transportLost: Bool = false, stopTiming: ResponseTiming.StopTimingContext? = nil,
                       keepListening: Bool = false) {
        _ = finishRetiringVoice()
        takeoverSpeech = nil
        let canPark = activeMode == .drive && preferences.effective.driveConsent && !external &&
            taskStarted && progressInCurrentConversation && currentTurn?.usedAppNotes != true &&
            progressID.map { !drivePause.revoked.contains($0) } == true
        let retainAudio = keepListening && (!takeover || (canPark && boundTarget != nil)) && liveAudioIsCurrent() && hudVisible != false &&
            !external && !conversations.isPrivate && !progressPrivate && !backgroundSchedule.running &&
            !unresolvedEffect && authority?.hasUnresolvedWrite != true && currentTurn?.uncertain != true &&
            historyCheck == nil && !unreportedReservation &&
            ((connection != nil && voiceHandoff == nil) || listeningWhileTakenOver)
        if micEnabled && !retainAudio { launchVoiceSuppressed = true }
        launchVoiceAttempted = false
        let listeningTarget = boundTarget
        voiceHandoff?.cancel()
        voiceHandoff = nil
        authority?.revoke()
        inputDriver.releaseAllHeldInputs()
        discardInterruptedInk()
        let interruptedDrawing = takeover && activeMode == .drive && authority?.needsCanvasProof == true
        if interruptedDrawing {
            interruptedCanvas = true
            if canPark, !conversations.isPrivate, !progressPrivate, let authority {
                captureInterruptedInk(from: authority)
            }
        }
        clearParagraphAndPoints()
        executor?.finishWindowRestore(grant: grant, status: nil)
        executor?.clearReferences()
        restartRecoveryOffer = nil
        answerProvenance = AnswerProvenance()
        backgroundSchedule = BackgroundSchedule()
        correctionTimeout?.cancel()
        correctionTimeout = nil
        correctionPhase = .idle
        correctionFromText = false
        if !preservingCorrection {
            correctionScreenTarget = nil
            resumeLiveMicrophone = false
        }
        nativeExecution?.cancel()
        nativeExecution = nil
        if takeover, !external, !conversations.isPrivate, let boundTarget {
            appExperience.takeover(in: boundTarget.bundle)
        }
        let cursorDismissReason: AgentCursorLifecycle.DismissReason = takeover
            ? .takeover
            : (reason.contains("Esc") ? .doubleEscape : .stopped)
        agentCursor.dismiss(cursorDismissReason)
        editReviews.invalidate()
        executor?.clearReview()
        unresolvedIntentPanel.cancel()
        noteTextEditFailure(interrupted ? "session.interrupted" : "session.stopped")
        writtenHints.cancel()
        clearLesson()
        pipWatch.dismiss()
        interruptedEdit = nil
        let checkWrite = authority?.hasUnresolvedWrite == true && activeMode == .drive &&
            !external && !interrupted && !transportLost && !preservingCorrection && !conversations.isPrivate
        let unresolved = unresolvedEffect || authority?.hasUnresolvedWrite == true || currentTurn?.uncertain == true
        let usedAppNotes = currentTurn?.usedAppNotes == true
        if !preservingCorrection { pauseExpiry?.cancel() }
        if takeover, canPark, !unresolved, let progressID {
            drivePause.hold(progressID, needsCanvasProof: authority?.needsCanvasProof == true)
            pauseExpiry = Task { [weak self] in
                do { try await Task.sleep(for: DrivePause.lifetime) } catch { return }
                guard let self, self.pausedTask == progressID else { return }
                self.discardPausedTask()
                self.statusLine = "The paused task expired."
            }
        } else if !preservingCorrection {
            drivePause.stop()
        }
        progressID = nil
        if pausedTask == nil {
            taskSteps = []
            if !awaitingCorrection { pendingCorrection = nil }
        }
        let stopReason: String
        if takeover && usedAppNotes {
            stopReason = "This task used your app notes, so it can’t be resumed. Start it again."
        } else if interruptedDrawing || (preservingCorrection && drivePause.needsCanvasProof) {
            stopReason = Self.missingInkMessage
        } else {
            stopReason = reason
        }
        let reason = unresolved
            ? stopReason + (stopReason.hasSuffix(".") ? "" : ".")
                + " A desktop change may have occurred. Check the target." : stopReason
        finishTurn(interrupted ? .interrupted : .stopped, summary: reason, unresolved: unresolved)
        taskView.canUndo = false
        if takeover && !unresolved && (taskStarted || isRunning) {
            if usedAppNotes {
                taskView.state = .ended(.notPossible(stopReason))
            } else {
                taskView.state = .ended(pausedTask != nil ? .takenOver : .stopped)
            }
        } else if pausedTask == nil {
            switch taskState {
            case .ended(.takenOver), .ended(.paused): taskView.state = .ended(.stopped)
            default: break
            }
        }
        settleCorrection(accepted: false)
        if reviewedVoice.isActive { reviewedVoice.stop() }
        livePartialTranscript = ""
        preliminarySpeech.reset()
        responseTiming.finishSpeechUtterance()
        if !retainAudio { inputMonitor.stop() }
        authority = nil
        takeoverDetector?.disarm()
        takeoverDetector?.stopLiveMonitor()
        takeoverDetector = nil
        if isRunning && canKeepHandoffProgress { handoffSummary = handoffDetail(reason) }
        stoppedWrite = checkWrite ? grant.flatMap { localWriter?.stoppedWrite($0) } : nil
        release(stopped: true)
        generation += 1
        voiceStartFailure = nil
        if !retainAudio {
            voiceWatch?.cancel()
            requestedVoice = nil
            micEnabled = false
            acceptAudioAfter = nil
        }
        endSharing(revokeVoiceDraft: false)
        taskStarted = false
        observationWatch?.cancel()
        observationWatch = nil
        frameProbe = nil
        mediaGeneration += 1
        connectionAttempt?.cancel()
        connectionAttempt = nil
        connectedMode = nil
        recordConnectedProviders([])
        reviewPanel.dismiss()
        executor?.revokeCaptureScope()
        executor = nil
        boundTarget = nil
        pendingApproval = nil
        connectionHealth.reset(transportLost: transportLost && hudVisible != false && !conversations.isPrivate)
        plannerSwitch.disconnect()
        localPlannerConnected = false
        liveViewUse.launched = false
        liveViewUse.connected = false
        if !retainAudio { audio.stop() }
        revokeVoiceDraftRecovery()
        if !retainAudio {
            inputDriver.removeEscapeMonitors()
        } else if activeMode == .drive {
            // The retiring Drive detector owned Esc×2. Cover the handshake gap.
            registerEscapeMonitor { [weak self] inputMs in
                self?.doubleEscape(inputMs: inputMs)
            }
        }
        // Only transient guidance belongs to this overlay. Never undo ink
        // already committed by the released gesture in the user's document.
        annotationStore.clearAll()
        companion.transition(to: .stopped, text: reason)
        overlayController.update(annotations: [], companion: companion)
        if !retainAudio {
            overlayController.hide()
            isLiveStreaming = false
        }
        isRunning = false
        statusLine = takeover && pausedTask != nil && !drivePause.needsCanvasProof
            ? "Paused. Microphone off. Type Resume to continue." : reason
        if let stoppedWrite {
            let alreadyMatching: Bool
            if case .check(_, _, let command?) = historyCheck {
                alreadyMatching = localWriter?.matches(stoppedWrite, command: command) == true
            } else {
                alreadyMatching = false
            }
            if alreadyMatching {
                retainHistorySocket(dismiss: false)
            } else {
                historyCheck = nil
                retainHistorySocket(dismiss: true)
            }
        } else {
            closeSessionSocket(preservingTask: pausedTask != nil)
        }
        connectionState = .stopped
        if retainAudio { handoffListening(to: listeningTarget) }
        if let stopTiming {
            responseTiming.recordStop(
                inputMs: stopTiming.inputMs,
                inputClockOrigin: stopTiming.inputClockOrigin,
                surface: stopTiming.surface
            )
        }
    }

    func shutdownOnQuit() {
        emergencyStop(reason: "Shutting down", interrupted: true)
        Task { await claudeExternalAgent.stopSession(liveSession: self) }
        // The app exits as soon as this returns, so a Task would never get to stop the brain.
        processManager.stopForQuit()
    }
}
