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
    private func recordBudget(_ report: BudgetReport) -> Bool {
        guard report.spentUSD.isFinite, report.remainingUSD.isFinite, report.maxUSD.isFinite,
              report.spentUSD >= 0, report.remainingUSD >= 0, report.remainingUSD <= report.maxUSD else {
            emergencyStop(reason: "Pip couldn’t confirm the cost.", interrupted: true)
            return false
        }
        unreportedReservationGeneration = nil
        spentUSD = previousSpendUSD + report.spentUSD
        committedUSD = previousSpendUSD + max(report.spentUSD, report.maxUSD - report.remainingUSD)
        maxUSD = min(preferences.effective.maxSpendUSD, previousSpendUSD + connectionOffsetUSD + report.maxUSD)
        return true
    }

    private func stopAtSpendingLimit() {
        emergencyStop(reason: "You reached your spending limit.")
        taskView.blocker = .spendingLimit(Decimal(maxUSD))
    }

    func handleServerEvent(_ incoming: BrainServerEvent) async {
        // A duplicate terminal or a conflicting task retires the comparison.
        switch incoming {
        case .budgetUpdate: break
        default: pendingDraftCorrection = nil
        }
        if listeningWhileTakenOver {
            switch incoming {
            case .spokenTaskStop, .spokenMicOff, .voiceReady, .takeoverReady, .sessionCreated,
                 .plannerModelActive, .budgetUpdate, .privacyRedacted: break
            case .takeoverControl(let recording, let control, let packets):
                return receiveTakeoverControl(recording, control: control, packets: packets)
            case .liveTranscript: return
            case .voiceFeedback:
                return presentVoiceFeedback(takeoverInstructions)
            default:
                // Never grant a review, observation or action on this controls-only socket.
                return setMicrophoneEnabled(false)
            }
        }
        // At the cap, settle first and allow only the matching terminal result
        // through normal interruption and verification checks before teardown.
        let event: BrainServerEvent
        let atLimit: Bool
        if case .terminalBudget(let report, let result) = incoming {
            let expected = unreportedReservationGeneration == generation
            guard recordBudget(report) else { return }
            guard expected, isRunning, taskStarted, micEnabled, report.remainingUSD == 0,
                  case .taskUpdated = result.lifecycleEvent else { return stopAtSpendingLimit() }
            event = result
            atLimit = true
        } else {
            event = incoming
            atLimit = false
        }
        defer {
            // A privacy or interruption check may already have retired this connection.
            if atLimit, connection != nil { stopAtSpendingLimit() }
        }

        if localPlannerConnected {
            guard !stopIfLocalPlannerWithdrawn() else { return }
            if case .budgetReservation = event {
                return emergencyStop(reason: "Local planning can’t authorize a paid request.")
            }
            if case .plannerModelActive(let model) = event, !connectedProviders.contains(model.providerSpec) {
                return emergencyStop(reason: "The active model changed unexpectedly.")
            }
        }
        // The helper waits for this acknowledgement before sending any paid prompt.
        // Record first, so even a Stop during the send retains the full liability.
        if case .budgetReservation(let id, let amount) = event {
            guard !stopIfBrainHasWithdrawnSharing() else { return }
            guard let amount, amount.isFinite, amount > 0,
                  previousSpendUSD + amount + outsideTaskUSD <= min(maxUSD, preferences.effective.maxSpendUSD) else {
                let message = "Pip couldn’t confirm the cost. No new paid request was sent."
                emergencyStop(reason: message, interrupted: true)
                taskView.blocker = .chargesUnclear(canAccept: false)
                return
            }
            committedUSD = max(spentUSD, previousSpendUSD + amount)
            unreportedReservationGeneration = generation
            guard let conn = connection else { return }
            do { try await conn.acknowledgeReservation(id) }
            catch {
                if connection === conn { emergencyStop(reason: "Pip couldn’t confirm the cost.", interrupted: true) }
            }
            return
        }
        switch event {
        case .spokenMicOff: return setMicrophoneEnabled(false)
        case .spokenTaskStop: return stopTask(stopTiming: .init(inputMs: nil))
        case .assistantPartial(let partial): return receiveStreamingReply(partial)
        case .liveReply(let reply): return receiveLiveReply(reply)
        case .liveView(let report): return noteLiveView(report)
        case .taskPausing:
            executor?.dropTaskReference()
            clearStreamingReply()
            preliminarySpeech.cancel(reason: "task_pausing")
            responseTiming.finishSpeechUtterance()
            if let conn = connection { beginLiveCorrection(on: conn) }
            return
        case .taskPaused(let resumeID, let uncertain):
            preliminarySpeech.reset()
            completeLiveCorrectionPause(resumeID: resumeID, uncertain: uncertain)
            return
        case .liveCorrection(let text, let packets):
            preliminarySpeech.cancel(reason: "live_correction")
            responseTiming.finishSpeechUtterance()
            guard isLiveStreaming, correctionPhase == .parked, !correctionFromText,
                  SpokenInterrupt.addressedText(text) != nil || SpokenInterrupt.matches(text) else { return }
            if handleParkedParagraphSpeech(text, packets: packets) { return }
            let command = LiveCorrectionCommand(text, recognizesCorrection: Self.isMidTaskCorrection)
            guard command == .stop || localVoicePause.accepts(packets, resume: command == .resume) else { return }
            if handleLiveCorrection(text, mode: activeMode, spoken: true) == .unrecognized, pausedTask != nil {
                statusLine = "Paused. Say Resume or say what to change, starting with Actually or Instead."
            }
            return
        default: break
        }
        if correctionPhase != .idle {
            switch event {
            // The reader fences writes before this ordered consumer catches
            // up. Keep earlier progress, but never switch tasks during drain.
            case .taskProgress(let id, _) where correctionPhase == .draining &&
                (progressID == nil || progressID == id): break
            case .voiceFeedback, .liveTranscript:
                // Empty/noisy finals and stale previews cannot replace the
                // checkpoint offer (or an uncertain-write warning).
                preliminarySpeech.reset()
                responseTiming.finishSpeechUtterance()
                return
            case .voiceStopped, .liveState, .voiceUnavailable, .disconnected, .budgetUpdate, .privacyRedacted: break
            default: return
            }
        }
        // Bind an accepted picture before the next event, which may be an action based on it.
        // The correction filter runs first, so a paused task never binds one.
        if case .visionFrame(let seq, let accepted, let reason) = event {
            if accepted, streamingReply != nil { clearStreamingReply() }
            visionPump?.receive(seq: seq, accepted: accepted, reason: reason)
            return
        }
        // Only a fresh, scoped read may follow an interrupted edit. The writer
        // remains permanently revoked, even after a matching receipt.
        if let edit = interruptedEdit {
            switch event.lifecycleEvent {
            case .taskUpdated("stopped", _), .voiceStopped, .liveState("stopped"), .voiceObservation:
                // Stop and a replacement query can already be buffered. No new
                // voice turn or AX upload is needed to finish this handoff.
                return
            case .editReadbackAcknowledged(let echo):
                guard let conn = connection, let session = await conn.sessionID,
                      connection === conn, interruptedEdit === edit,
                      let command = edit.confirm(echo, session: session) else {
                    if interruptedEdit === edit { emergencyStop(reason: "Could not confirm interrupted edit") }
                    return
                }
                currentTurn?.confirmInterruptedEdit(command)
                emergencyStop(reason: "Voice stopped. The previous edit was verified. No new action was sent.",
                              interrupted: true)
            case .error, .disconnected, .liveState, .voiceUnavailable, .observationHeld:
                emergencyStop(reason: "Voice stopped", transportLost: event == .disconnected)
            default: break
            }
            return
        }
        if lesson != nil || lessonResume != nil {
            switch event {
            case .lesson, .sessionCreated, .plannerModelActive, .budgetUpdate, .privacyRedacted, .disconnected, .observationHeld,
                 .voiceStopped, .liveState, .voiceUnavailable: break
            case .execute(let command) where command.kind == "lesson_press" && lesson?.phase == .ready: break
            case .statusUpdate, .assistantText, .drawAnnotation, .drawElement, .drawInk, .voiceOut, .voiceFeedback, .voiceDraftOffer, .liveTranscript: return
            default:
                return emergencyStop(reason: "Lesson interrupted. Check the target.")
            }
        }
        switch event.lifecycleEvent {
        case .lesson(let event):
            await handleLesson(event)
        case .editReadbackAcknowledged: return // No interrupted edit is pending.
        case .sessionCreated(let sid):
            statusLine = "Connected (\(sid.prefix(8)))"

        case .plannerModelSwitch:
            // Legacy acknowledgements have no authority over saved choices.
            return

        case .plannerModelActive(let model):
            if paragraph != nil || paragraphEdit != nil {
                return emergencyStop(reason: "The model changed. Select the paragraph again.")
            }
            guard connectedProviders.contains(model.providerSpec) else {
                return emergencyStop(reason: "The active model changed unexpectedly.")
            }
            plannerSwitch.confirmActive(model)
            recordActiveProvider(model.providerSpec)
            if let turnID = currentTurn?.entryID {
                productionE2EObserver?(.plannerActive(turnID: turnID, model: model))
            }

        case .actionPause, .strokeTranscript: return // Consumed by the socket reader during execution.
        case .visionFrame: return // Handled first, above.
        case .instantReply, .plannerResult, .taskBlocked, .windowRestoreVerified: return // Normalized by lifecycleEvent above.
        case .appNotesBypassed:
            guard isRunning, taskStarted else { return }
            markAppNotesBypassed()
        case .assistantPartial: return // Consumed above.
        case .assistantText(let text):
            clearStreamingReply()
            guard !stopIfNotesPreviewChanged() else { return }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            answerProvenance = AnswerProvenance()
            currentTurn?.receiveReply(text)
            let display = replyDisplayText(text, streaming: true)
            statusLine = display
            companion.displayReply(display, listening: isLiveStreaming)
            overlayController.update(annotations: annotationStore.items, companion: companion)

        case .statusUpdate(let msg):
            if !msg.isEmpty {
                statusLine = msg
                if isRunning, pendingApproval == nil,
                   companion.state != .guiding, companion.state != .confirming, companion.state != .acting {
                    companion.transition(to: .thinking, text: msg)
                }
                overlayController.update(annotations: annotationStore.items, companion: companion)
            }

        case .drawElement(let revision, let ref, let kind):
            guard taskStarted, activeMode == .guide, let shape = AnnotationKind(rawValue: kind),
                  guidanceObservationIsCurrent(), let frame = executor?.guidanceFrame(ref: ref),
                  let rect = overlayController.elementRect(frame, revision: revision) else { return }
            let marker = ScreenAnnotation(id: "element-\(ref)", kind: shape, rect: rect,
                                          elementRef: ref, targetRevision: revision)
            guard case .success = annotationStore.add(marker) else { return }
            companion.transition(to: .guiding, text: "Guiding")
            overlayController.update(annotations: annotationStore.items, companion: companion,
                                     replyEntry: currentTurn?.entryID, reference: rect)

        case .drawInk(let ink):
            guard taskStarted, activeMode == .guide, guidanceObservationIsCurrent(),
                  let frame = guidanceFrame(ink.ref),
                  let anchor = overlayController.elementRect(frame, revision: ink.revision) else { return }
            var note: String?
            if case .handwriting(let text) = ink.content { note = text }
            guard let area = overlayController.inkTextArea(beside: anchor, characters: note?.count ?? 1,
                                                           revision: ink.revision),
                  let strokes = ink.strokes(anchor: anchor, textArea: area) else { return }
            guard case .success = annotationStore.add(ScreenAnnotation(
                id: ink.id, kind: note == nil ? AnnotationKind(rawValue: ink.kind) ?? .pen : .pen,
                rect: note == nil ? anchor : area, label: note, colorName: ink.color,
                elementRef: ink.ref, targetRevision: ink.revision, strokes: strokes
            )) else { return }
            companion.transition(to: .guiding, text: note ?? "Guiding")
            overlayController.update(annotations: annotationStore.items, companion: companion,
                                     replyEntry: currentTurn?.entryID, reference: anchor)

        case .drawAnnotation(let revision, let id, let kind, let x, let y, let w, let h, let label):
            guard taskStarted, activeMode == .guide else { return }
            let unit = CGRect(x: x, y: y, width: w, height: h)
            guard guidanceObservationIsCurrent(),
                  let rect = overlayController.annotationRect(unit, revision: revision) else { return }
            let mappedKind = AnnotationKind(rawValue: kind.lowercased()) ?? .circle
            let ann = ScreenAnnotation(id: id, kind: mappedKind, rect: rect, label: label,
                                       targetRevision: revision)
            guard case .success = annotationStore.add(ann) else { return }
            annotationStore.pruneExpired(now: Date().timeIntervalSince1970)
            companion.transition(to: .guiding, text: label ?? "Guiding")
            overlayController.update(annotations: annotationStore.items, companion: companion,
                                     replyEntry: currentTurn?.entryID, reference: rect)

        case .clearOverlay(let revision):
            overlayController.clearGuidance(revision: revision)

        case .voiceObservation(let requestID, let admittedText):
            guard let conn = connection, micEnabled, isLiveStreaming, !taskStarted else { return }
            do {
                guard let route = confirmedVoice, voiceChoice.liveRoute(recording: route.recording) == route,
                      beginLiveVoiceTurn(requestID: requestID, on: conn) else {
                    if connection === conn {
                        emergencyStop(reason: "Voice request expired. Check the target and start listening again.")
                    }
                    return
                }
                if let turnID = currentTurn?.entryID {
                    productionE2EObserver?(.admittedVoice(turnID: turnID, text: admittedText))
                }
                try await observeTarget(on: conn, target: boundTarget, voiceQuery: requestID)
            } catch {
                if connection === conn, correctionPhase == .idle {
                    emergencyStop(reason: "Could not refresh the voice target")
                }
            }

        case .review(let review):
            clearStreamingReply()
            guard authority?.isActive == true, validateVisualPlan() else { return }
            guard taskStarted, boundTarget != nil, targetIsCurrent else {
                noteTextEditFailure("review.original_target")
                emergencyStop(reason: "Review target unavailable or changed")
                return
            }
            if backgroundSchedule.running {
                guard let target = boundTarget, backgroundStepIsCurrent(target),
                      backgroundSchedule.allows(review.command, in: target) else {
                    return emergencyStop(reason: "The proposed edit did not match the queued step.")
                }
            }
            presentReview(review)

        case .referenceRequest(let request):
            guard let conn = connection else { return }
            let valid = taskStarted && isRunning && activeMode == .drive && targetIsCurrent &&
                executor?.consumeReference(request) == true
            try? await conn.sendReferenceCheck(request, valid: valid)

        case .execute(let action):
            if let old = retiringVoice {
                guard old.next != nil, old.heldAction == nil, controlsCaptureCurrent,
                      old.connection.authority?.takeoverVetoed == false else {
                    return emergencyStop(reason: "Voice continuation cancelled.")
                }
                old.heldAction = event
                return
            }
            executor?.dropTaskReference()
            clearStreamingReply()
            guard takeoverDetector?.reviewPending != true else {
                return emergencyStop(reason: "Pip stopped because an action arrived before approval was complete.")
            }
            guard authority?.isActive == true else { return }
            guard taskStarted, boundTarget != nil, targetIsCurrent else {
                noteTextEditFailure("dispatch.original_target")
                emergencyStop(reason: "Desktop action target unavailable or changed")
                return
            }
            if localPlannerConnected, executor?.currentCaptureBinding.windowID == nil,
               !action.supportsWindowlessTarget(boundTarget) {
                return emergencyStop(reason: "Pip needs a verified window for this action.")
            }
            editReviews.invalidate()
            reviewPanel.dismiss()
            let actionGeneration = generation
            let execution = Task { @MainActor in
                guard generation == actionGeneration, !Task.isCancelled else { return }
                await executeServerAction(action)
            }
            nativeExecution = execution
            await execution.value
            if generation == actionGeneration { nativeExecution = nil }

        case .taskStarted(let mode, let target):
            pendingMotion = nil
            executor?.dropTaskReference()
            guard hudVisible != false, isRunning, !taskStarted, mode == activeMode,
                  target == observedBundle, targetIsCurrent else {
                emergencyStop(reason: "Execution mode or target changed")
                return
            }
            discardInterruptedInk()
            interruptedCanvas = false
            discardedContinuation = false
            taskStarted = true
            taskView.state = .working
            watchObservation()
            if companion.state != .thinking {
                companion.transition(to: .thinking, text: "Working…")
                overlayController.update(annotations: annotationStore.items, companion: companion)
            }
            isRunning = true
            statusLine = "Working…"
            if resumeLiveMicrophone {
                resumeLiveMicrophone = false
                setMicrophoneEnabled(true)
            }

        case .taskProgress(let id, let steps):
            guard taskStarted, isRunning, activeMode == .drive, !external else { return }
            // task.started is also emitted for rejected checkpoints. Only
            // progress on an accepted Resume permits restarting the opted-in mic.
            if let old = retiringVoice {
                startReplacementVoice(old)
                guard retiringVoice === old else { return }
            }
            drivePause.resumed()
            settleCorrection(accepted: true)
            progressID = currentTurn?.usedAppNotes == true ? nil : id
            taskSteps = steps
            taskView.steps = Self.visibleSteps(steps, running: true)
        case .taskUpdated(let reportedStatus, let reportedSummary):
            if case .plannerResult(_, _, let motion?) = event, currentTurn?.lastResultID != motion.command {
                // A duplicate receipt cannot finish a replacement turn.
                pendingMotion = nil
                return
            }
            acknowledgeMotionRefusal(event)
            // A short task can finish before live.start is acknowledged. Keep
            // the old veto until the new recording is confirmed or cancelled.
            if let old = retiringVoice {
                guard old.next != nil, old.heldAction == nil, controlsCaptureCurrent,
                      old.connection.authority?.takeoverVetoed == false else {
                    return emergencyStop(reason: "Voice continuation cancelled.")
                }
            }
            executor?.dropTaskReference()
            let restoreCommand: String?
            if case .windowRestoreVerified(let command, _) = event {
                // A late duplicate must not finish an unrelated turn.
                guard executor?.awaitingWindowRestore == true else { return }
                restoreCommand = command
            } else {
                restoreCommand = nil
            }
            let stalePreview = reportedStatus == "preview" && currentTurn?.previewObservationRetired == true
            var status = stalePreview ? "stale" : reportedStatus
            var summary = stalePreview ? "The window changed. Ask again in the current window." : reportedSummary
            if let paragraph {
                if paragraph.confirmed && status == "completed" {
                    summary = paragraph.source.reorder == nil
                        ? "Inserted once in TextEdit. Other visible documents are unchanged."
                        : "Moved up. Select the heading and type “Bold selection”."
                } else if paragraph.transfer.uncertain || paragraph.transfer.reachedDocument || status == "completed" {
                    status = "failed"
                    summary = "I couldn’t confirm the change across documents. Check TextEdit."
                }
            }
            executor?.clearReferences()
            guard !stopIfNotesPreviewChanged() else { return }
            drivePause.resumed()
            progressID = nil
            let finalSteps = taskSteps
            taskSteps = []
            guard isRunning else {
                if status == "stopped" {
                    authority?.finishInterruption()
                    if micEnabled { return emergencyStop(reason: "Voice stopped") }
                }
                if ["stopped", "completed", "verified", "failed", "refused", "blocked", "cancelled"].contains(status),
                   agentCursor.lifecycle.state.isActive || agentCursor.isVisible {
                    agentCursor.dismiss(status == "stopped" ? .stopped : .hidden)
                }
                return
            }
            let hasPendingSteps = finalSteps.contains { !$0.done && $0.state != "verified" }
            let closeRecording = micEnabled && !canKeepListening(after: status, pendingSteps: hasPendingSteps)
            let queuedStep = backgroundSchedule.current
            let verifiedQueueTurn = queuedStep != nil && taskStarted && ["completed", "verified"].contains(status) &&
                currentTurn?.hasVerifiedAction == true && currentTurn?.usedAppNotes == false &&
                !unreportedReservation && !nativeActionPending && pendingApproval == nil && backgroundStepIsCurrent(boundTarget)
            let retainsGuide = activeMode == .guide && status == "preview" &&
                !annotationStore.items.isEmpty && guidanceObservationIsCurrent()
            taskStarted = false
            if !retainsGuide { frameProbe = nil }
            observationWatch?.cancel()
            observationWatch = nil
            reviewPanel.dismiss()
            executor?.clearReview()
            executor?.clearNewDocumentBinding()
            if status == "stopped" {
                authority?.finishInterruption()
                if authority?.hasUnresolvedWrite == true {
                    emergencyStop(reason: "Interrupted")
                    return
                }
            }
            if canKeepHandoffProgress {
                handoffSummary = handoffDetail(summary.isEmpty ? status : summary)
                handoffTarget = observedBundle ?? handoffTarget
            }
            let pendingHistoryCheck: Bool
            if case .check = historyCheck { pendingHistoryCheck = true } else { pendingHistoryCheck = false }
            let unresolved = currentTurn?.uncertain == true || authority?.hasUnresolvedWrite == true || pendingHistoryCheck
            if let executor, executor.awaitingWindowRestore,
               !executor.finishWindowRestore(grant: grant, status: unresolved ? nil : status, command: restoreCommand),
               ["completed", "verified"].contains(status) {
                return emergencyStop(reason: "Could not confirm Undo. Check the window.", unresolvedEffect: true)
            }
            let outcome: ConversationEntry.Status = status == "stopped" && summary == "Interrupted"
                ? .interrupted : status == "no_model" ? .blocked : ConversationTurn.status(status)
            if !["completed", "preview", "response"].contains(status) {
                noteTextEditFailure("brain.task_outcome")
            }
            let message = summary.isEmpty ? status : summary
            let notesActionVerified = currentTurn?.usedAppNotes == true && currentTurn?.hasVerifiedAction == true
            let productionTurnID = currentTurn?.entryID
            let verifiedAt = currentTurn?.observationVerifiedAt
            let notesUse = currentTurn?.appNotesUse
            finishTurn(outcome, summary: message, unresolved: unresolved, notifyProductionE2E: false)
            applyResult(event, status: status, summary: message, unresolved: unresolved,
                        hasPendingSteps: hasPendingSteps,
                        notesActionVerified: notesActionVerified)
            recordCompletedAnswerSources(event: event, verifiedAt: verifiedAt, notes: notesUse,
                                         unresolved: unresolved)
            if let productionTurnID {
                productionE2EObserver?(.taskEnded(
                    turnID: productionTurnID,
                    successfulModelTurn: ProductionE2EEvidence.completedModelTurn(
                        usedModel: taskView.usedModel, state: taskState, blocker: blocker
                    )
                ))
            }
            settleCorrection(accepted: ["completed", "verified", "response", "dispatched", "sent", "partial"].contains(status))
            release(stopped: status == "stopped")
            // A completed Guide preview is the marker's display interval.
            // Keep the original expiry and revision. Late draws still require taskStarted.
            let guided = retainsGuide && !annotationStore.items.isEmpty
            if !guided { overlayController.clearGuidance() }
            statusLine = unresolved ? "A desktop change may have occurred. Check the target before trying again." : message
            isRunning = false
            if unresolved { pendingMotion = nil }
            else { openMotionComposerIfFocused() }
            taskView.canUndo = canRequestUndo
            if atLimit { return }
            // Only answer text uses the reply filter. Preserve verification,
            // interruption and recovery messages verbatim.
            let display: String
            if !unresolved, case .instantReply = event {
                display = replyDisplayText(summary, streaming: false)
            } else if !unresolved, status == "preview" || status == "response" || panelReplyText != nil {
                display = replyDisplayText(statusLine, streaming: false)
            } else {
                display = statusLine
            }
            if closeRecording {
                return emergencyStop(reason: display, interrupted: true)
            }
            if isLiveStreaming {
                livePartialTranscript = ""
                preliminarySpeech.reset()
                responseTiming.finishSpeechUtterance()
            }
            if unresolved {
                companion.finishTask(status: "unverified", text: statusLine, listening: isLiveStreaming)
            } else if case .instantReply = event {
                companion.displayReply(display, listening: isLiveStreaming)
            } else if guided {
                companion.transition(to: .guiding, text: display)
            } else {
                let companionStatus: String = switch taskView.state {
                case .ended(.mayHaveChanged), .ended(.sentNotChecked), .ended(.partly):
                    "unverified"
                case .ended(.checked):
                    "completed"
                case .ended(.stopped), .ended(.takenOver):
                    "stopped"
                case .ended(.notPossible):
                    "blocked"
                default:
                    status
                }
                companion.finishTask(status: companionStatus, text: display, listening: isLiveStreaming)
            }
            overlayController.update(annotations: annotationStore.items, companion: companion)

            if let queuedStep {
                finishBackgroundStep(queuedStep.id, completed: verifiedQueueTurn && !unresolved && authority?.isActive == true)
            }

        case .controlsDrained, .takeoverControl, .controlsReady, .spokenTaskStop, .spokenMicOff, .taskPausing, .taskPaused, .liveCorrection, .liveReply, .liveView: return
        case .budgetReservation: return // Handled before task-specific filtering.
        case .budgetUpdate(let report):
            if recordBudget(report), report.remainingUSD == 0 { stopAtSpendingLimit() }
        case .terminalBudget: return // Unwrapped before task-specific filtering.

        case .privacyRedacted(let count):
            if count > 0 { clearStreamingReply() }
            redactionCount += count

        case .voiceReady(let route), .takeoverReady(let route):
            do {
                if let old = retiringVoice {
                    guard event == .voiceReady(route) else { return stopVoiceStart(.confirmation) }
                    return await confirmReplacementVoice(route, retiring: old)
                }
                try await beginCapture(route, takeoverControls: event == .takeoverReady(route))
            } catch {
                stopVoiceStart(.capture)
            }

        case .liveState("listening"):
            stopVoiceStart(.confirmation)

        case .voiceStopped(let message):
            preliminarySpeech.cancel(reason: "voice_stopped")
            responseTiming.finishSpeechUtterance()
            emergencyStop(reason: message)

        case .liveState("stopped"):
            preliminarySpeech.cancel(reason: "live_stopped")
            responseTiming.finishSpeechUtterance()
            emergencyStop(reason: "Live voice and screen stopped")

        case .liveState:
            stopVoiceStart(.confirmation)

        case .observationHeld:
            clearStreamingReply()
            revokeVoiceDraftRecovery()
            overlayController.clearGuidance()
            observationGeneration &+= 1
            frameProbe = nil
            executor?.holdCapture()
            windowStream?.pause()

        case .voiceUnavailable:
            stopVoiceStart(.confirmation)

        case .voiceOut:
            // Live replies are text only. PCM neither plays nor drives the face.
            break

        case .voiceFeedback(let message):
            livePartialTranscript = ""
            preliminarySpeech.reset()
            responseTiming.finishSpeechUtterance()
            updateVoiceFeedback(message)

        case .voiceDraftOffer(let recording, let command):
            presentVoiceDraftOffer(command, recording: recording, currentRecording: confirmedVoice?.recording) {
                self.currentVoiceDraftBinding()?.recording == recording
            }

        case .liveTranscript(let text, let isFinal):
            guard isLiveStreaming, !isFinal else {
                livePartialTranscript = ""
                if isFinal {
                    preliminarySpeech.reset()
                }
                return
            }
            if correctionPhase == .idle {
                responseTiming.speechStarted()
                preliminarySpeech.markSpeechStart()
                _ = preliminarySpeech.onPartial(text, mode: activeMode, activeApp: observedBundle)
            }
            livePartialTranscript = text

        case .error:
            clearStreamingReply()
            if backgroundSchedule.running { return emergencyStop(reason: "Background request failed. Queue stopped.") }
            livePartialTranscript = ""
            if awaitingCorrection {
                emergencyStop(reason: "Pip couldn’t resume this task.", interrupted: true)
                return
            }
            overlayController.clearGuidance()
            statusLine = "Pip couldn’t finish this request. Please try again."
            companion.finishTask(status: "failed", text: statusLine, listening: isLiveStreaming)
            // A rejected second command or bad packet does not finish the worker.
            if !taskStarted {
                finishTurn(.failed, summary: statusLine)
                release(stopped: true)
            }
            isRunning = taskStarted

        case .disconnected:
            executor?.dropTaskReference()
            emergencyStop(reason: "Disconnected from Canopy Brain", interrupted: true, transportLost: true)
            connectionState = .disconnected
        }
    }
}
