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
    @discardableResult
    func sendCommand(_ text: String, mode: BrainExecutionMode) -> Bool {
        if mode == activeMode, PhotoshopLesson.acceptsTypedHandoff(text, waitingForClick: canHandoffLesson) {
            guard admitRequest(text) else { return false }
            requestLessonHandoff()
            return lessonHandoffRequested
        }
        return submitCommand(text, mode: mode, notes: nil, typed: draft.isTypedSubmission(text))
    }

    func submitCommand(_ text: String, mode: BrainExecutionMode,
                             notes: (AppNotes.Review, Set<UUID>)?, resuming: LessonSample? = nil,
                             requiredReviewTarget: DesktopTarget? = nil, confirmedResume: Bool = false,
                             routedTarget: DesktopTarget? = nil, typed: Bool = false,
                             spokenPoints: [SpokenPoint]? = nil,
                             spokenTakeover: (TakeoverSpeech, ContinuousClock.Instant)? = nil) -> Bool {
        let explicitMove = typed && mode == .drive && notes == nil && resuming == nil &&
            requiredReviewTarget == nil && !confirmedResume && routedTarget == nil &&
            spokenPoints == nil && spokenTakeover == nil
        if handleMotionRequest(text, typed: explicitMove) { return false }
        if let routedTarget {
            guard mode == .background, notes == nil, requiredReviewTarget == nil, resuming == nil,
                  backgroundDestinations.contains(where: { $0.target == routedTarget }) else { return false }
        }
        let arrived = typed ? (ResponseTiming.currentUserInputEventMs() ?? ResponseTiming.uptimeMs()) : ResponseTiming.uptimeMs()
        let typedStopInputMs = typed ? ResponseTiming.currentUserInputEventMs() : nil
        guard admitRequest(text) else { return false }
        if handleDraftCorrection(text, typed: typed && mode == .drive && notes == nil && resuming == nil &&
                                 requiredReviewTarget == nil && !confirmedResume && routedTarget == nil &&
                                 spokenPoints == nil && spokenTakeover == nil) { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if discardedContinuation, pausedTask == nil, mode == .drive, !isRunning,
           heldParagraph == nil, progressInCurrentConversation, !interruptedCanvas,
           CommandIntentParser.parse(trimmed) == .resume {
            statusLine = "No paused task in this conversation."
            return false
        }
        if drivePause.needsCanvasProof || (mode == .drive && !isRunning && interruptedCanvas && progressInCurrentConversation),
           CommandIntentParser.parse(trimmed) == .resume {
            statusLine = Self.missingInkMessage
            return false
        }
        if notes == nil, resuming == nil, requiredReviewTarget == nil {
            if heldParagraph != nil, correctionPhase == .parked, mode == .drive,
               routedTarget == nil, spokenPoints == nil {
                if CommandIntentParser.parse(trimmed) == .resume {
                    return continueParagraph(nil, request: trimmed)
                }
                if let intent = ParagraphIntent(trimmed), intent == .other || intent == .here {
                    return continueParagraph(intent, request: trimmed)
                }
                if !correctionControlAvailable(trimmed) { emergencyStop(reason: "Starting a new request.") }
            }
            if paragraph != nil || paragraphReceipt != nil || paragraphEdit != nil, CommandIntentParser.isBareStop(trimmed) {
                stopTask(stopTiming: .init(inputMs: typedStopInputMs))
                return true
            }
            if routedTarget == nil, spokenPoints == nil, mode == .drive, let intent = ParagraphIntent(trimmed),
               typed || intent == .bold,
               (!isRunning || paragraph != nil && intent == .other),
               (![.scrollThenBold, .selectThenBold, .move].contains(intent) || clarifyingParagraph),
               (intent != .here && intent != .other || paragraph != nil || paragraphReceipt != nil),
               intent != .clarifyMoveThenBold || paragraphReceipt != nil {
                guard acceptsFollowUp(trimmed, target: foreground(), mode: mode, ordinarySubmission: true) else {
                    if paragraph != nil { emergencyStop() }
                    return false
                }
                return handleParagraph(intent, request: trimmed)
            }
            if paragraph != nil, !isRunning { clearParagraphAndPoints() }
            if paragraph != nil || paragraphEdit != nil, correctionControlAvailable(trimmed) {
                emergencyStop(reason: "Stopped. Select the paragraph again.")
                return true
            }
            switch handleLiveCorrection(trimmed, mode: mode, stopInputMs: typedStopInputMs,
                                      confirmedResume: confirmedResume) {
            case .handled: return true
            case .reviewDraft: return false
            case .unrecognized: break
            }
            // Stop and corrections were handled above, and a chosen window is always a new task.
            if routedTarget == nil, mode == activeMode, asksLiveView(trimmed) {
                askLiveView(trimmed)
                return true
            }
        }
        let continuation = trimmed.lowercased() == "resume"
        if continuation, let pendingCorrection, !admitRequest(pendingCorrection) { return false }
        if notes == nil, resuming == nil, requiredReviewTarget == nil,
           let watch = WatchSubmission.classify(trimmed, mode: mode) {
            switch watch {
            case .stopAll:
                stopTask(stopTiming: .init(inputMs: typedStopInputMs))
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
                let message = notification.reviewMessage(hasWindow: target?.window != nil, language: language)
                showWatchMessage(message, goal: trimmed, mode: mode)
            }
            return true
        }
        if correctionPhase == .parked, pausedTask == nil, heldParagraph == nil,
           !trimmed.isEmpty, !isRunning, !nativeActionPending, grant == nil, !reviewedVoice.isActive,
           hudVisible != false, !requiresLocalMemoryReply(trimmed) {
            if mode == .drive, reviewUnresolvedDriveIntent() { return false }
            emergencyStop(reason: "Starting a new request.")
        }
        guard retiringVoice == nil, hudVisible != false, correctionPhase == .idle, !trimmed.isEmpty, !isRunning, !nativeActionPending,
              grant == nil, !reviewedVoice.isActive else { return false }
        let localReply = requiresLocalMemoryReply(trimmed)
        if localReply {
            guard !external, currentTurn == nil, pendingApproval == nil, pausedTask == nil,
                  !unresolvedIntentPanel.isPresenting, draft.pendingTranscript == nil,
                  !liveEnabled, !isLiveStreaming else { return false }
        }
        if notes == nil, resuming == nil, requiredReviewTarget == nil, routedTarget == nil,
           (!continuation || localReply), !Self.isMidTaskCorrection(trimmed) {
            if let handled = routeLocalMemoryQuery(trimmed, mode: mode, typed: typed) { return handled }
        }
        // No fallback to observation, routing, a model or execution for a local request.
        guard !localReply else { return false }
        if let (speech, _) = spokenTakeover {
            guard continuation, canSpeakContinue, let source = connection,
                  source.authority === authority, pausedTask == speech.checkpoint else { return false }
            retireTakeoverControls(source, speech: speech)
        } else if listeningWhileTakenOver { setMicrophoneEnabled(false) }
        defer {
            if spokenTakeover != nil && retiringVoice != nil && !drivePause.isResuming {
                emergencyStop(reason: "Voice continuation cancelled.", preservingCorrection: true)
            }
        }
        if spokenTakeover == nil && micEnabled && (voiceHandoff != nil || !isLiveStreaming || mode != activeMode || continuation) {
            emergencyStop(reason: "Switched to typed input")
        }
        let target = routedTarget ?? foreground()
        if let (speech, _) = spokenTakeover {
            guard continuation, pausedTask == speech.checkpoint, target == speech.target else {
                statusLine = "Still paused. Check the original window."
                return false
            }
        }
        guard acceptsFollowUp(trimmed, target: target, mode: mode,
                              ordinarySubmission: routedTarget == nil && notes == nil &&
                                  requiredReviewTarget == nil && resuming == nil) else { return false }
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
            guard admitRequest(assembled) else { return false }
        }
        let correcting = Self.isMidTaskCorrection(trimmed)
        // Takeover can precede the first visible step. Resume still requires the
        // original conversation, privacy scope and a live Drive checkpoint.
        let resumeID = (continuation ? progressInCurrentConversation : showsTaskSteps) ? pausedTask : nil
        if continuation || correcting {
            guard resumeID != nil, mode == .drive, notes == nil, requiredReviewTarget == nil else {
                statusLine = "No paused task in this conversation."
                return false
            }
            guard !drivePause.needsCanvasProof else {
                statusLine = Self.missingInkMessage
                return false
            }
            if correcting {
                pendingCorrectionDraft = LiveCorrectionDraft(text: trimmed, voiceDerived: !typed)
                statusLine = "Change staged. Type Resume to continue."
                return true
            }
            guard !reviewUnresolvedDriveIntent() else { return false }
            let placement = pendingPlacementReview
            guard drivePause.allowsResume(confirmed: confirmedResume, placement: placement) else {
                if pausedTask == nil {
                    discardPausedTask()
                    statusLine = "The paused task expired."
                } else {
                    statusLine = taskSteps.contains { !$0.done }
                        ? "Review the remaining steps before continuing."
                        : "Confirm to continue the paused task."
                }
                return true
            }
        }
        let bridge: ContinuityScope.Intent?
        if ContinuityScope.requested(trimmed) {
            guard typed, notes == nil, resuming == nil, requiredReviewTarget == nil, routedTarget == nil,
                  let intent = takeContinuity(to: target, mode: mode) else {
                draft.notice = "Focus a different window and ask the full question again. Nothing was sent."
                statusLine = draft.notice
                return false
            }
            bridge = intent
        } else {
            bridge = nil
        }
        let request = bridge?.rawValue ?? trimmed
        let textEditEntry = Self.isNewTextEditSubmission(trimmed)
        if textEditEntry {
            textEditFirstFailure = nil
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
            Self.textEditLog.info("build=\(version, privacy: .public) mode=\(mode.rawValue, privacy: .public) surface=local_composer operations=open,new_document,type")
        }
        let confirmations = preferences.effective.confirmations
        if textEditEntry, mode != .dryRun {
            let failure: (code: String, message: String)?
            if mode == .background {
                failure = ("entry.drive_consent", pointerNeededMessage)
            } else if mode != .drive {
                failure = ("entry.drive_mode", "Choose Act to create a document and type in it.")
            } else if !preferences.effective.driveConsent {
                failure = ("entry.drive_consent", "Pip needs your OK to use your pointer and keyboard.")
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
                if beginTurn(goal: trimmed, target: target, mode: mode, arrivedMs: arrived, deferFeedbackAck: true) {
                    companion.finishTask(status: "blocked", text: statusLine, listening: isLiveStreaming)
                    responseTiming.acknowledgeFeedback()
                    finishTurn(.blocked, summary: statusLine)
                } else {
                    companion.finishTask(status: "blocked", text: statusLine, listening: isLiveStreaming)
                }
                return false
            }
        }
        // Act follow-ups use the existing single-turn preview. Never reserve
        // a writer, even if the destination planner proposes an action.
        let requestMode: BrainExecutionMode = bridge != nil && mode == .drive ? .dryRun : mode
        guard canStart(requestMode, target: target) else {
            if beginTurn(goal: request, target: target, mode: requestMode, arrivedMs: arrived, deferFeedbackAck: true) {
                if target == nil && (requestMode != .drive || preferences.effective.driveConsent) {
                    taskView.blocker = .noWindow
                }
                responseTiming.acknowledgeFeedback()
                finishTurn(.blocked, summary: statusLine)
            }
            return false
        }
        // A new window gets a new Brain session, executor, sharing snapshot and
        // authority. Do this before reserving the new task or pinning its turn.
        if bridge != nil {
            invalidateGuidance()
            detachSession()
        }
        selectMode(requestMode)
        // A refused start never reaches the end of a run, which restores the user's mode.
        defer { if !isRunning { leavePlanOnly() } }
        // A general connection never negotiated lesson.v1. Retire it while
        // idle, before reserving this request or capturing its generation.
        prepareForTeaching(goal: request)
        prepareForLiveView()
        let groundedGuide = draft.followUpReview?.groundedGuide
        let groundedDeadline = draft.followUpReview?.expires
        guard beginTurn(goal: request, target: target, mode: requestMode, transientReply: notes != nil,
                        arrivedMs: arrived, deferFeedbackAck: true) else { return false }
        activeGroundedGuide = groundedGuide.flatMap { control in
            groundedDeadline.map { (control, $0, generation) }
        }
        if continuation { taskView.steps = Self.visibleSteps(taskSteps, running: false) }
        tracingTextEdit = textEditEntry
        guard reserve(request, mode: requestMode) else {
            noteTextEditFailure("entry.writer")
            companion.finishTask(status: "blocked", text: statusLine, listening: isLiveStreaming)
            responseTiming.acknowledgeFeedback()
            finishTurn(.refused, summary: statusLine)
            return false
        }
        beginHandoffProgress(goal: notes == nil ? request : "", mode: requestMode)
        lessonResume = resuming
        let correction = continuation ? pendingCorrection : nil
        awaitingCorrection = correction != nil
        if !continuation {
            pendingCorrection = nil
            resumeLiveMicrophone = false
        }
        if continuation, let shared = correctionScreenTarget, target == shared,
           PermissionManager.currentSnapshot().screenRecording {
            configureScreenCapture(shared)
        }
        correctionScreenTarget = nil
        enterTask(resuming: continuation, lessonHandoff: resuming != nil)
        pauseExpiry?.cancel()
        progressID = nil
        taskSteps = []
        progressConversation = conversations.selectedID
        progressPrivate = conversations.isPrivate
        pendingSpokenPoints = spokenPoints
        start(request, mode: requestMode, target: target, followUp: bridge, notes: notes,
              localReview: requiredReviewTarget != nil,
              resumeID: continuation ? resumeID : nil, correction: correction, confirmedResume: confirmedResume,
              routed: routedTarget != nil, typed: typed && bridge == nil, pointing: spokenPoints != nil, spokenStart: spokenTakeover?.1)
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

    static func isMidTaskCorrection(_ text: String) -> Bool {
        CommandIntentParser.isMidTaskCorrection(text)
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
                       followUp: ContinuityScope.Intent? = nil,
                       notes: (AppNotes.Review, Set<UUID>)?, localReview: Bool = false, resumeID: UUID? = nil,
                       correction: String? = nil, confirmedResume: Bool = false, routed: Bool = false,
                       typed: Bool = false, modelReview: ModelSwitchReview? = nil, pointing: Bool = false,
                       spokenStart: ContinuousClock.Instant? = nil) {
        if typed, notes == nil, !localReview, resumeID == nil, !routed, !liveEnabled,
           !backgroundSchedule.running, lessonResume == nil {
            recordModelIntent(goal: trimmed)
        }
        isRunning = true
        taskView.state = .looking
        statusLine = "Looking at your request…"
        companion.transition(to: .thinking, text: statusLine)
        responseTiming.acknowledgeFeedback()

        let requestedGrant = grant
        let requestedGeneration = generation
        let requestedTurn = currentTurn
        let reviewedFollowUp = taskView.requiresFollowUpReview
        let submission = Task { @MainActor [self, notesRevision = appNotes.revision] in
            guard requestedGeneration == generation, isRunning, currentTurn === requestedTurn else { return }
            defer {
                if pointing, currentTurn === requestedTurn { pendingSpokenPoints = nil }
            }
            var predicate = "entry.authenticated_route"
            do {
#if DEBUG
                if let submissionFixture { try submissionFixture.connect(self, mode) }
                else { try await ensureConnected(mode: mode) }
#else
                try await ensureConnected(mode: mode)
#endif
                guard requestedGeneration == generation, currentTurn === requestedTurn, let conn = connection,
                      let turn = authority?.activeRevision else { return }
                // A reused session still watches the last task's app.
                if mode == .drive, let detector = takeoverDetector, detector.scope == .nothing,
                   !detector.claimInput(quietMs: 0) { throw CancellationError() }
                if worksBehind {
                    takeoverDetector?.watch(backgroundSchedule.scope ?? target.map { .app($0.pid) } ?? .nothing)
                }
                if paragraph != nil || paragraphEdit != nil {
                    guard await conn.routeHandshake?.localOnly == true, await conn.authenticatedLocalSession,
                          connection === conn, requestedGeneration == generation, currentTurn === requestedTurn,
                          paragraphAllowed, generalAccess().allowed else { throw CancellationError() }
                }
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
                if routed {
                    guard mode == .background, activeMode == .background, !liveEnabled, !external,
                          !conversations.isPrivate, target?.window != nil, takeoverDetector?.isMonitoring == true,
                          takeoverDetector?.isArmed == true
                    else { throw CancellationError() }
                }
                let scope: ContinuityScope.Observation
                if followUp != nil {
                    guard mode == .guide || mode == .dryRun, requestedGrant == nil,
                          await conn.authenticatedLocalSession, connection === conn, requestedGeneration == generation,
                          currentTurn === requestedTurn, grant == requestedGrant, authority === conn.authority,
                          authority?.activeRevision == turn else { throw CancellationError() }
                    scope = .destination
                } else if typed, !routed, !localReview, notes == nil, resumeID == nil, correction == nil,
                          let intent = ContinuityScope.Intent(question: trimmed) {
                    scope = .source(intent)
                } else {
                    scope = .ordinary
                }
                let expectedObservation = observationGeneration &+ 1
                if spokenStart != nil {
                    guard let retiringVoice, retiringVoice.checkpoint == resumeID, let gate = authority,
                          retiringVoice.connection.authority?.fenceReplacement(gate) == true else {
                        return emergencyStop(reason: "Voice continuation cancelled.")
                    }
                }
#if DEBUG
                if let submissionFixture { try await submissionFixture.observe(self, conn, target) }
                else { try await observeTarget(on: conn, target: target, routed: routed, continuity: scope) }
#else
                try await observeTarget(on: conn, target: target, routed: routed, continuity: scope)
#endif
                guard requestedGeneration == generation, currentTurn === requestedTurn, connection === conn, !taskStarted,
                      authority?.activeRevision == turn else { return }
                let current = routed
                    ? target.flatMap { backgroundWindow($0.pid) } == target &&
                        executor?.diagnosticObservation(background: true) == target && !liveEnabled && !external
                    : target == nil || foreground() == target
                guard hudVisible != false, boundTarget == target, current, backgroundStepIsCurrent(target) else {
                    throw BrainProtocolError.invalidEnvelope("Target changed before submission")
                }
                if reviewedFollowUp {
                    guard !liveEnabled, !external, !conversations.isPrivate, let target,
                          executor?.hasSensitiveContent == false, notesSurfaceIsCurrent(target) else {
                        return emergencyStop(reason: "The reviewed window changed or is sensitive. Check it and ask again.")
                    }
                    guard validateActiveGroundedGuide(target: target) else { return }
                }
                if localReview && (!voiceDraftPrivacyAllowed || executor?.hasSensitiveContent != false) {
                    throw BrainProtocolError.invalidEnvelope("Voice suggestion context changed")
                }
                if lessonResume != nil {
                    guard mode == .drive, driveLessonEnabled, grant != nil, notes == nil else {
                        return emergencyStop(reason: "Your permission changed, so Pip stopped.")
                    }
                    statusLine = "Rechecking Photoshop…"
                    try await conn.resumeLesson()
                    return
                }
                if notes != nil {
                    guard activeMode == .dryRun, !liveEnabled, let executor, !executor.hasSensitiveContent,
                          executor.diagnosticObservation(background: false) == target else {
                        throw AppNotes.Failure.previewUnavailable
                    }
                }
                statusLine = "Sent"
                predicate = "entry.send_request"
                if pointing {
                    try await sendSpokenRequest(trimmed, on: conn, target: target, turn: turn)
                } else if paragraph != nil || paragraphEdit != nil {
                    guard paragraphAllowed, paragraph?.transfer.ready != false, generalAccess().allowed,
                          executor?.hasSensitiveContent == false, await conn.authenticatedLocalSession,
                          connection === conn, requestedGeneration == generation,
                          let wire = paragraph?.wireRequest ?? paragraphEdit?.wireRequest,
                          currentTurn === requestedTurn, authority?.activeRevision == turn else {
                        throw CancellationError()
                    }
                    try await conn.sendParagraphRequest(wire, turn: turn)
                } else if let modelReview {
                    try await conn.sendReviewedRequest(trimmed, to: modelReview.offer.model) { [weak self] in
                        guard let self else { return false }
                        return self.connection === conn && self.authority?.activeRevision == turn
                            && self.currentTurn === requestedTurn && self.maySendModelReview(modelReview)
                    }
                } else if let resumeID {
                    if let spokenStart {
                        guard controlsCaptureCurrent, retiringVoice?.connection.authority?.takeoverVetoed == false,
                              ContinuousClock.now - spokenStart < .seconds(10), takeoverHandsOff(spokenStart),
                              !confirmedResume, foreground() == target else { throw CancellationError() }
                    }
                    try await conn.resumeTask(resumeID, correction: correction, confirmed: confirmedResume,
                                              spokenTakeover: spokenStart != nil)
                } else if let followUp {
                    guard let replyID = replyTurn?.id else { throw CancellationError() }
                    try await conn.sendLocalFollowUp(followUp.rawValue, revision: turn, replyID: replyID) { [weak self] in
                        guard let self, self.isRunning, !self.taskStarted, self.hudVisible != false,
                              self.replyTurn?.id == replyID,
                              self.connection === conn, self.authority === conn.authority,
                              self.generation == requestedGeneration, self.currentTurn === requestedTurn,
                              self.activeMode == mode, self.grant == requestedGrant else { return false }
                        return self.continuityDestinationIsCurrent(target, observation: expectedObservation)
                    }
                } else {
                    if typed, mode == .drive, !external, !liveEnabled, !micEnabled, !localReview,
                       !conversations.isPrivate, notes == nil, correction == nil, let target, let grant {
                        try Task.checkCancellation()
                        executor?.bindRequestedView(trimmed, target: target, grantID: grant.id)
                    }
                    try await appNotes.sendTask(
                        trimmed, on: conn, replyID: replyTurn?.id,
                        target: !routed && !localReview && !reviewedFollowUp && !external && executor?.hasSensitiveContent == false
                            ? target : nil,
                        revision: notesRevision, providers: connectedProviders, selection: notes,
                        onlineAllowed: { [weak self] in
                            self?.taskSharing.allows(.notes, providerSpec: $0) == true
                        },
                        isRunning: { [weak self] in
                            guard let self else { return false }
                            return self.isRunning && self.connection === conn && self.generation == requestedGeneration
                                && self.currentTurn === requestedTurn && self.authority?.activeRevision == turn
                        },
                        currentTarget: { [weak self] in
                            guard let self, let current = self.foreground() else { return nil }
                            if mode == .dryRun && !self.notesSurfaceIsCurrent(current) { return nil }
                            return current
                        },
                        isPrivate: { [weak self] in self?.conversations.isPrivate != false || self?.external == true },
                        willAttach: { [weak self] name in
                            self?.executor?.clearRequestedView()
                            self?.markAppNotesAttached(to: requestedTurn, appName: name)
                        },
                        revoke: { [weak self] in
                            guard let self, !self.stopIfNotesPreviewChanged() else { return }
                            self.emergencyStop(reason: "Stopped because app notes are no longer available",
                                               interrupted: true)
                        }
                    )
                    if Task.isCancelled, requestedGeneration == generation, currentTurn === requestedTurn {
                        executor?.clearRequestedView()
                    }
                }
            } catch {
                guard requestedGeneration == generation, currentTurn === requestedTurn else { return }
                if spokenStart != nil { return emergencyStop(reason: "Couldn’t verify the paused task. Check the original window.") }
                executor?.clearRequestedView()
                guard correctionPhase == .idle else { return }
                if backgroundSchedule.running {
                    return emergencyStop(reason: "Queue stopped before submission. Check the window and connection.")
                }
                noteTextEditFailure(predicate)
                if lessonResume != nil { return emergencyStop(reason: "Pip couldn’t take over this lesson.") }
                overlayController.clearGuidance()
                if pointing {
                    executor?.clearReferences()
                    statusLine = Self.pointAgain
                } else if let noteFailure = error as? AppNotes.Failure {
                    statusLine = noteFailure.localizedDescription
                } else if error is BudgetTrackingUnavailable {
                    statusLine = "Pip can’t confirm the cost. Restart Canopy Brain before using a paid model."
                    taskView.blocker = .chargesUnclear(canAccept: false)
                } else if case .spendingLimit = blocker {
                    statusLine = unreportedReservation
                        ? "Pip is still counting the last request’s full cost. No spending limit remains."
                        : "You reached your spending limit."
                } else if let routeRefusal {
                    statusLine = routeRefusal
                } else if error is BrainRouteError {
                    statusLine = "Pip stopped because the connected model didn’t match your choice."
                } else if blocker == .noInputMonitoring {
                    statusLine = "Pip needs Input Monitoring before it can start. Nothing was changed."
                } else if error is TakeoverListenerUnavailable {
                    statusLine = "Pip couldn’t start noticing your own mouse and keys, so it didn’t begin. Nothing was changed. Try again."
                } else if blocker == .noWindow {
                    statusLine = "Target changed or unavailable. Focus the intended window and try again."
                } else if followUp != nil {
                    statusLine = "Pip couldn’t verify this window for a local follow-up. Ask the full question again."
                } else {
                    statusLine = "Pip couldn’t connect. Try again."
                }
                companion.finishTask(status: "failed", text: statusLine, listening: isLiveStreaming)
                overlayController.update(annotations: annotationStore.items, companion: companion)
                isRunning = taskStarted
                if !taskStarted {
                    finishTurn(.failed, summary: statusLine)
                    settleCorrection(accepted: false)
                    release(stopped: true)
                    if followUp != nil { detachSession() }
                }
            }
        }
#if DEBUG
        submissionFixture?.task = submission
#else
        _ = submission
#endif
    }
}
