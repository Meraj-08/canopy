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
    func presentReview(_ review: EditReview) {
        guard let executor, let conn = connection, let gate = authority, let turn = gate.activeRevision else { return }
        let ticket = EditReviewAdmission.Ticket(reviewID: review.reviewID, taskID: review.taskID,
            generation: generation, revision: turn, deadline: .now + .seconds(30))
        guard editReviews.offer(ticket) else { return }
        let conversation = currentTurn
        overlayController.clearGuidance()
        conversation?.pending(id: review.command.id, review: true)
        let reply: @MainActor (Bool) -> Void = { [weak self, weak detector = takeoverDetector] approved in
            guard let self, self.connection === conn, self.currentTurn === conversation, self.taskStarted,
                  let decision = self.editReviews.resolve(ticket, allow: approved, generation: self.generation,
                                                         revision: gate.activeRevision) else { return }
            detector?.setReviewWindow(nil)
            self.pendingApproval = nil
            let enabled = self.defaults.object(forKey: "canopy.confirmations") as? Bool ?? true
            let safe = self.windowStream?.consentIsCurrent ?? true
            let driveAllowed = self.activeMode != .drive || self.defaults.bool(forKey: "canopy.driveConsent")
            let fresh = decision == .approve && enabled && safe && driveAllowed
                ? executor.approveReview(review, mode: self.activeMode) : nil
            if fresh == nil {
                executor.clearReview()
                switch decision {
                case .approve: self.noteTextEditFailure("review.revalidation")
                case .decline: self.noteTextEditFailure("review.declined")
                case .expired: self.noteTextEditFailure("review.expired")
                }
                conversation?.record(id: review.command.id, kind: "Edit declined or target changed",
                                     verified: false, certainty: .notSent)
            }
            let binding = executor.currentCaptureBinding
            self.statusLine = fresh == nil ? "Edit declined or target changed" : "Verifying reviewed edit…"
            Task {
                guard gate.activeRevision == turn, self.generation == ticket.generation,
                      self.currentTurn === conversation, self.connection === conn, self.taskStarted else { return }
                do {
                    try await conn.replyToReview(review, approval: fresh, binding: fresh == nil ? nil : binding,
                                                 revision: turn, deadline: ticket.deadline)
                } catch {
                    if self.connection === conn, self.currentTurn === conversation {
                        self.emergencyStop(reason: "Could not send edit decision")
                    }
                }
            }
        }
        guard executor.beginReview(review, mode: activeMode, deadline: ticket.deadline) else {
            noteTextEditFailure("review.editor_binding")
            reply(false)
            return
        }
        guard gate.activeRevision == turn else {
            editReviews.invalidate()
            executor.clearReview()
            return
        }
        // The review already holds the server. Do not send observation.held.
        frameProbe = nil
        observationGeneration &+= 1
        windowStream?.pause()
        statusLine = "Waiting for your review"
        pendingApproval = statusLine
        companion.transition(to: .confirming, text: statusLine)
        isRunning = true
        reviewPanel.present(review, deadline: ticket.deadline, reply: reply)
        takeoverDetector?.setReviewWindow(reviewPanel.windowNumber)
    }

    func executeServerAction(_ action: DesktopAction) async {
        pendingAppChoice = nil
        guard let executor, let conn = connection, let sid = await conn.sessionID,
              connection === conn, !Task.isCancelled else { return }
        overlayController.clearGuidance()
        companion.transition(to: .acting, text: action.kind)
        overlayController.update(annotations: annotationStore.items, companion: companion)
        if activeMode == .drive && !defaults.bool(forKey: "canopy.driveConsent") {
            emergencyStop(reason: "Drive consent withdrawn")
            return
        }
        if action.id.hasPrefix("review-"), ["type", "ax_set"].contains(action.kind),
           defaults.object(forKey: "canopy.confirmations") as? Bool == false {
            noteTextEditFailure("review.confirmations_revoked")
            emergencyStop(reason: "Edit confirmations withdrawn")
            return
        }
        let runID = handoffRunID
        let conversation = currentTurn
        let actionGeneration = generation
        let gate = authority
        let revision = gate?.activeRevision
        pendingApproval = nil
        conversation?.pending(id: action.id, review: false)
        let localGoal = !external && !lastGoalText.isEmpty
        guard validateVisualPlan() else { return }
        if let frameProbe, action.permit?.frameSeq != Int(frameProbe.sequence) {
            emergencyStop(reason: "Action does not match the shared frame", interrupted: true)
            return
        }
        if action.kind == "lesson_press" || lesson != nil {
            guard activeMode == .drive, driveLessonEnabled, grant != nil,
                  let sample = lesson?.sample, lessonTargetCurrent(sample),
                  lesson?.consume(action) == true, executor.approveLessonPress(action) else {
                return emergencyStop(reason: "Missing or stale lesson approval")
            }
        }
        nativeActionPending = true
        defer {
            nativeActionPending = false
            executor.interruptedEdit = nil
        }
        frameProbe = nil
        if ["move_window", "maximize"].contains(action.kind) { windowStream?.prepareForPlacement() }
        if ["reviewed_click", "reviewed_drag"].contains(action.kind) {
            guard let detector = takeoverDetector, let gate = authority, activeMode == .drive,
                  !external, screenCaptureEnabled, detector.isMonitoring else {
                return emergencyStop(reason: "Visual review requires local Drive and screen sharing")
            }
            executor.passiveOverlayID = { [weak self] in self?.overlayController.passiveWindowID }
            executor.gestureConsent = { [weak self] in
                guard let self else { return false }
                return self.connection === conn && self.authority === gate && gate.isActive &&
                    self.screenCaptureEnabled && self.activeMode == .drive &&
                    self.defaults.bool(forKey: "canopy.driveConsent") && detector.isArmed && detector.isMonitoring
            }
            executor.reviewGesture = { [weak self, weak executor] preview in
                guard let self, let executor else { return false }
                self.pendingApproval = "Review the marked target"
                self.companion.transition(to: .confirming, text: "Review the marked target")
                defer { if self.connection === conn { self.pendingApproval = nil } }
                return await self.reviewPanel.confirmGesture(preview, detector: detector) {
                    executor.gestureConsent?() == true
                }
            }
        }
        if defaults.object(forKey: "canopy.confirmations") as? Bool != false {
            let detector = takeoverDetector
            executor.confirmAction = { [weak self] request, stillValid in
                guard let self, self.connection === conn else { return false }
                self.pendingApproval = "Waiting for your approval"
                self.companion.transition(to: .confirming, text: "Waiting for your approval")
                defer { if self.connection === conn { self.pendingApproval = nil } }
                return await self.reviewPanel.confirmAction(request, detector: detector) { [weak self] in
                    guard let self else { return false }
                    return self.connection === conn && self.authority === gate && gate?.isActive == true && stillValid() &&
                        self.defaults.object(forKey: "canopy.confirmations") as? Bool != false &&
                        (self.activeMode != .drive || self.defaults.bool(forKey: "canopy.driveConsent"))
                }
            }
        }
        defer {
            executor.confirmAction = nil
            executor.reviewGesture = nil
            executor.passiveOverlayID = nil
            executor.gestureConsent = nil
        }
        let previousWrite = authority?.lastWriteTimestamp
        pipWatch.beforeCommand(action.kind, destination: executor.observedTarget)
        let result = await executor.execute(action, sessionID: sid, mode: activeMode, grant: grant)
        let completed = Date().timeIntervalSince1970
        let lastWrite = gate?.lastWriteTimestamp
        let cutoff = lastWrite == previousWrite ? completed : (lastWrite ?? completed)
        conversation?.record(id: action.id, kind: action.kind, verified: result.verified, certainty: result.dispatchCertainty)
        if localGoal && handoffRunID == runID && generation == actionGeneration {
            recordExecutedAction(action, result: result)
            if !result.verified {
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
        if action.kind == "lesson_press", !result.verified {
            return emergencyStop(reason: "I couldn’t confirm the effect in the original window. Check it before continuing.")
        }
        if action.kind == "new_document", result.dispatchCertainty == .possiblySent {
            // The candidate never became an authorized observation. Keep the
            // unresolved creation evidence and fence the turn without AX upload.
            return emergencyStop(reason: result.message, interrupted: true)
        }
        do {
            try await observeTarget(on: conn, target: executor.targetAfter(action, result: result),
                                    allowWindowChange: result.verified && action.kind == "minimize" ||
                                        result.dispatchCertainty == .dispatched && result.changeObserved,
                                    after: action.id, capture: action.kind != "inspect" && result.ok, frameSince: cutoff)
            guard connection === conn, generation == actionGeneration, currentTurn === conversation,
                  authority === gate, gate?.activeRevision == revision,
                  !Task.isCancelled else { return await reconcile() }
            if action.kind == "new_document", result.verified, boundTarget == nil {
                noteTextEditFailure("new_document.post_action_binding")
                return emergencyStop(reason: "New TextEdit document lost its original binding", interrupted: true)
            }
            let outbound = BrainConnection.prepareActionResult(result) { choice in
                receiveAppChoice(choice, from: conn)
            }
            try await conn.sendActionResult(id: action.id, result: outbound)
            if ["reviewed_click", "reviewed_drag"].contains(action.kind),
               result.dispatchCertainty == .possiblySent, connection === conn {
                emergencyStop(reason: "Visual effect uncertain. Check the window before continuing.", interrupted: true)
            }
        } catch {
            if error is CancellationError, authority?.isActive == false, executor.interruptedEdit != nil {
                await reconcile()
            } else if connection === conn, currentTurn === conversation {
                noteTextEditFailure("dispatch.verification_delivery")
                emergencyStop(reason: "Could not deliver verification")
            }
        }
    }

    private static func editStage(_ kind: String) -> String {
        switch kind {
        case "open": "activate"
        case "new_document": "new_document"
        case "type", "ax_set": "insert"
        default: "unexpected_action"
        }
    }
}
