import AppKit
import Combine
import CryptoKit
import CanopyBrainClient
import CanopyDesktop
import CanopyOverlay
import CanopySpeech
import Foundation
import os
import SwiftUI

extension LiveSessionController {
    func invalidateGuidance() {
        annotationStore.clearAll()
        if !isRunning { frameProbe = nil }
        if companion.state == .guiding {
            companion.transition(to: isLiveStreaming ? .listening : .idle,
                                 text: isLiveStreaming ? "Live voice + screen" : "Canopy ready")
        }
        overlayController.update(annotations: [], companion: companion)
    }

    func observeTarget(on conn: BrainConnection, target: DesktopTarget?, allowWindowChange: Bool = false,
                               after actionID: String? = nil, voiceQuery: String? = nil,
                               capture: Bool = true, frameSince: Double = 0) async throws {
        guard hudVisible != false, connection === conn, let executor,
              let gate = conn.authority, let turn = gate.activeRevision else { throw CancellationError() }
        guard !stopIfSharingWithdrawn() else { throw CancellationError() }
        if actionID == nil {
            executor.resetVisualHold()
            executor.clearNewDocumentBinding()
        }
        frameProbe = nil
        observationGeneration &+= 1
        let observationID = observationGeneration
        let mediaID = mediaGeneration
        overlayController.clearGuidance()
        let pinnedBackground = activeMode == .background && actionID != nil
        // The window can be shared without pictures, when the company may only get text.
        let sharesWindow = screenCaptureEnabled && capture
        let mediaRequirement: MediaRequirement = sharesWindow && picturesAllowed ? .imageRequired : .axSufficient
        let sharesText = sharesWindow && mediaRequirement == .axSufficient && textAllowed
        // Freeze the candidate BEFORE observing AX. Never substitute a newer
        // JPEG after crawling, including during a suspended WebSocket send.
        let stream = windowStream
        var selected: CapturedObservationFrame?
        var verified: WindowCaptureScope?
        if sharesWindow {
            guard let stream, target == stream.target, !executor.captureHeld else {
                emergencyStop(reason: "Share the intended window again before continuing", interrupted: true)
                throw CancellationError()
            }
        }
        if mediaRequirement == .imageRequired || sharesText, let stream {
            if sharesText {
                verified = await stream.verifyForText()
            } else {
                selected = try? await stream.frame(since: frameSince)
            }
            guard !Task.isCancelled, connection === conn, gate.activeRevision == turn,
                  windowStream === stream, observationID == observationGeneration,
                  mediaID == mediaGeneration else { throw CancellationError() }
        }
        // Taken before the read, as the gate requires.
        let readTask = readGate.task
        guard let target, pinnedBackground || allowWindowChange || foreground() == target,
              let rawObservation = executor.observe(mediaRequirement: mediaRequirement, matching: target,
                                                 allowWindowChange: allowWindowChange,
                                                 adaptiveLesson: lesson.map { $0.workflow != .photoshop } ?? false),
              let observed = executor.observedTarget, pinnedBackground || foreground() == observed
        else {
            if mediaRequirement == .imageRequired || sharesText {
                emergencyStop(reason: "Shared window unavailable", interrupted: true)
                throw CancellationError()
            }
            boundTarget = nil
            guard gate.activeRevision == turn else { throw CancellationError() }
            if let voiceQuery {
                try await conn.replyToVoiceQuery(voiceQuery, observation: nil)
                return
            }
            try await conn.sendAXElements([], after: actionID)
            if actionID == nil && (activeMode != .dryRun || target != nil || screenCaptureEnabled) {
                taskView.blocker = .noWindow
                throw BrainProtocolError.invalidEnvelope("Target changed or unavailable. Focus the intended window and try again.")
            }
            return
        }
        guard gate.activeRevision == turn else { throw CancellationError() }
        boundTarget = observed
        let observation = executor.lessonObservation(rawObservation, workflow: lesson?.workflow).selecting([])
        // Selected rows are read content. They leave only with a shared window,
        // and later steps on a page then ask first.
        func releasingSelections() -> DesktopObservation {
            guard sharesWindow, lesson == nil, !rawObservation.selections.isEmpty, readGate.isConnected(to: executor),
                  readGate.release(rawObservation.selectionText, for: readTask) != nil else { return observation }
            return observation.selecting(rawObservation.selections)
        }
        // A voice query can be the initial observation for dictation. Its
        // entry is created before the helper announces that the task started.
        if !external, activeMode == .drive, actionID == nil,
           !taskStarted, let entry = currentTurn?.entryID {
            editReviews.document.begin(entry: entry, resuming: drivePause.isResuming, voiceQuery: voiceQuery,
                                       observed: executor.editDestination)
        }
        let revision: UUID?
        if isRunning || voiceQuery != nil {
            revision = overlayController.beginGuidance()
        } else {
            overlayController.refreshTarget()
            revision = nil
        }

        func evidence() throws -> LessonEvidence? {
            guard lesson != nil else { return nil }
            let approved = lesson?.phase == .approved
            let dispatched = lesson?.phase == .dispatched
            guard let revision, let sample = lessonSample(observation, executor),
                  sample.workflow == .photoshop || (!approved && !dispatched) ||
                    executor.nativeLessonControl(ref: sample.control.ref),
                  lesson?.observe(sample, revalidate: approved) == true else {
                throw BrainProtocolError.invalidEnvelope("The current lesson step could not be verified")
            }
            lessonRevision = revision
            return LessonEvidence(documentID: sample.document, statusVerified: executor.lessonStatusVerified)
        }

        func captureIsCurrent() -> Bool {
            connection === conn && screenCaptureEnabled && !Task.isCancelled &&
                (mediaRequirement == .imageRequired ? picturesAllowed : textAllowed) &&
                gate.activeRevision == turn && mediaID == mediaGeneration &&
                observationID == observationGeneration && (pinnedBackground || foreground() == observed)
        }
        func refuseSharedWindow() async throws {
            // Do not send even the AX text of a rejected visual observation.
            // In particular, do not submit the typed command after a failed pair.
            stream?.pause()
            let held = executor.holdCapture()
            let reason: CaptureInvalidationReason = executor.hasSensitiveContent
                ? .secureControlDetected : .windowAmbiguousOrMissing
            if let voiceQuery {
                try? await conn.replyToVoiceQuery(voiceQuery, observation: nil)
            } else {
                try? await conn.sendObservationHeld(generation: held, reason: reason, scopeBundle: observation.bundleID)
            }
            if connection === conn, observationID == observationGeneration {
                let privateWindow = observation.elements.contains { $0.role == "CanopyPrivateWindow" }
                let message = privateWindow
                    ? "This window may contain a code or secret. Pip kept it private. Close it or move it out of view, then try again."
                    : "Window unavailable or unsafe to share. Check the window and share again."
                if privateWindow { taskView.blocker = .secretOnScreen }
                emergencyStop(reason: message, interrupted: true)
            }
            throw CancellationError()
        }

        // Intentional AX-only turn: requires neither image nor microphone.
        guard mediaRequirement == .imageRequired else {
            func windowAllowsText() -> Bool {
                guard let stream, let verified, windowStream === stream else { return false }
                return stream.allowsText(of: rawObservation.elements, from: observed,
                                         scope: executor.captureScope(), verified: verified)
            }
            if sharesText {
                guard captureIsCurrent() else { throw CancellationError() }
                guard windowAllowsText() else { return try await refuseSharedWindow() }
            }
            var windowText: String?
            if sharesText, !pinnedBackground, let target = observed.readTarget,
               let app = MacApp.allCases.first(where: { $0.bundle == observed.bundle }), WindowReader.supports(app) {
                let task = readGate.task
                let binding = executor.currentCaptureBinding
                let text: String?
                do {
                    text = try await WindowReader.read(app, boundTo: target)
                } catch WindowReader.Failure.unsafe {
                    guard captureIsCurrent() else { throw CancellationError() }
                    return try await refuseSharedWindow()
                } catch {
                    text = nil
                }
                guard captureIsCurrent(), executor.currentCaptureBinding == binding else { throw CancellationError() }
                guard windowAllowsText() else { return try await refuseSharedWindow() }
                if let text, readGate.isConnected(to: executor) {
                    windowText = readGate.release(text, for: task)?.text
                }
            }
            let releasedWindowText = windowText
            let sent = sharesText ? releasingSelections() : observation
            let axBinding = executor.currentCaptureBinding
            var verifiedAfterSend = true
            if let voiceQuery {
                let lessonEvidence = try evidence()
                let reply: @MainActor @Sendable (SharingChoices) async throws -> Void = { choices in
                    try await conn.replyToVoiceQuery(
                        voiceQuery,
                        observation: sent,
                        guidanceRevision: revision,
                        binding: axBinding,
                        micAuthorized: self.micEnabled,
                        screenAuthorized: sharesText, windowShared: sharesWindow, sharing: choices, lesson: lessonEvidence,
                        windowText: releasedWindowText
                    )
                }
                if sharesText {
                    verifiedAfterSend = try await sendSharedVoiceText(on: conn, query: voiceQuery, stage: reply) {
                        captureIsCurrent() && windowAllowsText()
                    }
                } else {
                    try await reply(sharingForBrain())
                }
            } else {
                try await conn.sendAXElements(
                    observation.elements,
                    activeApp: observation.bundleID,
                    after: actionID,
                    guidanceRevision: revision,
                    binding: axBinding,
                    micAuthorized: micEnabled,
                    screenAuthorized: sharesText, windowShared: sharesWindow, sharing: sharingForBrain(),
                    observation: sent, lesson: try evidence(), windowText: releasedWindowText
                )
            }
            guard verifiedAfterSend, !sharesText || (captureIsCurrent() && windowAllowsText()) else {
                if connection === conn, observationID == observationGeneration {
                    emergencyStop(reason: "Window changed while sharing the observation", interrupted: true)
                }
                throw CancellationError()
            }
            return
        }
        guard captureIsCurrent() else { throw CancellationError() }

        let scope = executor.captureScope()
        if let frame = selected, let stream, stream.target == observed, let scope,
           !WindowCaptureScope.containsSecureControl(in: rawObservation.elements),
           scope.invalidationReason(comparedTo: frame.scope) == nil, stream.isCurrent(frame) {
            executor.bindVisualFrame(frame, stream: stream)
            let binding = executor.currentCaptureBinding
            let sent = releasingSelections()
            frameProbe = WindowPlanProbe(frame, layoutRevision: stream.currentLayoutRevision)
            if let voiceQuery {
                try await conn.replyToVoiceQuery(
                    voiceQuery,
                    observation: sent,
                    frameSequence: frame.seq,
                    guidanceRevision: revision,
                    binding: binding,
                    micAuthorized: micEnabled,
                    screenAuthorized: true, windowShared: sharesWindow, sharing: sharingForBrain(), lesson: try evidence()
                )
            } else {
                try await conn.sendAXElements(
                    observation.elements,
                    activeApp: observation.bundleID,
                    after: actionID,
                    guidanceRevision: revision,
                    binding: binding,
                    micAuthorized: micEnabled,
                    screenAuthorized: true, windowShared: sharesWindow, sharing: sharingForBrain(),
                    observation: sent, lesson: try evidence()
                )
            }
            guard captureIsCurrent(), windowStream === stream, executor.captureScope() == scope,
                  executor.currentCaptureBinding == binding, stream.isCurrent(frame) else {
                if connection === conn, observationID == observationGeneration {
                    emergencyStop(reason: "Window changed while sharing the observation", interrupted: true)
                }
                throw CancellationError()
            }
            readGate.pictureSent()
            try await conn.sendScreenFrame(jpeg: frame.jpeg, seq: frame.seq, timestamp: frame.timestamp)
        } else {
            guard captureIsCurrent() else { throw CancellationError() }
            try await refuseSharedWindow()
        }
    }

