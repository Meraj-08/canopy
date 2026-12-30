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
    /// Stop clears boundTarget synchronously. Keep only the original window
    /// and the read-only foreground lookup for the remaining fade.
    func pointerWithdrawalTarget() -> (@MainActor () -> Bool)? {
        guard activeMode == .drive, let target = boundTarget, target.window != nil,
              preferences.effective.agentCursorVisible else { return nil }
        // The main window can outlive focus during takeover.
        return { [foregroundWindow] in foregroundWindow(kAXFocusedWindowAttribute) == target }
    }

    func strokePointer(for gate: LiveExecutionAuthority, revision: UInt64, target: DesktopTarget)
        -> @MainActor (CGPoint) -> Void {
        let session = generation
        let observation = observationGeneration
        let scope = sharingScope
        var cursor: UInt64? = agentCursor.lifecycle.generation
        return { [weak self, weak gate] point in
            guard let self, let gate, !Task.isCancelled, self.authority === gate,
                  gate.activeRevision == revision, self.generation == session,
                  self.agentCursor.lifecycle.generation == cursor else { return }
            let settings = self.preferences.effective
            guard self.observationGeneration == observation, self.sharingScope == scope,
                  self.activeMode == .drive, self.taskStarted, self.isRunning, !self.external,
                  self.boundTarget == target, self.targetIsCurrent, self.nativeActionPending,
                  self.screenCaptureEnabled, self.windowStream?.consentIsCurrent == true,
                  settings.driveConsent, settings.agentCursorVisible else {
                cursor = nil
                if self.agentCursor.isVisible { self.agentCursor.dismiss(.invalidTarget) }
                return
            }
            self.agentCursor.followStroke(at: point)
            cursor = self.agentCursor.isVisible ? self.agentCursor.lifecycle.generation : nil
        }
    }

    func checkEditDestination(_ executor: DesktopActionExecutor, beforeStop: () -> Void = {}) -> Bool {
        guard activeMode == .drive, !external else { return true }
        guard editReviews.document.matches(entry: currentTurn?.entryID, current: executor.editDestination),
              let target = executor.observedTarget, worksBehind || foreground() == target else {
            beforeStop()
            emergencyStop(reason: "Pip stopped because the original document changed or closed. Focus the document you want and start a new request.")
            return false
        }
        return true
    }

    /// Subscribe before the executor can write. Only pixels captured after a committed write
    /// can be sent, and they never become the target of a subsequent command.
    private func observeAction(_ action: DesktopAction, on conn: BrainConnection, executor: DesktopActionExecutor,
                               probe: WindowPlanProbe?, previousWrite: Double?) -> ActionVisionWatch? {
        guard continuousVision, let actionProbe = probe, !external, lesson == nil, activeMode == .drive,
              action.kind != "inspect", let stream = windowStream, let scope = executor.visualScopeID,
              let gate = authority, let revision = gate.activeRevision else { return nil }
        let watch = ActionVisionWatch()
        let actionGeneration = generation
        let sharing = sharingScope
        let media = mediaGeneration
        let valid: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.connection === conn && self.authority === gate && gate.activeRevision == revision &&
                self.generation == actionGeneration && self.mediaGeneration == media &&
                self.sharingScope == sharing && self.windowStream === stream && self.taskStarted && self.nativeActionPending &&
                self.pendingApproval == nil && self.picturesAllowed && self.screenCaptureEnabled &&
                self.preferences.effective.driveConsent && !executor.captureHeld &&
                stream.owns(actionProbe) && stream.consentIsCurrent && !self.stopIfSharingWithdrawn()
        }
        let canShare = executor.actionFrameCheck(stream: stream)
        let updates = stream.observationUpdates(checkStillEvery: VisionFramePump.interval)
        watch.task = Task { [weak self, weak watch, conn] in
            guard await conn.supportsActionVision else { return }
            var probe = actionProbe
            // A warm view takes more pictures at the same pace. Without one, each is a separate paid check.
            var remaining = await conn.supportsLiveView ? 12 : 4
            for await update in updates {
                guard !Task.isCancelled else { return }
                switch update {
                case .layoutRecovered, .invalidated: return
                case .freshSnapshot, .checkStill: break
                }
                guard let write = gate.lastWriteTimestamp, write != previousWrite, valid() else { continue }
                var candidate = stream.latest(since: write)
                if candidate == nil, case .checkStill = update {
                    candidate = try? await stream.awaitFreshFrame(since: write, timeout: .zero)
                }
                guard !Task.isCancelled, valid(), gate.lastWriteTimestamp == write,
                      let frame = candidate, frame.timestamp >= write, probe.isReplaced(by: frame),
                      canShare(frame), stream.isCurrent(frame) else { continue }
                probe = WindowPlanProbe(frame, layoutRevision: stream.currentLayoutRevision)
                watch?.sequence = frame.seq
                watch?.pause = { [weak self, probe] command, seq in
                    guard command == action.id, probe.sequence == seq, gate.lastWriteTimestamp == write,
                          valid(), stream.allowsPlan(probe)
                    else { return }
                    self?.emergencyStop(reason: "The window changed during the action. Check it before continuing.",
                                        interrupted: true)
                }
                self?.readGate.pictureSent()
                do {
                    try await conn.sendLaterFrame(frame, replacing: actionProbe.sequence, scopeID: scope,
                        binding: executor.currentCaptureBinding, command: action.id,
                        feedback: { [weak watch, weak self, weak conn] event in
                            guard let watch, watch.sequence != nil, let self, let conn else { return false }
                            switch event {
                            case .actionPause(let command, let seq):
                                watch.pause?(command, seq)
                            case .budgetReservation:
                                if self.connection === conn { await self.handleServerEvent(event) }
                            default: return false
                            }
                            return true
                        },
                        authorized: { [weak watch] in
                            watch?.sequence == frame.seq && gate.lastWriteTimestamp == write &&
                                valid() && stream.isCurrent(frame)
                        })
                    remaining -= 1
                    if remaining == 0 { return }
                    try await Task.sleep(for: VisionFramePump.interval)
                } catch { return }
            }
        }
        return watch
    }

    /// A fallback may receive text within an approved chain, but cannot inherit
    /// a native decision pending for another recipient or observation.
    func actionScopeIsCurrent(_ scope: SharingScope) -> Bool {
        sharingScope == scope && windowStream?.consentIsCurrent != false &&
            sharingGate.withdrawnSinceGiven(saved: preferences.effective.sharing ?? SharingChoices()).companies.isEmpty
    }

    func finishNativeAction(_ executor: DesktopActionExecutor) {
        nativeActionPending = false
        executor.interruptedEdit = nil
        executor.generalConsent = nil
        executor.confirmAction = nil
        executor.reviewMailUpdate = nil
        executor.takeTurn = nil
        executor.reviewGesture = nil
        executor.passiveOverlayID = nil
        executor.strokePoint = nil
        executor.strokePanelID = nil
        executor.gestureConsent = nil
    }

    func executeServerAction(_ action: DesktopAction) async {
        pendingMotion = nil
        let actionScope = sharingScope
        guard let executor, let conn = connection, let sid = await conn.sessionID else { return }
        let allowHints = appExperience.hints.enabled ? await conn.allowsAppHints : false
        guard connection === conn, self.executor === executor, !Task.isCancelled else { return }
        overlayController.clearGuidance()
        companion.transition(to: .acting, text: action.kind)
        overlayController.update(annotations: annotationStore.items, companion: companion)
        if activeMode == .drive && !preferences.effective.driveConsent {
            emergencyStop(reason: "You turned off pointer and keyboard use, so Pip stopped.")
            return
        }
        if action.id.hasPrefix("review-"), ["type", "ax_set"].contains(action.kind),
           !preferences.effective.confirmations {
            noteTextEditFailure("review.confirmations_revoked")
            emergencyStop(reason: "Edit confirmations withdrawn")
            return
        }
        if executor.requiresEditDestination(action) {
            guard checkEditDestination(executor) else { return }
        }
        if backgroundSchedule.running {
            guard let target = executor.observedTarget, target == boundTarget,
                  backgroundStepIsCurrent(target), !executor.hasSensitiveContent,
                  backgroundSchedule.dispatch(action, in: target) else {
                return emergencyStop(reason: "Queue stopped. The target changed or another action was requested.")
            }
        }
        guard ParagraphHandoff.matchesCommand(action.id, editing: paragraphEdit != nil, transferring: paragraph != nil) else {
            return emergencyStop(reason: "Select the text again.")
        }
        let edit = paragraphEdit
        if let edit, !paragraphAllowed || !edit.accepts(action, executor: executor) {
            return emergencyStop(reason: "I couldn’t verify the selection. Check the heading.")
        }
        let transfer = paragraph
        if let transfer {
            guard paragraphAllowed, readGate.isConnected(to: executor), readGate.hasRead,
                  readGate.task == transfer.gateToken, transfer.prepare(action, executor: executor) else {
                return emergencyStop(reason: "The document changed or the selection expired. Nothing more was sent.")
            }
        }
        defer {
            executor.paragraphWrite = nil
            executor.paragraphBold = nil
            executor.paragraphSelection = nil
        }
        let runID = handoffRunID
        let conversation = currentTurn
        let actionGeneration = generation
        let gate = authority
        let revision = gate?.activeRevision
        pendingApproval = nil
        conversation?.pending(id: action.id, review: false, kind: action.kind)
        let localGoal = !external && !lastGoalText.isEmpty
        let request = localGoal && activeEntryID == conversation?.entryID ? activeRequest : nil
        let recovery = inspectionOnly
        if let recovery {
            guard let stream = windowStream, recovery.matches(stream),
                  recovery.binding == executor.currentCaptureBinding,
                  action.permit?.frameSeq == Int(recovery.sequence), executor.observedTarget == stream.target,
                  screenCaptureEnabled, picturesAllowed, !executor.hasSensitiveContent,
                  !executor.captureHeld, !executor.scopeRevoked, lesson == nil, !action.id.hasPrefix("review-") else {
                return handOffUnverifiedWindow()
            }
        }
        // Only a standalone, locally requested activation is independent of the
        // incomplete window. A window operation needs a new command on a fresh pair.
        let independentApp = recovery != nil && activeMode == .drive && !micEnabled && !isLiveStreaming &&
            !backgroundSchedule.running && paragraph == nil && paragraphEdit == nil
            ? executor.standaloneOpenBundle(action, request: request) : nil
        let superseded = (recovery != nil && independentApp == nil) || visualPlanSuperseded(action)
        guard superseded || validateVisualPlan() else { return }
        if let frameProbe, action.permit?.frameSeq != Int(frameProbe.sequence) {
            emergencyStop(reason: "Action does not match the shared frame", interrupted: true)
            return
        }
        if recoveredObservation, !superseded, ["ax_press", "click"].contains(action.kind) {
            guard let ref = action.element, executor.recoveredButtonIsCurrent(ref) else {
                return handOffUnverifiedWindow()
            }
        }
        if action.kind == "lesson_press" || lesson != nil {
            guard activeMode == .drive, driveLessonEnabled, grant != nil,
                  let sample = lesson?.sample, lessonTargetCurrent(sample),
                  lesson?.consume(action) == true, executor.approveLessonPress(action) else {
                return emergencyStop(reason: "Missing or stale lesson approval")
            }
        }
        var declinedDraft: DesktopAction?
        let comparison = action.args.expect == "new_document" ? DeclinedDraft<AXUIElement>() : nil
        var declinedReview: UUID?
        defer { comparison?.invalidate() }
        nativeActionPending = true
        defer { finishNativeAction(executor) }
        let actionProbe = frameProbe
        let hadPicture = continuousVision && frameProbe != nil
        frameProbe = nil
        let refreshPicture = superseded || (action.kind == "inspect" && refreshNeedsPicture)
        refreshNeedsPicture = false
        if !superseded, ["move_window", "maximize"].contains(action.kind) { windowStream?.prepareForPlacement() }
        if ["reviewed_click", "reviewed_drag"].contains(action.kind) {
            guard let detector = takeoverDetector, let gate = authority, activeMode == .drive,
                  !external, screenCaptureEnabled, detector.isMonitoring else {
                return emergencyStop(reason: "Pip needs Act and a shared window for this step.")
            }
            executor.passiveOverlayID = { [weak self] in self?.overlayController.passiveWindowID }
            executor.gestureConsent = { [weak self, weak executor] in
                guard let self, let executor, !executor.generalActions || executor.generalConsent?() == true else {
                    return false
                }
                return self.connection === conn && self.authority === gate && gate.isActive &&
                    self.executor === executor && self.actionScopeIsCurrent(actionScope) &&
                    self.screenCaptureEnabled && self.activeMode == .drive &&
                    self.preferences.effective.driveConsent && detector.isArmed && detector.isMonitoring
            }
            executor.reviewGesture = { [weak self, weak executor] preview in
                guard let self, let executor else { return false }
                self.pendingApproval = "Review the marked target"
                self.companion.transition(to: .confirming, text: "Review the marked target")
                defer { if self.connection === conn { self.pendingApproval = nil } }
                let approved = await self.reviewPanel.confirmGesture(preview, pointer: {
                    self.approvalPointer(detector, window: $0)
                }) {
                    executor.gestureConsent?() == true
                }
                conversation?.recordReview(id: action.id, decision: approved ? .approved : .notApproved)
                if approved, self.connection === conn, self.authority === gate,
                   self.generation == actionGeneration, gate.activeRevision == revision, revision != nil,
                   self.currentTurn === conversation, !Task.isCancelled {
                    self.showAgentCursor(for: action)
                }
                return approved
            }
        }
        let manipulationPointer = ["visual_act", "canvas", "cross_drag"].contains(action.kind)
        if manipulationPointer {
            // The native driver owns these coordinates. A planner pixel is not an AX point.
            agentCursor.dismiss(.hidden)
            executor.passiveOverlayID = { [weak self] in self?.overlayController.passiveWindowID }
        }
        if executor.generalActions, action.kind != "lesson_press", lesson == nil {
            guard let gate, let detector = takeoverDetector, let grant, let conversation,
                  taskStarted, generalAccess().allowed else {
                return emergencyStop(reason: "Your approval expired. Pip can’t type or click.")
            }
            executor.generalConsent = { [weak self, weak executor] in
                guard let self, let executor, self.executor === executor else { return false }
                return self.connection === conn && self.authority === gate && self.takeoverDetector === detector &&
                    self.grant == grant && self.currentTurn === conversation && self.generation == actionGeneration &&
                    self.taskStarted && gate.activeRevision == revision && revision != nil &&
                    self.actionScopeIsCurrent(actionScope) &&
                    (edit == nil || self.paragraphEdit === edit && self.paragraphAllowed &&
                        edit?.current == true) &&
                    (transfer == nil || self.paragraph === transfer && self.paragraphAllowed &&
                        (action.kind != "type" || self.foreground() == self.boundTarget)) &&
                    self.groundedGuideStillValid &&
                    self.generalAccess(reviewing: true).allowed
            }
            executor.takeTurn = { [weak self, weak executor] step in
                await self?.takeTurn(step, detector: detector) { executor?.generalConsent?() == true } ?? false
            }
            executor.reviewMailUpdate = { [weak self] request, deadline, valid in
                guard let self, valid() else { return .withdrawn }
                self.agentCursor.dismiss(.hidden)
                let line = "Mail changed. Previous approval canceled. Review the updated plan."
                self.pendingApproval = line
                self.statusLine = line
                self.companion.transition(to: .confirming, text: line)
                defer { if self.connection === conn { self.pendingApproval = nil } }
                return await self.reviewPanel.reviewMailUpdate(request, deadline: deadline, pointer: {
                    self.approvalPointer(detector, window: $0)
                }, current: valid)
            }
            executor.confirmAction = { [weak self, weak executor] request, valid in
                guard let self, let executor, executor.generalConsent?() == true, valid() else { return false }
                if executor.requiresEditDestination(action), !self.checkEditDestination(executor) { return false }
                if !manipulationPointer { self.agentCursor.dismiss(.hidden) }
                let line = "Review this step. To allow it, click with a mouse or trackpad."
                self.pendingApproval = line
                self.statusLine = line
                self.companion.transition(to: .confirming, text: line)
                defer { if self.connection === conn { self.pendingApproval = nil } }
                let notice = ParagraphHandoff.formattingNotice(for: action.kind, transfer: transfer)
                let review = UUID()
                let approved = await self.reviewPanel.confirmAction(request, notice: notice, onDecline: {
                    if let comparison {
                        declinedDraft = action
                        declinedReview = review
                        executor.recordDraftDecline(comparison, review: review, turn: conversation.entryID,
                                                    action: action, displayed: request.text)
                    }
                }, pointer: {
                    self.approvalPointer(detector, window: $0)
                }) {
                    executor.generalConsent?() == true && valid() &&
                        (action.kind != "type" || transfer?.reviewCurrent != false)
                }
                if approved { comparison?.invalidate() }
                conversation.recordReview(id: action.id, decision: approved ? .approved : .notApproved)
                if approved, !self.validateActiveGroundedGuide(target: executor.observedTarget, action: action) {
                    return false
                }
                if approved, !manipulationPointer, executor.generalConsent?() == true, !Task.isCancelled {
                    self.showAgentCursor(for: action)
                }
                return approved
            }
        } else if !executor.generalActions, action.kind == "move_window", action.args.position == "undo",
                  !external, lesson == nil, lessonResume == nil, let gate, let revision, let grant,
                  let conversation, let target = boundTarget {
            // Limited Drive and Background can review this one inverse without
            // enabling general input. A bound Undo button needs no second prompt.
            let mode = activeMode
            let detector = takeoverDetector
            executor.confirmAction = { [weak self, weak executor] request, valid in
                guard let self, let executor else { return false }
                @MainActor func current() -> Bool {
                    self.connection === conn && self.executor === executor && self.authority === gate &&
                        gate.activeRevision == revision && self.generation == actionGeneration &&
                        self.grant == grant && self.currentTurn === conversation && self.taskStarted &&
                        !self.external && self.activeMode == mode && self.takeoverDetector === detector &&
                        (mode == .background || (mode == .drive && detector != nil && self.preferences.effective.driveConsent)) &&
                        !self.preferences.unreadable && self.preferences.effective.confirmations &&
                        self.actionScopeIsCurrent(actionScope) && self.boundTarget == target &&
                        self.targetIsCurrent && valid()
                }
                guard current() else { return false }
                self.agentCursor.dismiss(.hidden)
                let line = "Review the window move before restoring it."
                self.pendingApproval = line
                self.statusLine = line
                self.companion.transition(to: .confirming, text: line)
                defer { if self.connection === conn { self.pendingApproval = nil } }
                let approved = await self.reviewPanel.confirmAction(request, requiresRest: mode == .drive,
                    pointer: { window in detector.map { self.approvalPointer($0, window: window) } },
                    current: { current() }) && current()
                conversation.recordReview(id: action.id, decision: approved ? .approved : .notApproved)
                return approved
            }
        }
        let actionTarget = executor.observedTarget
        let sensitiveBeforeAction = executor.hasSensitiveContent
        let learningScope = allowHints && localGoal && AppOperationHint(rawValue: action.kind) != nil
            ? hintScope(for: actionTarget, executor: executor) : nil
        executor.actionPace = paceForTarget(actionTarget)
        let previousWrite = authority?.lastWriteTimestamp
        pipWatch.beforeCommand(action.kind, destination: executor.observedTarget)
        let result: DesktopResult
        if superseded {
            // No input ran. The replacement observation below must start after
            // this rejected plan, with both a new picture and a new AX read.
            if let actionProbe {
                windowStream?.retireSupersededPlan(actionProbe)
            } else if let recovery, let stream = windowStream, recovery.matches(stream) {
                stream.retirePendingComparison(sequence: recovery.sequence)
            }
            latestSelectedLocalFrame = nil
            result = .pictureChanged
        } else {
            if action.kind != "inspect", action.kind != "verify",
               !validateActiveGroundedGuide(target: executor.observedTarget, action: action) {
                return
            }
            if !manipulationPointer {
                showAgentCursorBeforeExecute(for: action, reviewGestureInstalled: executor.reviewGesture != nil)
            }
            if action.kind == "canvas", let gate, let revision, let target = boundTarget {
                executor.strokePanelID = { [weak self] in self?.agentCursor.passiveWindowID }
                executor.strokePoint = strokePointer(for: gate, revision: revision, target: target)
            }
            let watch = observeAction(action, on: conn, executor: executor, probe: actionProbe,
                                      previousWrite: previousWrite)
            defer { watch?.stop() }
            result = await executor.execute(action, sessionID: sid, mode: activeMode, grant: grant,
                                            localRequest: request)
        }
        guard connection === conn, generation == actionGeneration, currentTurn === conversation,
              authority === gate else { return }
        if action.kind == "canvas", agentCursor.currentState == .moving {
            agentCursor.dismiss(.hidden)
        }
        if action.kind == "new_document", result.verified, let transfer {
            recordCreatedDocument(executor.targetAfter(action, result: result)?.window, for: transfer)
        }
        if action.kind == "type" { transfer?.settle(result) }
        edit?.advance(result)
        let historyKind = TaskFollowUp.recordedKind(
            for: action, goal: localGoal && activeEntryID == conversation?.entryID ? activeRequest : nil,
            verified: result.ok && result.verified && !result.partialChange && actionTarget?.bundle == "com.apple.mail")
        conversation?.record(id: action.id, kind: historyKind, result: result)
        guard correctionPhase == .idle else { return }
        dismissAgentCursorIfNotSent(result)
        let completed = Date().timeIntervalSince1970
        let lastWrite = gate?.lastWriteTimestamp
        let cutoff = lastWrite == previousWrite ? completed : (lastWrite ?? completed)
        if localGoal && handoffRunID == runID && generation == actionGeneration {
            if canKeepHandoffProgress { recordExecutedAction(action, result: result) }
            if !result.verified, declinedDraft == nil || !result.isCleanUnsentResult {
                noteTextEditFailure(result.newDocumentFailureCode ?? "dispatch." + Self.editStage(action.kind))
            }
        }
        func reconcile() async {
            guard connection === conn, !Task.isCancelled, isLiveStreaming, let gate = authority,
                  let edit = executor.interruptedEdit else { return }
            guard let receipt = edit.receipt(command: action.id, session: sid, authority: gate) else {
                emergencyStop(reason: "Interrupted edit could not be verified", interrupted: true)
                return
            }
            interruptedEdit = edit
            mediaGeneration &+= 1
            observationWatch?.cancel()
            isLiveStreaming = false
            micEnabled = false
            inputMonitor.stop()
            audio.stop()
            endSharing()
            voiceWatch?.cancel()
            voiceWatch = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard self?.interruptedEdit === edit else { return }
                self?.emergencyStop(reason: "Edit confirmation timed out", interrupted: true)
            }
            do { try await conn.sendInterruptedEdit(receipt, session: sid) }
            catch { if connection === conn { emergencyStop(reason: "Could not deliver edit evidence") } }
        }
        guard connection === conn, generation == actionGeneration, currentTurn === conversation,
              authority === gate, revision != nil, gate?.activeRevision == revision,
              !Task.isCancelled else { return await reconcile() }
        if let learningScope, learningScope == hintScope(for: actionTarget, executor: executor) {
            appExperience.hints.record(action.kind, result: result, in: learningScope)
        }
        if localGoal, !external, !conversations.isPrivate, !executor.hasSensitiveContent,
           let actionTarget, actionTarget == boundTarget, executor.observedTarget == actionTarget {
            if !sensitiveBeforeAction, activeMode == .drive, !liveEnabled {
                appNotes.preferenceLearning.observe(action, result: result, target: actionTarget, turn: conversation)
            }
            if backgroundSchedule.running {
                backgroundSchedule.record(result, for: action.id, in: actionTarget)
            }
            if result.ok, result.verified, !result.partialChange, result.dispatchCertainty == .observedEffect {
                appExperience.verified(action.kind, in: actionTarget)
            }
        }
        responseTiming.acted(kind: action.kind, verified: result.verified)
        recordPairedObservationStep(kind: action.kind, verified: result.verified,
                                    certainty: result.dispatchCertainty)
        if action.kind == "lesson_press", !result.verified {
            return emergencyStop(reason: "I couldn’t confirm the effect in the original window. Check it before continuing.")
        }
        if action.kind == "new_document", result.dispatchCertainty == .possiblySent {
            // The candidate never became an authorized observation. Keep the
            // unresolved creation evidence and fence the turn without AX upload.
            return emergencyStop(reason: result.message, interrupted: true)
        }
        do {
            if let independentApp {
                // An app transition does not transfer the source window's sharing grant.
                endSharing()
                executor.revokeCaptureScope()
                boundTarget = nil
                if result.verified, foreground()?.bundle == independentApp {
                    try await conn.sendAXElements([], activeApp: independentApp, after: action.id,
                                                  screenAuthorized: false, windowShared: false)
                } else if result.dispatchCertainty != .notSent {
                    return handOffUnverifiedWindow(after: action.id)
                }
                guard connection === conn, generation == actionGeneration, currentTurn === conversation,
                      authority === gate, gate?.activeRevision == revision, !Task.isCancelled else { return }
                try await conn.sendActionResult(id: action.id, result: result)
                return
            }
            let openHandoff = result.ok && ["open_url", "open_folder"].contains(action.kind)
            let target = executor.targetAfter(action, result: result)
            let crossDragHandoff = result.verified && action.kind == "cross_drag" && foreground() != target
            if openHandoff || crossDragHandoff {
                try await conn.sendActionResult(id: action.id, result: result)
                return
            }
            if stageMotionRefusal(action, result: result, session: sid) {
                try await conn.sendActionResult(id: action.id, result: result)
                return
            }
            let displayFocus = result.verified && action.kind == "display_focus"
            let canCapture = action.kind != "inspect" && result.ok && (!displayFocus || target == windowStream?.target)
            let lookAgain = refreshPicture || (hadPicture && result.canLookAgain && !executor.captureHeld)
            if let comparison, let declinedReview, let conversation {
                if canCapture || lookAgain || recovery != nil { comparison.invalidate() }
                executor.settleDraftDecline(comparison, review: declinedReview, turn: conversation.entryID,
                                            action: action, result: result)
            }
            try await observeTarget(on: conn, target: target,
                                    allowWindowChange: result.verified && (action.kind == "minimize" || displayFocus),
                                    after: action.id, actionSession: sid, capture: canCapture || lookAgain, frameSince: cutoff,
                                    recovering: recovery, declinedDraft: declinedReview == nil ? nil : comparison)
            guard connection === conn, generation == actionGeneration, currentTurn === conversation,
                  authority === gate, gate?.activeRevision == revision,
                  !Task.isCancelled else { return await reconcile() }
            if action.kind == "new_document", result.verified, boundTarget == nil {
                noteTextEditFailure("new_document.post_action_binding")
                return emergencyStop(reason: "New TextEdit document lost its original binding", interrupted: true)
            }
            if action.kind == "new_document", result.verified, let entry = conversation?.entryID {
                editReviews.document.created(entry: entry, verified: executor.editDestination)
            }
            if action.kind == "move_window", action.args.position == "undo",
               executor.awaitingWindowRestore, let expected = self.grant {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(30))
                    self?.expireWindowRestore(expected)
                }
            }
            if let provider = connectedProviders.first {
                let choices = taskSharing
                let local = localPlannerConnected
                let created = executor.issueReference(action, result: result) { [weak self] in
                    guard let self, self.connectedProviders.first == provider, self.taskSharing == choices,
                          self.localPlannerConnected == local else { return false }
                    if local { return Preferences.PlannerRoutes.local(provider) }
                    guard let company = SharingCompany(providerSpec: provider) else { return false }
                    return choices.allows(.text, company)
                }
                if let created { try? await conn.sendCreation(created) }
            }
            try await conn.sendActionResult(id: action.id, result: result, declinedDraft: declinedDraft)
            guard connection === conn, generation == actionGeneration, currentTurn === conversation,
                  authority === gate, gate?.activeRevision == revision,
                  correctionPhase == .idle, !Task.isCancelled else { return }
            if !executor.hasSensitiveContent, !executor.captureHeld,
               actionTarget == boundTarget, boundTarget?.window != nil, targetIsCurrent {
                recordDeliveredAnswerObservation(result, for: action)
            }
            startContinuousVision(on: conn)
            visionPump?.noteActionCompleted()
            if ["reviewed_click", "reviewed_drag", "cross_drag", "visual_act", "canvas"].contains(action.kind),
               result.dispatchCertainty == .possiblySent, connection === conn {
                let detail = result.message.trimmingCharacters(in: .whitespacesAndNewlines)
                let reason = detail.isEmpty ? "Visual effect uncertain. Check the window before continuing." : detail
                emergencyStop(reason: reason)
            }
        } catch {
            guard correctionPhase == .idle else { return }
            if error is CancellationError, authority?.isActive == false, executor.interruptedEdit != nil {
                await reconcile()
            } else if connection === conn, currentTurn === conversation {
                noteTextEditFailure("dispatch.verification_delivery")
                emergencyStop(reason: "Could not deliver verification")
            }
        }
    }

    /// Pip needs the keyboard for one step. Tell the user, then wait for them to
    /// pause. It never brings an app forward while they are typing or clicking.
    func takeTurn(_ step: FrontStep, detector: HumanTakeoverDetector, within limit: Duration = .seconds(10),
                  allowed: @MainActor () -> Bool) async -> Bool {
        defer { taskView.notice = nil }
        let deadline = ContinuousClock.now + limit
        while !Task.isCancelled, .now < deadline, allowed() {
            if detector.claimInput(quietMs: step.quietMs) { return allowed() }
            if (step.opening || !step.inFront()), taskView.notice == nil {
                taskView.notice = step.notice
                statusLine = step.notice
                companion.transition(to: .acting, text: step.notice)
            }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        return false
    }

    /// Restores the last silent plain-text replacement in TextEdit if the
    /// document still matches what Pip wrote; otherwise copies the old text.
    func restoreLastTextEdit() -> TextEditRestoreStore.Outcome {
        guard let outcome = executor?.textEditRestore.restore() else {
            return .unavailable("There is nothing to restore.")
        }
        switch outcome {
        case .restored(let message):
            statusLine = message
        case .changedCopyOffered(let oldText):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(oldText, forType: .string)
            statusLine = "The document changed since Pip edited it. The previous text was copied to your clipboard."
        case .unavailable(let message):
            statusLine = message
        }
        return outcome
    }

    private static func editStage(_ kind: String) -> String {
        switch kind {
        case "open": "activate"
        case "new_document": "new_document"
        case "type", "ax_set": "insert"
        default: "unexpected_action"
        }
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
        guard !handoffUsesAppNotes else { return }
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

/// The socket may deliver a reply after this command or even this task has ended.
@MainActor private final class ActionVisionWatch {
    var task: Task<Void, Never>?
    var sequence: UInt32?
    var pause: ((String, UInt32) -> Void)?

    func stop() {
        sequence = nil
        pause = nil
        task?.cancel()
    }
}
