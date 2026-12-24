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
}