    var guidanceProbeIsCurrent: Bool {
        guard let probe = frameProbe else { return true }
        return windowStream?.allowsPlan(probe) == true
    }

    func guidanceObservationIsCurrent() -> Bool {
        guard guidanceProbeIsCurrent else {
            overlayController.clearGuidance()
            return false
        }
        return true
    }

    func validateVisualPlan() -> Bool {
        guard let probe = frameProbe else { return true }
        guard windowStream?.allowsPlan(probe) == true else {
            emergencyStop(reason: "Shared window changed during planning", interrupted: true)
            return false
        }
        return true
    }

    func notesSurfaceIsCurrent(_ target: DesktopTarget) -> Bool {
        guard foreground() == target, let executor, boundTarget == target,
              executor.diagnosticObservation(background: false) == target else { return false }
        return !executor.pollInvalidation(mode: activeMode)
    }

    func stopIfNotesPreviewChanged() -> Bool {
        guard isRunning, activeMode == .dryRun, currentTurn?.usedAppNotes == true else { return false }
        if let target = boundTarget, notesSurfaceIsCurrent(target) { return false }
        emergencyStop(reason: AppNotes.windowChanged, interrupted: true)
        return true
    }

    func watchObservation() {
        observationWatch?.cancel()
        guard let conn = connection,
              activeMode != .dryRun || screenCaptureEnabled || currentTurn?.usedAppNotes == true else { return }
        observationWatch = Task { [weak self] in
            var nextSample = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, self.connection === conn, self.taskStarted else { return }
                guard !self.stopIfSharingWithdrawn(refresh: true) else { return }
                guard !self.nativeActionPending, let executor = self.executor else { continue }
                let checksNotesPreview = self.activeMode == .dryRun && self.currentTurn?.usedAppNotes == true
                if checksNotesPreview && self.stopIfNotesPreviewChanged() { return }
                if self.activeMode == .dryRun && !self.screenCaptureEnabled { continue }
                var invalid = !checksNotesPreview && executor.pollInvalidation(mode: self.activeMode)
                if !invalid, .now >= nextSample, var probe = self.frameProbe, let stream = self.windowStream {
                    nextSample = .now + .milliseconds(500)
                    invalid = !stream.owns(probe)
                    var candidate = stream.latest()
                    if !invalid, !stream.isStreaming {
                        let revision = self.observationGeneration
                        candidate = try? await stream.frame(since: Date().timeIntervalSince1970)
                        guard !Task.isCancelled, self.connection === conn, self.taskStarted,
                              !self.nativeActionPending, self.observationGeneration == revision else { continue }
                        invalid = candidate == nil || !stream.owns(probe)
                    }
                    if invalid || stream.inspectObservedPixels(&probe, fallback: candidate) {
                        executor.holdForVisualInspection()
                        invalid = true
                    } else {
                        self.frameProbe = probe
                    }
                }
                guard invalid else { continue }
                self.frameProbe = nil
                self.overlayController.clearGuidance()
                self.pendingApproval = nil
                self.editReviews.invalidate()
                self.reviewPanel.dismiss()
                self.noteTextEditFailure("observation.invalidated")
                do { try await conn.invalidateAXObservation() }
                catch {
                    guard !Task.isCancelled, self.connection === conn else { return }
                    self.emergencyStop(reason: "Could not invalidate the observation")
                    return
                }
            }
        }
    }
}
