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
              let conn = connection, let turn = authority?.activeRevision,
              reserve("undo", mode: activeMode) else { return }
        guard beginTurn(goal: "Undo window placement", target: target, mode: activeMode) else {
            release(stopped: true)
            return
        }
        beginHandoffProgress(goal: "", mode: activeMode)
        isRunning = true
        statusLine = "Undo requested"
        companion.transition(to: .thinking, text: statusLine)
        Task { @MainActor in
            guard connection === conn, authority?.activeRevision == turn else { return }
            do { try await conn.sendUndoRequest() }
            catch {
                if connection === conn { emergencyStop(reason: "Could not request undo") }
            }
        }
    }

    func emergencyStop(reason: String = "Stopped (Esc×2)", interrupted: Bool = false, takeover: Bool = false,
                       preservingCorrection: Bool = false, unresolvedEffect: Bool = false,
                       transportLost: Bool = false, stopInputMs: Double? = nil,
                       stopInputClockOrigin: String = ResponseTiming.clockOrigin) {
        let stopEntryMs = ResponseTiming.uptimeMs()
        let wasActiveForStop = isRunning || taskStarted || currentTurn != nil || nativeActionPending ||
            liveEnabled || authority?.isActive == true || correctionPhase != .idle
        let shouldRecordStopTiming = takeover || stopInputMs != nil ||
            (wasActiveForStop && !interrupted && !preservingCorrection &&
             (reason.hasPrefix("Stopped") || reason.hasPrefix("Emergency Stop") || reason.hasPrefix("Background queue stopped")))
        clearParagraphAndPoints()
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
        authority?.revoke()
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
        if takeover, !usedAppNotes, !unresolved, taskStarted, let progressID {
            drivePause.hold(progressID)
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
        let stopReason = takeover && usedAppNotes
            ? "This task used your app notes, so it can’t be resumed. Start it again." : reason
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
        inputMonitor.stop()
        authority = nil
        takeoverDetector?.disarm()
        takeoverDetector?.stopLiveMonitor()
        takeoverDetector = nil
        if isRunning && canKeepHandoffProgress { handoffSummary = handoffDetail(reason) }
        stoppedWrite = checkWrite ? grant.flatMap { localWriter?.stoppedWrite($0) } : nil
        release(stopped: true)
        generation += 1
        voiceWatch?.cancel()
        requestedVoice = nil
        micEnabled = false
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
        inputDriver.releaseAllHeldInputs()
        audio.stop()
        revokeVoiceDraftRecovery()
        inputDriver.removeEscapeMonitors()
        annotationStore.clearAll()
        companion.transition(to: .stopped, text: reason)
        overlayController.update(annotations: [], companion: companion)
        overlayController.hide()
        isLiveStreaming = false
        isRunning = false
        statusLine = reason
        if stoppedWrite != nil {
            historyCheck = nil
            retainHistorySocket(dismiss: true)
        } else {
            closeSessionSocket(preservingTask: pausedTask != nil)
        }
        connectionState = .stopped
        if shouldRecordStopTiming {
            responseTiming.recordStop(
                inputMs: stopInputMs ?? stopEntryMs,
                inputClockOrigin: stopInputClockOrigin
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
