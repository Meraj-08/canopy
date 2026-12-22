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
    var writtenHintsAllowed: Bool {
        let cap = defaults.double(forKey: "canopy.maxSpendUSD")
        return canRecord && lesson == nil && lessonResume == nil && !external &&
            !conversations.isPrivate && !plannerLocalOnly &&
            !requiresFreshSetupPlan && cap.isFinite && cap > 0
    }

    func requestWrittenHint(_ question: String, request: UUID) async throws -> String {
        guard writtenHints.request == request, allowRequest(question), writtenHintsAllowed,
              await processManager.isRunning, await processManager.hasGeminiCredential,
              let plan = await processManager.activePlan, !plan.localOnly, plan.isLoopbackHost,
              let token = await processManager.ownerToken, plan.maxSpendUSD.isFinite, plan.maxSpendUSD > 0
        else { throw CancellationError() }
        let cap = min(0.25, plan.maxSpendUSD, defaults.double(forKey: "canopy.maxSpendUSD"))
        let client = BrainConnection(url: plan.websocketURL, ownerToken: token)
        return try await client.googleWrittenHint(question: question, cap: cap) { [weak self] in
            guard let self else { return false }
            return self.writtenHints.request == request && self.writtenHintsAllowed &&
                self.defaults.double(forKey: "canopy.maxSpendUSD") >= cap
        }
    }

    func pipWatchTarget() -> DesktopTarget? {
        guard canRecord, activeMode != .dryRun, !conversations.isPrivate else { return nil }
        return foreground()
    }

    var canSubmitDraft: Bool {
        guard hudVisible != false, draft.pendingTranscript == nil, !reviewedVoice.isActive else { return false }
        if reviewedWatchSubmission?.isStop == true { return true }
        return !nativeActionPending &&
            !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (voiceDraftReview.stage != .editing || VoiceDraftCommand(draft: draft.text) != nil) &&
            (!isRunning || PhotoshopLesson.acceptsTypedHandoff(draft.text, waitingForClick: canHandoffLesson))
    }

    enum WatchSubmission: Equatable {
        case stopAll, stopWatch
        case explain(String)
        case offer(PipWatchKind, PipWatchNotification, PipWatchLanguage)

        static func classify(_ text: String, mode: BrainExecutionMode,
                             enabled: Bool = PipWatchIntent.isEnabled) -> Self? {
            switch PipWatchIntent.reviewed(text, enabled: true) {
            case .globalStop: return .stopAll
            case .stopWatching: return .stopWatch
            case .propose where mode == .dryRun, .clarify where mode == .dryRun:
                return .explain("Choose an active mode, then use the Watch picker to review and start watching.")
            case .propose where !enabled, .clarify where !enabled:
                return .explain("Use the Watch picker to choose a job and start watching.")
            case .propose(let kind, let notification, let language):
                return .offer(kind, notification, language)
            case .clarify:
                return .explain("Which visible export, build, upload, render or download should I watch?")
            case nil: return nil
            }
        }

        var isStop: Bool { self == .stopAll || self == .stopWatch }
    }

    var reviewedWatchSubmission: WatchSubmission? {
        guard voiceDraftReview.stage != .editing else { return nil }
        return WatchSubmission.classify(draft.text, mode: activeMode)
    }

    @discardableResult
    func submitDraft() -> Bool {
        guard canSubmitDraft, allowRequest(draft.text) else { return false }
        if reviewedWatchSubmission == nil, activeMode == .drive, reviewUnresolvedDriveIntent() { return false }
        if voiceDraftReview.stage == .editing {
            guard let command = VoiceDraftCommand(draft: draft.text),
                  let binding = currentVoiceDraftBinding(recheckPrivacy: true),
                  voiceDraftReview.isCurrent(now: .now) else {
                discardVoiceDraft()
                return false
            }
            guard submitCommand(command.text, mode: activeMode, notes: nil, requiredReviewTarget: binding.target)
            else { return false }
        } else {
            guard sendCommand(draft.text, mode: activeMode) else { return false }
        }
        clearSubmittedDraft()
        return true
    }

    private func reviewUnresolvedDriveIntent() -> Bool {
        if unresolvedIntentPanel.isPresenting {
            unresolvedIntentPanel.reveal()
            return true
        }
        guard !isRunning, !nativeActionPending, grant == nil, !external,
              defaults.bool(forKey: "canopy.driveConsent"), let broker = ExecutionBroker.shared,
              let review = broker.beginUnresolvedIntentReview() else { return false }

        emergencyStop(reason: "Drive paused for interrupted request review")
        let reviewedGeneration = generation
        unresolvedIntentPanel.present(review) { [weak self] inspected in
            guard inspected else {
                broker.cancelUnresolvedIntentReview(review)
                self?.statusLine = "Drive remains paused. A previous change is still uncertain."
                return
            }
            guard let self, self.generation == reviewedGeneration, self.hudVisible != false,
                  self.activeMode == .drive, !self.liveEnabled, !self.isRunning, !self.nativeActionPending,
                  self.grant == nil, !self.external, self.defaults.bool(forKey: "canopy.driveConsent") else {
                broker.cancelUnresolvedIntentReview(review)
                return
            }
            do {
                try broker.acknowledgeUnresolvedIntent(review, manuallyInspected: inspected)
                self.clearSubmittedDraft()
                self.statusLine = "Uncertainty acknowledged. Enter a new Drive request."
            } catch {
                self.statusLine = "Could not acknowledge these receipts. Start a new review."
            }
        }
        return true
    }

    func reviewAppNotes() -> AppNotes.Review? {
        guard activeMode == .dryRun, !isRunning, canSubmitDraft, allowRequest(draft.text), !liveEnabled,
              reviewedWatchSubmission == nil, !conversations.isPrivate else { return nil }
        return appNotes.review(target: foreground(), goal: draft.text, isPrivate: conversations.isPrivate)
    }

    @discardableResult
    func submitDraftWithAppNotes(_ review: AppNotes.Review, selected: Set<UUID>) -> Bool {
        guard canSubmitDraft, allowRequest(draft.text) else { return false }
        if reviewedWatchSubmission != nil { return submitDraft() }
        guard submitCommand(draft.text, mode: activeMode, notes: (review, selected)) else { return false }
        clearSubmittedDraft()
        return true
    }

    private func clearSubmittedDraft() {
        draft.text = ""
        draft.notice = ""
        draft.resetVoiceReview()
        reviewedVoice.reset()
    }

    func resetConversationContext() {
        pendingAppChoice = nil
        progressID = nil
        discardPausedTask()
        progressConversation = nil
        writtenHints.cancel()
        pipWatch.dismiss()
        // Drop the previous brain's last-app shortcut and geometry undo stack too.
        if connection != nil { detachSession() }
        invalidateGuidance()
        // The workspace confirms discard before navigation. Never keep an old
        // draft, transcript or handoff around to be restored into another chat.
        contextRevision += 1
        reviewedVoice.reset()
        draft.text = ""
        draft.notice = ""
        draft.resetVoiceReview()
        draft.voice = .idle
        draft.claudeExternalAgent = false
        beginHandoffProgress(goal: "", mode: activeMode)
        targetBundle = nil
        activeEntryID = nil
        statusLine = "Ready"
        companion.transition(to: .idle, text: statusLine)
    }

    func beginTurn(goal: String, target: DesktopTarget?, mode: BrainExecutionMode,
                           liveVoice: Bool = false, transientReply: Bool = false) -> Bool {
        guard allowRequest(goal) else { return false }
        pendingAppChoice = nil
        targetBundle = target?.bundle
        currentTurn = ConversationTurn(store: conversations, requestID: UUID(), goal: goal,
                                       target: targetBundle, mode: mode, liveVoice: liveVoice, transientReply: transientReply)
        activeEntryID = currentTurn?.entryID
        guard currentTurn != nil else {
            statusLine = conversations.storageError ?? "Couldn’t start this request. Check chat storage or try private mode."
            companion.finishTask(status: "blocked", text: statusLine, listening: isLiveStreaming)
            return false
        }
        return true
    }

    func finishTurn(_ status: ConversationEntry.Status, summary: String, unresolved: Bool = false) {
        editReviews.invalidate()
        pendingApproval = nil
        currentTurn?.finish(status, summary: summary, unresolved: unresolved, onFinish: onTaskFinished)
        tracingTextEdit = false
        currentTurn = nil
    }

    @discardableResult
    func sendCommand(_ text: String, mode: BrainExecutionMode) -> Bool {
        if mode == activeMode, PhotoshopLesson.acceptsTypedHandoff(text, waitingForClick: canHandoffLesson) {
            guard allowRequest(text) else { return false }
            requestLessonHandoff()
            return lessonHandoffRequested
        }
        return submitCommand(text, mode: mode, notes: nil)
    }

    func submitCommand(_ text: String, mode: BrainExecutionMode,
                             notes: (AppNotes.Review, Set<UUID>)?, resuming: LessonSample? = nil,
                             requiredReviewTarget: DesktopTarget? = nil, confirmedResume: Bool = false) -> Bool {
        guard allowRequest(text) else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased() == "resume", let pendingCorrection,
           !allowRequest(pendingCorrection) { return false }
        if notes == nil, resuming == nil, requiredReviewTarget == nil,
           let watch = WatchSubmission.classify(trimmed, mode: mode) {
            switch watch {
            case .stopAll:
                emergencyStop(reason: "Stopped")
            case .stopWatch:
                pipWatch.dismiss()
            case .explain(let message):
                showWatchMessage(message, goal: trimmed, mode: mode)
            case .offer(let kind, let notification, let language):
                guard canRecord, !conversations.isPrivate, mode == activeMode else {
                    showWatchMessage("Watch is unavailable during a task or in Private mode.", goal: trimmed, mode: mode)
                    return true
                }
                let target = pipWatchTarget()
                pipWatch.prepare(target, kind: kind, notification: notification, language: language)
                let message = target?.window == nil
                    ? "Focus the intended app and open the Watch picker to review the job."
                    : "Review the job and choose Start watching."
                showWatchMessage(message, goal: trimmed, mode: mode)
            }
            return true
        }
        guard hudVisible != false, !trimmed.isEmpty, !isRunning, !nativeActionPending,
              grant == nil, !reviewedVoice.isActive else { return false }
        if micEnabled { emergencyStop(reason: "Switched to typed input") }
        let target = foreground()
        if let requiredReviewTarget, target != requiredReviewTarget || !voiceDraftPrivacyAllowed {
            statusLine = "Voice suggestion expired. Type a new request."
            return false
        }
        if let (review, selected) = notes {
            guard mode == .dryRun, !liveEnabled,
                  let assembled = appNotes.request(for: review, selected: selected, target: target,
                                                   goal: text, isPrivate: conversations.isPrivate) else {
                draft.notice = "App notes were not sent. Review them again in the intended window."
                return false
            }
            guard allowRequest(assembled) else { return false }
        }
        let continuation = trimmed.lowercased() == "resume"
        let correcting = trimmed.lowercased().hasPrefix("actually,") || trimmed.lowercased().hasPrefix("actually use ")
        let resumeID = showsTaskSteps ? pausedTask : nil
        if continuation || correcting {
            guard resumeID != nil, mode == .drive, notes == nil, requiredReviewTarget == nil else {
                statusLine = "No paused Drive task in this conversation."
                return false
            }
            if correcting {
                pendingCorrection = trimmed
                statusLine = "Change staged. Type Resume to continue."
                return true
            }
            guard drivePause.allowsResume(confirmed: confirmedResume) else {
                if pausedTask == nil { discardPausedTask() }
                statusLine = pausedTask == nil ? "The paused task expired." : "Review the remaining steps before continuing."
                return true
            }
        }
        let textEditEntry = Self.isNewTextEditSubmission(trimmed)
        if textEditEntry {
            textEditFirstFailure = nil
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
            Self.textEditLog.info("build=\(version, privacy: .public) mode=\(mode.rawValue, privacy: .public) surface=local_composer operations=open,new_document,type")
        }
        let confirmations = defaults.object(forKey: "canopy.confirmations") as? Bool ?? true
        if textEditEntry, mode != .dryRun {
            let failure: (code: String, message: String)?
            if mode != .drive {
                failure = ("entry.drive_mode", "Creating and typing in a new TextEdit document requires Drive.")
            } else if !defaults.bool(forKey: "canopy.driveConsent") {
                failure = ("entry.drive_consent", "Drive consent is required in Settings.")
            } else if !confirmations {
                failure = ("entry.confirmations", "Enable confirmations to review the TextEdit edit.")
            } else if screenCaptureEnabled {
                failure = ("entry.screen_scope", "Stop screen sharing before requesting a new TextEdit window.")
            } else if target == nil {
                failure = ("entry.foreground_target", "Focus a supported app outside Canopy and submit again.")
            } else {
                failure = nil
            }
            if let failure {
                noteTextEditFailure(failure.code, force: true)
                statusLine = failure.message
                if beginTurn(goal: trimmed, target: target, mode: mode) { finishTurn(.blocked, summary: statusLine) }
                companion.finishTask(status: "blocked", text: statusLine, listening: isLiveStreaming)
                return false
            }
        }
        guard canStart(mode, target: target) else {
            if beginTurn(goal: trimmed, target: target, mode: mode) { finishTurn(.blocked, summary: statusLine) }
            return false
        }
        selectMode(mode)
        guard beginTurn(goal: trimmed, target: target, mode: mode, transientReply: notes != nil) else { return false }
        tracingTextEdit = textEditEntry
        guard reserve(trimmed, mode: mode) else {
            noteTextEditFailure("entry.writer")
            companion.finishTask(status: "blocked", text: statusLine, listening: isLiveStreaming)
            finishTurn(.refused, summary: statusLine)
            return false
        }
        beginHandoffProgress(goal: notes == nil ? trimmed : "", mode: mode)
        lessonResume = resuming
        let correction = continuation ? pendingCorrection : nil
        pendingCorrection = nil
        if continuation { drivePause.beginResume() } else { drivePause.stop() }
        pauseExpiry?.cancel()
        progressID = nil
        taskSteps = []
        progressConversation = conversations.selectedID
        progressPrivate = conversations.isPrivate
        start(trimmed, mode: mode, target: target, notes: notes, localReview: requiredReviewTarget != nil,
              resumeID: continuation ? resumeID : nil, correction: correction, confirmedResume: confirmedResume)
        return true
    }

    private func showWatchMessage(_ message: String, goal: String, mode: BrainExecutionMode) {
        guard !isRunning, !nativeActionPending else { return }
        statusLine = message
        companion.displayReply(message, listening: isLiveStreaming)
        if beginTurn(goal: goal, target: nil, mode: mode) {
            currentTurn?.receiveReply(message)
            finishTurn(.completed, summary: message)
        }
    }

    static func isNewTextEditSubmission(_ goal: String) -> Bool {
        goal.range(of: #"^open +textedit[ ,]+(?:then +)?create +a +new +blank +document[ ,]+(?:and +)?type +\S"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    func noteTextEditFailure(_ predicate: String, force: Bool = false) {
        guard (force || tracingTextEdit), textEditFirstFailure == nil else { return }
        textEditFirstFailure = predicate
        Self.textEditLog.info("first_failed_predicate=\(predicate, privacy: .public)")
    }

    func start(_ trimmed: String, mode: BrainExecutionMode, target: DesktopTarget?,
                       notes: (AppNotes.Review, Set<UUID>)?, localReview: Bool = false, resumeID: UUID? = nil,
                       correction: String? = nil, confirmedResume: Bool = false) {
        isRunning = true
        statusLine = "Connecting to Canopy Brain…"
        companion.transition(to: .thinking, text: statusLine)

        let requestedGeneration = generation
        let requestedTurn = currentTurn
        Task { @MainActor in
            guard requestedGeneration == generation, isRunning, currentTurn === requestedTurn else { return }
            var predicate = "entry.authenticated_route"
            do {
                try await ensureConnected(mode: mode)
                guard requestedGeneration == generation, currentTurn === requestedTurn, let conn = connection,
                      let turn = authority?.activeRevision else { return }
                if localReview {
                    let verifiedLocal = await conn.routeHandshake?.localOnly == true
                    guard verifiedLocal, voiceDraftPrivacyAllowed, connection === conn,
                          requestedGeneration == generation, currentTurn === requestedTurn else {
                        throw BrainProtocolError.invalidEnvelope("Voice suggestion requires Local only")
                    }
                }
                companion.transition(to: .thinking, text: trimmed)
                if hudVisible != true || mode == .guide { overlayController.show() }
                overlayController.update(annotations: annotationStore.items, companion: companion)

                guard !taskStarted else { return }
                predicate = "entry.initial_observation"
                try await observeTarget(on: conn, target: target)
                guard requestedGeneration == generation, currentTurn === requestedTurn, connection === conn, !taskStarted,
                      authority?.activeRevision == turn else { return }
                guard hudVisible != false, boundTarget == target, target == nil || foreground() == target else {
                    throw BrainProtocolError.invalidEnvelope("Target changed before submission")
                }
                if localReview && (!voiceDraftPrivacyAllowed || executor?.hasSensitiveContent != false) {
                    throw BrainProtocolError.invalidEnvelope("Voice suggestion context changed")
                }
                if lessonResume != nil {
                    guard mode == .drive, driveLessonEnabled, grant != nil, notes == nil else {
                        return emergencyStop(reason: "Drive authorization changed")
                    }
                    statusLine = "Rechecking Photoshop…"
                    try await conn.resumeLesson()
                    return
                }
                let request: String
                if let (review, selected) = notes {
                    guard activeMode == .dryRun, !liveEnabled, let executor, !executor.hasSensitiveContent,
                          executor.diagnosticObservation(background: false) == target,
                          let reviewedRequest = appNotes.request(for: review, selected: selected, target: foreground(),
                                                                 goal: review.goal, isPrivate: conversations.isPrivate) else {
                        throw BrainProtocolError.invalidEnvelope("App notes were not sent. Review them again in the intended window.")
                    }
                    request = reviewedRequest
                } else {
                    request = trimmed
                }
                statusLine = "Sent (\(mode.rawValue))"
                predicate = "entry.send_request"
                if let resumeID {
                    try await conn.resumeTask(resumeID, correction: correction, confirmed: confirmedResume)
                } else {
                    try await conn.sendTextRequest(request)
                }
            } catch {
                guard requestedGeneration == generation, currentTurn === requestedTurn else { return }
                noteTextEditFailure(predicate)
                if lessonResume != nil { return emergencyStop(reason: "Couldn’t resume the lesson in Drive") }
                overlayController.clearGuidance()
                statusLine = "Brain error: \(error.localizedDescription)"
                companion.finishTask(status: "failed", text: statusLine, listening: isLiveStreaming)
                overlayController.update(annotations: annotationStore.items, companion: companion)
                isRunning = taskStarted
                if !taskStarted {
                    finishTurn(.failed, summary: statusLine)
                    release(stopped: true)
                }
            }
        }
    }
}
