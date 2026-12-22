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
    func beginHandoffProgress(goal: String, mode: BrainExecutionMode) {
        handoffRunID = UUID()
        lastGoalText = goal
        handoffMode = mode
        handoffTarget = nil
        handoffSummary = ""
        verifiedActions = []
        unresolvedActions = []
    }

    func handoffDetail(_ raw: String) -> String {
        let filtered = PromptInjectionFilter().sanitizeUntrusted(raw)
        return filtered.detectedInjection ? "[untrusted content omitted]" : String(filtered.sanitizedText.prefix(320))
    }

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
        // Stable across sheet redraws, distinct for a new task or different draft.
        let id = SHA256.hash(data: Data((handoffRunID.uuidString + goal).utf8))
            .map { String(format: "%02x", $0) }.joined()
        return ClaudeHandoffPackage(
            handoffID: id,
            goal: goal,
            mode: sameRun ? (handoffMode ?? activeMode).rawValue : activeMode.rawValue,
            targetApp: sameRun ? handoffTarget : nil,
            progressSummary: sameRun ? handoffSummary : "",
            verifiedActions: sameRun ? verifiedActions : [],
            unresolvedActions: sameRun ? unresolvedActions : [],
            mcpAttached: mcpAttached,
            mcpStatus: mcpStatus
        )
    }

    private func confirmExternal(_ pending: ExecutionBroker.Grant, text: String) {
        pendingAppChoice = nil
        discardPausedTask()
        grant = pending
        isRunning = true
        statusLine = "Review paired client request"
        pendingApproval = statusLine
        activeEntryID = nil
        targetBundle = nil
        companion.transition(to: .confirming, text: statusLine)
        reviewPanel.presentGoal(text, mode: activeMode) { [weak self] approved in
            guard let self, self.grant == pending else { return }
            self.pendingApproval = nil
            guard approved else { self.declineExternal(); return }
            self.detachSession()
            self.external = true
            let target = self.foreground()
            self.targetBundle = target?.bundle
            guard self.canStart(self.activeMode, target: target) else { self.declineExternal(); return }
            self.start(text, mode: self.activeMode, target: target, notes: nil)
        }
    }

    private func declineExternal() {
        pendingApproval = nil
        takeoverDetector?.setReviewWindow(nil)
        reviewPanel.dismiss()
        release(stopped: true)
        isRunning = false
        statusLine = "Paired client request stopped"
        companion.finishTask(status: "stopped", text: statusLine, listening: isLiveStreaming)
    }

    func recordExecutedAction(_ action: DesktopAction, result: DesktopResult) {
        recordActionProgress(
            id: action.id,
            kind: action.kind,
            verified: result.verified,
            certainty: result.dispatchCertainty,
            evidence: result.evidence,
            message: result.message
        )
    }

    func recordActionProgress(
        id: String,
        kind: String,
        verified: Bool,
        certainty: DispatchCertainty,
        evidence: String,
        message: String
    ) {
        let target = observedBundle ?? ""
        handoffTarget = observedBundle ?? handoffTarget
        let summary = handoffDetail(evidence.isEmpty ? message : evidence)
        if verified {
            verifiedActions.append(ClaudeHandoffActionRecord(
                actionID: id,
                action: kind,
                target: target,
                status: "verified",
                evidence: summary
            ))
        } else if certainty == .dispatched {
            unresolvedActions.append(ClaudeHandoffActionRecord(
                actionID: id,
                action: kind,
                target: target,
                status: "dispatched_not_verified",
                evidence: summary
            ))
        } else if certainty != .notSent {
            unresolvedActions.append(ClaudeHandoffActionRecord(
                actionID: id,
                action: kind,
                target: target,
                status: "unresolved",
                evidence: summary
            ))
        }
    }
}
