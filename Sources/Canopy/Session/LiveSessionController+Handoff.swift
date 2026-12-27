import AppKit
import Combine
import CryptoKit
import CanopyBrainClient
import CanopyOverlay
import CanopySpeech
import Foundation
import os
import SwiftUI

extension ClaudeHandoffPackage {
    var carriesProgress: Bool {
        !progressSummary.isEmpty || !verifiedActions.isEmpty || !unresolvedActions.isEmpty
    }
}

extension LiveSessionController {
    func ensureGoalPort() throws -> LocalGoalPort {
        if let goalPort { return goalPort }
        guard let owner = ExecutionBroker.shared else { throw ExecutionBroker.Failure.unavailable }
        let port = LocalGoalPort(
            owner: owner,
            pairs: staticMCPPairs,
            available: { [weak self] in
                guard let self else { return false }
                return self.canRecord
            },
            submit: { [weak self] grant, text in
                guard let self else {
                    owner.finish(grant, stopped: true)
                    return
                }
                self.confirmExternal(grant, text: text)
            },
            cancel: { [weak self] id in
                guard let self, self.grant?.id == id else { return }
                if self.external { self.emergencyStop(reason: "Client cancelled") }
                else { self.declineExternal() }
            }
        )
        port.observationConsent = pairedObservationConsent
        port.observationGrantDropped = { [weak self] agent in
            if self?.pairedObservationWindow?.offer.agent.id == agent { self?.stopPairedObservationWindow() }
        }
        port.prepareObservation = { [weak self] id, rawID, view in
            guard let self else { throw PairedObservationRefusal.notAllowed }
            return try await self.preparePairedObservation(id: id, rawID: rawID, view: view)
        }
        goalPort = port
        return port
    }

    func issueScopedMCPToken() throws -> String {
        let port = try ensureGoalPort()
        let token = LocalGoalPort.generateScopedToken()
        guard port.registerScopedToken(token) else { throw ExecutionBroker.Failure.unavailable }
        do {
            try port.listen()
        } catch {
            port.revokeScopedToken(token)
            throw error
        }
        return token
    }

    func revokeScopedMCPToken(_ token: String) {
        goalPort?.revokeScopedToken(token)
    }

    func buildHandoffPackage(
        draftGoal: String,
        mcpAttached: Bool,
        mcpStatus: ClaudeExternalMCPReport?
    ) -> ClaudeHandoffPackage? {
        let draftTrimmed = draftGoal.trimmingCharacters(in: .whitespacesAndNewlines)
        let goal = !draftTrimmed.isEmpty ? draftTrimmed : lastGoalText
        guard !goal.isEmpty, RequestGuard.allows(goal), !isRunning, !nativeActionPending, !liveEnabled else { return nil }
        let sameRun = goal == lastGoalText
        let includeProgress = sameRun && canKeepHandoffProgress
        // Stable across sheet redraws, distinct for a new task or different draft.
        let id = SHA256.hash(data: Data((handoffRunID.uuidString + goal).utf8))
            .map { String(format: "%02x", $0) }.joined()
        return ClaudeHandoffPackage(
            handoffID: id,
            goal: goal,
            mode: sameRun ? (handoffMode ?? activeMode).rawValue : activeMode.rawValue,
            targetApp: sameRun ? handoffTarget : nil,
            progressSummary: includeProgress ? handoffSummary : "",
            verifiedActions: includeProgress ? verifiedActions : [],
            unresolvedActions: includeProgress ? unresolvedActions : [],
            mcpAttached: mcpAttached,
            mcpStatus: mcpStatus
        )
    }

    private func confirmExternal(_ pending: ExecutionBroker.Grant, text: String) {
        discardPausedTask()
        pairedObservationSteps = []
        progressPrivate = conversations.isPrivate
        grant = pending
        isRunning = true
        taskView = TaskView(started: Date(), state: .asking)
        statusLine = "Review paired client request"
        pendingApproval = statusLine
        activeEntryID = nil
        targetBundle = nil
        companion.transition(to: .confirming, text: statusLine)
        // An agent never raises the pointer question. Without that yes, or a window, Pip only plans.
        let plansOnly = (activeMode == .drive || activeMode == .background) && (!preferences.effective.driveConsent || foreground() == nil)
        let mode: BrainExecutionMode = plansOnly ? .dryRun : activeMode
        reviewPanel.presentGoal(text, mode: mode, agentMayHaveRead: agentMayHaveRead(pending.id)) { [weak self] approved in
            guard let self, self.grant == pending else { return }
            self.pendingApproval = nil
            guard approved else { self.declineExternal(); return }
            self.detachSession()
            self.external = true
            self.readGate.beginTask(alreadyRead: self.agentMayHaveRead(pending.id))
            let target = self.foreground()
            self.targetBundle = target?.bundle
            if plansOnly { self.enterPlanOnly() }
            guard self.canStart(mode, target: target) else { self.declineExternal(reason: self.statusLine); return }
            self.pairedObservationAllowsWindowlessTask = mode == .dryRun && target == nil
            self.start(text, mode: mode, target: target, notes: nil)
        }
    }

    /// A page the agent read earlier may have written this request.
    private func agentMayHaveRead(_ task: UUID) -> Bool { goalPort?.agentMayHaveRead(task) ?? true }

    private func declineExternal(reason: String? = nil) {
        pendingApproval = nil
        reviewPanel.dismiss()
        release(stopped: true)
        isRunning = false
        taskView.state = .ended(reason.map(TaskEnd.notPossible) ?? .stopped)
        statusLine = reason ?? "Paired client request stopped"
        companion.finishTask(status: "stopped", text: statusLine, listening: isLiveStreaming)
    }

    func reserve(_ body: String, mode: BrainExecutionMode) -> Bool {
        guard !isRunning, !nativeActionPending, grant == nil else { taskView.blocker = .busy; statusLine = "Busy"; return false }
        if mode == .drive || mode == .background {
            do {
                guard let localWriter else { throw ExecutionBroker.Failure.unavailable }
                grant = try localWriter.local(body)
            }
            catch ExecutionBroker.Failure.busy { taskView.blocker = .busy; statusLine = "Busy"; return false }
            catch { statusLine = "Read-only • writer unavailable"; return false }
        }
        return true
    }

    func release(stopped: Bool) {
        stopPairedObservationWindow()
        if let grant {
            goalPort?.cancelObservationReplies(task: grant.id)
            localWriter?.finish(grant, stopped: stopped)
        }
        grant = nil
        pairedObservationSteps = []
        pairedObservationAllowsWindowlessTask = false
        if external { external = false; detachSession() }
        else if !stopped { retireContinuityWriter() }
    }
}
