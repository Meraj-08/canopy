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
    var waitingForLessonClick: Bool { lesson?.phase == .waiting && !lessonHandoffRequested && !lessonControlPending }
    var canHandoffLesson: Bool {
        guard waitingForLessonClick, let workflow = lesson?.workflow else { return false }
        return PhotoshopLesson.canOfferHandoff(workflow, mode: activeMode,
                                               consent: driveLessonEnabled, granted: grant != nil)
    }
    var lessonPaused: Bool { lesson?.phase == .paused && !lessonControlPending }

    func toggleLessonPause() {
        guard waitingForLessonClick || lessonPaused, let conn = connection else { return }
        let request = lessonPaused ? "resume lesson" : "pause lesson"
        lessonControlPending = true
        stopWaitingForClick()
        overlayController.clearGuidance()
        limitLessonTurn()
        Task {
            do { try await conn.sendTextRequest(request) }
            catch { if connection === conn { emergencyStop(reason: "Couldn’t update the lesson") } }
        }
    }

    var driveLessonEnabled: Bool {
        preferences.effective.driveConsent &&
            (preferences.effective.confirmations)
    }

    private func stopWaitingForClick() {
        if let lessonMouse { NSEvent.removeMonitor(lessonMouse) }
        lessonMouse = nil
        lessonWatch?.cancel()
        lessonWatch = nil
    }

    func clearLesson() {
        stopWaitingForClick()
        lessonDeadline?.cancel()
        lessonDeadline = nil
        lessonTurn = nil
        lessonResume = nil
        lessonHandoffRequested = false
        lessonControlPending = false
        lesson = nil
        lessonRevision = nil
        overlayController.guideOutline = nil
        authority?.setLessonWaiting(false, detector: takeoverDetector)
    }

    private func limitLessonTurn(seconds: Int = 15) {
        lessonDeadline?.cancel()
        lessonDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.emergencyStop(reason: "The lesson timed out. Check the target before continuing.")
        }
    }

    func lessonTargetCurrent(_ sample: LessonSample) -> Bool {
        guard let executor, targetIsCurrent, boundTarget?.bundle == sample.bundle, authority?.isActive == true,
              executor.lessonDocumentID == sample.document, !executor.hasSensitiveContent,
              executor.currentCaptureBinding.windowID == sample.window,
              executor.captureGeneration == sample.generation,
              sample.liveControlsMatch({ executor.lessonGuidanceFrame(ref: $0, workflow: sample.workflow) }),
              windowStream?.consentIsCurrent != false else { return false }
        return true
    }

    private func lessonCueCurrent(_ sample: LessonSample) -> Bool {
        guard let revision = lessonRevision else { return false }
        return overlayController.isGuidePipCurrent(nearAXFrame: sample.frame, revision: revision)
    }

    private func waitForLessonClick(_ sample: LessonSample, renewal: Bool = false) {
        guard let conn = connection else { return }
        stopWaitingForClick()
        authority?.setLessonWaiting(true, detector: takeoverDetector)
        let shown = ProcessInfo.processInfo.systemUptime
        lessonMouse = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard event.timestamp >= shown, let cg = event.cgEvent,
                  cg.getIntegerValueField(.eventSourceUserData) == 0,
                  let window = UInt32(exactly: cg.getIntegerValueField(.mouseEventWindowUnderMousePointer))
            else { return }
            let point = cg.location
            MainActor.assumeIsolated {
                guard let self, self.connection === conn, self.lesson?.sample == sample,
                      self.waitingForLessonClick, self.lessonTargetCurrent(sample), self.lessonCueCurrent(sample),
                      let next = sample.clickedStep(at: point), let clicked = sample.clickTargets[next],
                      self.executor?.lessonGuidanceFrame(ref: clicked.ref, workflow: sample.workflow) == LessonSample.frame(of: clicked),
                      self.lesson?.click(window: window, point: point) == true else { return }
                self.stopWaitingForClick()
                self.overlayController.clearGuidance()
                self.limitLessonTurn()
                self.statusLine = "Checking what changed…"
                self.lessonWatch = Task { @MainActor in
                    do {
                        guard self.connection === conn, let executor = self.executor else { throw CancellationError() }
                        let observed: DesktopObservation?
                        if sample.workflow.isManualPack {
                            observed = await executor.waitForLessonObservation { fresh in
                                self.lessonSample(fresh, executor)?.verifiesManualAdvance(from: sample) == true
                            }
                        } else if let expected = sample.expectedEffect(after: next) {
                            observed = await executor.waitForLessonEffect(expected, replacing: clicked.label)
                        } else {
                            observed = nil
                        }
                        guard observed != nil, self.connection === conn, let id = self.lesson?.id,
                              self.lesson?.phase == .clicked else { throw CancellationError() }
                        try await conn.checkLesson(id)
                    } catch {
                        if self.connection === conn { self.emergencyStop(reason: "I couldn’t verify the effect. Check the target before continuing.") }
                    }
                }
            }
        }
        guard lessonMouse != nil else { return emergencyStop(reason: "Click monitoring is unavailable") }
        if !renewal { limitLessonTurn(seconds: 90) }
        let removeObserver = boundTarget.flatMap { target in
            PipWatchFocus.install(pid: target.pid, observeElement: false, guidance: true) { [weak self] in
                guard let self, self.waitingForLessonClick, self.lesson?.sample == sample else { return }
                self.overlayController.refreshTarget()
            }
        }
        lessonWatch = Task { [weak self] in
            defer { removeObserver?() }
            let refresh = ContinuousClock.now + .seconds(4)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, self.connection === conn, self.waitingForLessonClick else { return }
                guard self.targetIsCurrent, self.guidanceObservationIsCurrent() else {
                    return self.emergencyStop(reason: "The active window changed. Return to the original window to continue.")
                }
                if .now >= refresh || self.lesson?.refreshRequested == true ||
                    !self.lessonTargetCurrent(sample) || !self.lessonCueCurrent(sample) {
                    self.overlayController.clearGuidance()
                    self.lesson?.refreshRequested = false
                    // Renew only after a fresh AX scan of the exact same control.
                    guard let executor = self.executor, let target = self.boundTarget,
                          let observation = executor.observe(matching: target, adaptiveLesson: sample.workflow != .photoshop),
                          let updated = self.lessonSample(observation, executor),
                          self.lessonTargetCurrent(updated) else {
                        return self.emergencyStop(reason: "The control is no longer visible. Check the current window.")
                    }
                    if self.lesson?.recheck(updated) == true {
                        self.stopWaitingForClick()
                        self.overlayController.clearGuidance()
                        self.limitLessonTurn()
                        self.statusLine = "The controls changed. I’ll check the next step."
                        guard let id = self.lesson?.id else { return }
                        Task { @MainActor [weak self] in
                            guard let self, self.connection === conn, self.lesson?.phase == .rechecking else { return }
                            do { try await conn.checkLesson(id) }
                            catch { if self.connection === conn { self.emergencyStop(reason: "Couldn’t refresh the lesson") } }
                        }
                        return
                    }
                    guard self.lesson?.refresh(updated) == true,
                          self.lessonTargetCurrent(updated),
                          let revision = self.overlayController.beginGuidance(),
                          self.overlayController.showGuidePip(nearAXFrame: updated.frame, revision: revision, caption: updated.cue)
                    else { return self.emergencyStop(reason: "The control changed or is no longer visible. Check the current window.") }
                    self.lessonRevision = revision
                    self.statusLine = updated.waitingMessage
                    self.companion.transition(to: .guiding, text: self.statusLine)
                    self.overlayController.update(annotations: [], companion: self.companion)
                    self.waitForLessonClick(updated, renewal: true)
                    return
                }
            }
        }
    }

    func requestLessonHandoff() {
        guard let conn = connection, canHandoffLesson, let sample = lesson?.sample else { return }
        guard lessonTargetCurrent(sample), guidanceObservationIsCurrent(), lessonCueCurrent(sample) else {
            overlayController.clearGuidance()
            return emergencyStop(reason: "The control changed before handoff. Check the window and try again.")
        }
        guard driveLessonEnabled else {
            if !preferences.effective.driveConsent {
                statusLine = "Turn on “Let Canopy use my pointer and keyboard” in Settings > Advanced before Pip presses “\(sample.control.label)” in \(sample.appName)."
            } else {
                statusLine = "Turn on confirmations in Settings before Pip presses “\(sample.control.label)” in \(sample.appName)."
            }
            return
        }
        guard sample.workflow == .photoshop || executor?.nativeLessonControl(ref: sample.control.ref) == true else {
            statusLine = "I can point to this control. Press it manually to continue."
            return
        }
        stopWaitingForClick()
        overlayController.clearGuidance()
        lessonHandoffRequested = true
        limitLessonTurn()
        Task {
            guard connection === conn, lessonHandoffRequested, let id = lesson?.id else { return }
            guard lesson?.sample == sample, lessonTargetCurrent(sample), guidanceObservationIsCurrent() else {
                return emergencyStop(reason: "The original Guide target changed before handoff.")
            }
            do { try await conn.handoffLesson(id) }
            catch { if connection === conn { emergencyStop(reason: "Couldn’t request handoff") } }
        }
    }

    private func switchLessonToDrive(_ sample: LessonSample) {
        guard sample.workflow == .photoshop, driveLessonEnabled, let document = executor?.observedDocument,
              let target = boundTarget,
              lessonTargetCurrent(sample) else {
            return emergencyStop(reason: "Check Photoshop and your pointer setting before Pip takes over.")
        }
        let current = generation
        limitLessonTurn(seconds: 32)
        pendingApproval = "Review the switch to Act"
        overlayController.clearGuidance()
        reviewPanel.presentLesson(document: document, step: sample.step.label, effect: "", switchMode: true) {
            [weak self] approved in
            guard let self, current == self.generation else { return }
            guard approved, self.driveLessonEnabled, self.lessonTargetCurrent(sample), self.guidanceObservationIsCurrent() else {
                return self.emergencyStop(reason: "You said no, or the window changed.")
            }
            // Retire the entire Guide socket, including mic, frames, references and authority.
            self.selectMode(.drive)
            guard self.foreground() == target,
                  self.submitCommand("Actually, you do it", mode: .drive, notes: nil, resuming: sample)
            else { return }
            self.limitLessonTurn()
        }
    }

    func lessonSample(_ observation: DesktopObservation, _ executor: DesktopActionExecutor) -> LessonSample? {
        guard let workflow = lesson?.workflow, workflow.supports(observation.bundleID), observation.scanStatus == "complete",
              observation.layer == nil, let document = executor.lessonDocumentID,
              let sample = LessonSample(scope: observation.scopeID, document: document,
                                        binding: executor.currentCaptureBinding,
                                        elements: executor.lessonObservation(observation, workflow: workflow).elements,
                                        statusVerified: executor.lessonStatusVerified, workflow: workflow,
                                        bundle: observation.bundleID),
              sample.liveControlsMatch({ executor.lessonGuidanceFrame(ref: $0, workflow: sample.workflow) }) else { return nil }
        return sample
    }

    func handleLesson(_ event: LessonEvent) async {
        guard !external, let conn = connection, let gate = authority, gate.isActive,
              let executor, let target = boundTarget,
              target.window != nil, targetIsCurrent, hudVisible != false else {
            return emergencyStop(reason: "Focus a supported app window to continue the lesson.")
        }
        func stop() { emergencyStop(reason: "I couldn’t verify this lesson step. Check the same window before continuing.") }
        switch event {
        case .started(let start):
            taskView.state = .working
            let workflow = start.workflow ?? .photoshop
            guard !taskStarted, start.mode == activeMode, start.target_app == target.bundle, workflow.supports(target.bundle),
                  lesson == nil || lesson?.workflow == workflow,
                  workflow == .photoshop || (foreground() == target &&
                      (!start.handoff || (workflow.allowsReviewedPress && activeMode == .drive && grant != nil))),
                  lesson == nil || start.lesson_id == lesson?.id,
                  start.origin != "voice" || (activeMode != .guide && micEnabled && isLiveStreaming) else { return stop() }
            if lesson == nil {
                guard !start.handoff, start.origin != "check",
                      (start.origin == "resume") == (lessonResume != nil) else { return stop() }
                if !isRunning {
                    guard start.origin == "voice", reserve(start.lesson_id.uuidString, mode: activeMode),
                          beginTurn(goal: "", target: target, mode: activeMode, liveVoice: true) else { return stop() }
                    isRunning = true
                    beginHandoffProgress(goal: "", mode: activeMode)
                }
                lesson = PhotoshopLesson(id: start.lesson_id, workflow: workflow)
            } else if start.handoff {
                guard let sample = lesson?.sample,
                      lessonTargetCurrent(sample), guidanceObservationIsCurrent(),
                      (start.origin == "voice" ? lessonCueCurrent(sample) : lessonHandoffRequested),
                      lesson?.handoff() == true else { return stop() }
                stopWaitingForClick()
                overlayController.clearGuidance()
                lessonHandoffRequested = false
                guard driveLessonEnabled, activeMode != .drive || grant != nil else {
                    return emergencyStop(reason: "Let Pip use your pointer and keyboard in Settings before it takes over.")
                }
            } else {
                guard (start.origin == "check" && (lesson?.phase == .clicked || lesson?.phase == .rechecking))
                    || (start.origin == "resume" && lesson?.phase == .paused) else { return stop() }
            }
            taskStarted = true
            lessonControlPending = false
            lessonTurn = start
            overlayController.show()
            limitLessonTurn()

        case .query(let query):
            guard taskStarted, let turn = lessonTurn, turn.origin == query.origin,
                  turn.handoff == query.handoff, query.revalidate == (lesson?.phase == .approved),
                  lesson?.phase != .reviewing else { return stop() }
            do {
                try await observeTarget(on: conn, target: target, voiceQuery: query.request_id,
                                        frameSince: Date().timeIntervalSince1970)
            } catch { if connection === conn { stop() } }

        case .approval(let review):
            guard taskStarted, lessonTurn?.handoff == true, activeMode == .drive, grant != nil,
                  let detector = takeoverDetector, detector.isMonitoring,
                  driveLessonEnabled, lesson?.offer(review) == true, let sample = lesson?.sample,
                  let effect = sample.expectedEffect,
                  lessonTargetCurrent(sample), validateVisualPlan(),
                  executor.prepareLessonPress(ref: sample.control.ref, target: sample.control.label,
                                              expect: effect, reviewID: review.review_id,
                                              workflow: sample.workflow) else { return stop() }
            let appName = sample.appName
            let location: String
            if sample.workflow == .photoshop {
                guard let document = executor.observedDocument else { return stop() }
                location = document
            } else {
                location = "Current window in \(appName)"
            }
            gate.setLessonWaiting(true, detector: takeoverDetector)
            limitLessonTurn(seconds: 33)
            pendingApproval = "Review “\(sample.control.label)” in \(appName)"
            statusLine = pendingApproval ?? ""
            companion.transition(to: .confirming, text: statusLine)
            overlayController.clearGuidance()
            let conversation = currentTurn
            conversation?.pending(id: review.command.id, review: true, kind: review.command.kind)
            reviewPanel.presentLesson(document: location, step: sample.control.label, effect: effect,
                                      switchMode: false, appName: appName, pointer: { window in
                self.approvalPointer(detector, window: window)
            }) {
                [weak self] approved in
                guard let self, self.connection === conn, self.lesson?.review == review else { return }
                self.pendingApproval = nil
                let allowed = approved && self.driveLessonEnabled && self.lessonTargetCurrent(sample) &&
                    self.guidanceObservationIsCurrent() &&
                    (sample.workflow == .photoshop || executor.nativeLessonControl(ref: sample.control.ref)) &&
                    self.lesson?.approve(review) == true
                conversation?.recordLessonReview(id: review.command.id, approved: approved, allowed: allowed)
                self.limitLessonTurn()
                if allowed { gate.setLessonWaiting(false, detector: self.takeoverDetector) }
                Task {
                    guard self.connection === conn, gate.isActive else { return }
                    do { try await conn.replyToLessonReview(review.review_id, approved: allowed) }
                    catch { if self.connection === conn { self.emergencyStop(reason: "Review delivery failed") } }
                }
            }

        case .updated(let update):
            if update.status == "paused" {
                guard !taskStarted, lesson?.pause(update) == true else { return stop() }
                lessonControlPending = false
                stopWaitingForClick()
                overlayController.clearGuidance()
                // Keep the existing no-write fence until the same lesson resumes or stops.
                limitLessonTurn(seconds: 90)
                taskView.state = .ended(.paused(until: Date().addingTimeInterval(90)))
                statusLine = "Lesson paused. Resume when you’re ready."
                companion.transition(to: .guiding, text: statusLine)
                return
            }
            if taskStarted, lessonTurn?.handoff == true, let sample = lesson?.sample,
               lesson?.canSwitchToDrive(update, mode: activeMode) == true {
                taskStarted = false
                lessonTurn = nil
                return switchLessonToDrive(sample)
            }
            if update.status == "blocked", update.lesson_id == lesson?.id,
               (update.workflow ?? .photoshop) == lesson?.workflow {
                let message = switch update.reason {
                case "changed": "The lesson target changed. Start again in the intended window."
                case "denied": "The handoff ended without approval."
                case "consent": "Pip needs your OK to use your pointer and keyboard first."
                case "unavailable": "That instruction is unavailable at this step. Start a new lesson to change the goal."
                default: "I couldn’t find one clear matching control in this window. Check that it’s visible and try again."
                }
                return emergencyStop(reason: message)
            }
            guard taskStarted, lesson?.accept(update) == true, let sample = lesson?.sample,
                  lessonTargetCurrent(sample), guidanceObservationIsCurrent(), let revision = lessonRevision else {
                return stop()
            }
            taskStarted = false
            lessonTurn = nil
            let done = sample.step == .completed
            if let resume = lessonResume {
                guard driveLessonEnabled, sample.matchesAfterSwitch(resume) else { return stop() }
                lessonResume = nil
                requestLessonHandoff()
                return
            }
            if activeMode == .guide {
                overlayController.guideOutline = { rect, label, size in
                    AnyView(GuideOutlineView(target: .init(rect: rect, label: label), canvasSize: size))
                }
            }
            let showedCue = overlayController.showGuidePip(nearAXFrame: sample.frame, revision: revision,
                                                           phase: done ? .verified : .waitingForClick,
                                                           caption: sample.cue)
            guard sample.canContinue(cueShown: showedCue) else { return stop() }
            let completedMessage = switch sample.workflow {
            case .photoshop: "Photoshop reports that the background was removed."
            case .slideTextBox: "The text box has focus. You can type your slide text now."
            case .formField: "The field has focus. Read its label, help text, and any example before entering a value."
            default: "Verified in the same window."
            }
            statusLine = done ? completedMessage : sample.waitingMessage
            if done {
                clearLesson()
                finishTurn(.completed, summary: statusLine)
                taskView.state = .ended(.checked(statusLine))
                release(stopped: false)
                isRunning = false
                companion.finishTask(status: "completed", text: statusLine, listening: isLiveStreaming)
            } else {
                companion.transition(to: .guiding, text: statusLine)
                waitForLessonClick(sample)
            }
            overlayController.update(annotations: [], companion: companion)
        }
    }
}
