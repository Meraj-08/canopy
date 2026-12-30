import AppKit
import Combine
import CryptoKit
import CanopyBrainClient
import CanopyOverlay
import CanopySpeech
import Foundation
import os
import SwiftUI

/// One approval only. Dismissal cancels the waiter before another card can reuse the panel.
@MainActor
final class ApprovalPointer: ApprovalWait {
    private let detector: HumanTakeoverDetector
    private let id: UUID
    private let showWait: @MainActor () -> Void
    private(set) var waiter: Task<Void, Never>?
    private var closed = false

    init(detector: HumanTakeoverDetector, window: Int?, overlay: UInt32?, outline: UInt32? = nil,
         showWait: @escaping @MainActor () -> Void) {
        self.detector = detector
        self.id = detector.openReview(window: window, overlay: overlay, outline: outline)
        self.showWait = showWait
    }

    var waiting: Bool { waiter != nil }

    func cancel() {
        guard !closed else { return }
        closed = true
        waiter?.cancel()
        detector.cancelReview(id)
    }

    func allow(deadline: ContinuousClock.Instant, reply: @escaping @MainActor (Bool) -> Void) {
        guard !closed, !waiting else { return }
        guard .now < deadline, detector.beginSettling(for: id) else {
            cancel()
            reply(false)
            return
        }
        showWait()
        waiter = Task { [weak self, detector, id] in
            let ready = await detector.waitForRest(id, deadline: deadline)
            guard let self, !self.closed, !Task.isCancelled else { return }
            self.closed = true
            detector.cancelReview(id)
            reply(ready && .now < deadline)
        }
    }
}

extension LiveSessionController {
    func approvalPointer(_ detector: HumanTakeoverDetector, window: Int?) -> ApprovalPointer {
        ApprovalPointer(detector: detector, window: window, overlay: overlayController.passiveWindowID,
                        outline: reviewPanel.outlineID) { [weak self] in
            let line = "Pip starts when your mouse is still. Click or press a key to stop."
            self?.pendingApproval = line
            self?.statusLine = line
            self?.companion.transition(to: .confirming, text: line)
        }
    }

    func presentReview(_ review: EditReview) {
        guard let executor, let conn = connection, let gate = authority, let turn = gate.activeRevision else { return }
        guard checkEditDestination(executor) else { return }
        let detector = takeoverDetector
        guard activeMode != .drive || detector?.isMonitoring == true else {
            return emergencyStop(reason: "Pip stopped because it could no longer notice your own clicks and keys.")
        }
        let ticket = EditReviewAdmission.Ticket(reviewID: review.reviewID, taskID: review.taskID,
            generation: generation, revision: turn, deadline: .now + .seconds(30))
        guard editReviews.offer(ticket) else { return }
        let conversation = currentTurn
        overlayController.clearGuidance()
        conversation?.pending(id: review.command.id, review: true)
        var editCurrent: (() -> Bool)?
        let reply: @MainActor (Bool) -> Void = { [weak self] approved in
            guard let self, self.connection === conn, self.currentTurn === conversation, self.taskStarted,
                  let decision = self.editReviews.resolve(ticket, allow: approved, generation: self.generation,
                                                         revision: gate.activeRevision) else { return }
            self.pendingApproval = nil
            // emergencyStop finishes the pending step, so save the consumed decision first.
            let recordRejection = {
                decision.record(in: conversation, commandID: review.command.id, revalidated: false)
            }
            guard self.backgroundStepIsCurrent(self.boundTarget) else {
                recordRejection()
                return self.emergencyStop(reason: "The queued document changed during review.")
            }
            if approved && !self.checkEditDestination(executor, beforeStop: recordRejection) { return }
            let enabled = self.preferences.effective.confirmations
            let safe = self.windowStream?.consentIsCurrent ?? true
            let driveAllowed = self.activeMode != .drive || self.preferences.effective.driveConsent
            let fresh = decision == .approve && enabled && safe && driveAllowed && editCurrent?() != false
                ? executor.approveReview(review, mode: self.activeMode) : nil
            decision.record(in: conversation, commandID: review.command.id, revalidated: fresh != nil)
            if fresh == nil {
                executor.clearReview()
                switch decision {
                case .approve: self.noteTextEditFailure("review.revalidation")
                case .decline: self.noteTextEditFailure("review.declined")
                case .expired: self.noteTextEditFailure("review.expired")
                }
                conversation?.record(id: review.command.id, kind: "edit",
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
                    if self.connection === conn, self.currentTurn === conversation,
                       self.correctionPhase == .idle {
                        self.emergencyStop(reason: "Could not send edit decision")
                    }
                }
            }
        }
        guard let destination = executor.editDestination?.name,
              executor.beginReview(review, mode: activeMode, deadline: ticket.deadline) else {
            noteTextEditFailure("review.editor_binding")
            reply(false)
            return
        }
        guard gate.activeRevision == turn else {
            editReviews.invalidate()
            executor.clearReview()
            return
        }
        if let target = boundTarget, let step = backgroundSchedule.waitableStep(for: review, in: target),
           let literal = step.literal, let grant,
           executor.canWaitForEdit(review, literal: literal, target: target) {
            editCurrent = { [weak self] in
                guard let self, self.connection === conn, self.currentTurn === conversation,
                      self.taskStarted, self.generation == ticket.generation, self.executor === executor,
                      self.authority === gate, self.grant == grant, gate.activeRevision == turn,
                      !gate.hasUnresolvedWrite, self.boundTarget == target, self.backgroundStepIsCurrent(target),
                      self.backgroundSchedule.waitableStep(for: review, in: target)?.id == step.id,
                      !self.preferences.unreadable, self.preferences.effective.confirmations,
                      self.windowStream?.consentIsCurrent != false else { return false }
                return executor.canWaitForEdit(review, literal: literal, target: target)
            }
        }
        // The review already holds the server. Do not send observation.held.
        frameProbe = nil
        observationGeneration &+= 1
        windowStream?.pause()
        statusLine = "Waiting for your review"
        pendingApproval = statusLine
        companion.transition(to: .confirming, text: statusLine)
        isRunning = true
        reviewPanel.present(review, document: destination, deadline: ticket.deadline, editCurrent: editCurrent, pointer: { window in
            detector.map { self.approvalPointer($0, window: window) }
        }, reply: reply)
    }
}
