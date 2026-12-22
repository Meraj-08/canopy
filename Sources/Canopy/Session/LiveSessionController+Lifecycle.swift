import AppKit
import Combine
import CryptoKit
import CanopyBrainClient
import CanopyOverlay
import CanopySpeech
import Foundation
import os
import SwiftUI

extension LiveSessionController {
    func discardPausedTask() {
        pauseExpiry?.cancel()
        drivePause.stop()
        pendingCorrection = nil
        taskSteps = []
    }

    func confirmPausedTask() {
        guard drivePause.reviewing, activeMode == .drive else { return }
        _ = submitCommand("Resume", mode: .drive, notes: nil, confirmedResume: true)
    }

    func reserve(_ body: String, mode: BrainExecutionMode) -> Bool {
        guard !isRunning, !nativeActionPending, grant == nil else { statusLine = "Busy"; return false }
        if mode == .drive || mode == .background {
            do { grant = try ExecutionBroker.local(body) }
            catch ExecutionBroker.Failure.busy { statusLine = "Busy"; return false }
            catch { statusLine = "Read-only • writer unavailable"; return false }
        }
        return true
    }

    func release(stopped: Bool) {
        if stopped { pendingAppChoice = nil }
        if let grant { ExecutionBroker.shared?.finish(grant, stopped: stopped) }
        grant = nil
        if external { external = false; detachSession() }
    }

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

    func emergencyStop(reason: String = "Stopped (Esc×2)", interrupted: Bool = false, takeover: Bool = false) {
        authority?.revoke()
        editReviews.invalidate()
        executor?.clearReview()
        unresolvedIntentPanel.cancel()
        noteTextEditFailure(interrupted ? "session.interrupted" : "session.stopped")
        writtenHints.cancel()
        clearLesson()
        pipWatch.dismiss()
        interruptedEdit = nil
        let unresolved = authority?.hasUnresolvedWrite == true || currentTurn?.uncertain == true
        pauseExpiry?.cancel()
        if takeover, !unresolved, taskStarted, let progressID {
            drivePause.hold(progressID)
            pauseExpiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(1800)) } catch { return }
                guard let self, self.pausedTask == progressID else { return }
                self.discardPausedTask()
                self.statusLine = "The paused task expired."
            }
        } else {
            drivePause.stop()
        }
        progressID = nil
        if pausedTask == nil { taskSteps = []; pendingCorrection = nil }
        let reason = unresolved
            ? reason + ". A desktop change may have occurred. Check the target." : reason
        finishTurn(interrupted ? .interrupted : .stopped, summary: reason, unresolved: unresolved)
        if reviewedVoice.isActive { reviewedVoice.stop() }
        inputMonitor.stop()
        authority = nil
        takeoverDetector?.disarm()
        takeoverDetector?.stopLiveMonitor()
        takeoverDetector = nil
        if isRunning && !external && !lastGoalText.isEmpty { handoffSummary = handoffDetail(reason) }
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
        connectedProviders = []
        reviewPanel.dismiss()
        executor?.revokeCaptureScope()
        executor = nil
        boundTarget = nil
        eventLoopTask?.cancel()
        eventLoopTask = nil
        let activeConn = connection
        connection = nil
        plannerSwitch.disconnect()
        plannerSwitchSupported = false
        let preservingTask = pausedTask != nil
        Task.detached { await activeConn?.stopAndDisconnect(preservingTask: preservingTask) }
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
        connectionState = .stopped
    }

    func shutdownOnQuit() {
        emergencyStop(reason: "Shutting down", interrupted: true)
        Task { await claudeExternalAgent.stopSession(liveSession: self) }
        // The app exits as soon as this returns, so a Task would never get to stop the brain.
        processManager.stopForQuit()
    }
}
