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

    /// A recovery can replace one observation, never the command or its grant.
    struct InspectionIdentity {
        let streamID: ObjectIdentifier
        let generation, layout, consent: UInt64
        let sequence: UInt32
        let scope: WindowCaptureScope
        let surface: UUID
        let binding: CaptureGrantBinding

        @MainActor func matches(_ stream: WindowFrameStream) -> Bool {
            ObjectIdentifier(stream) == streamID && stream.currentGeneration == generation &&
                stream.currentLayoutRevision == layout && stream.consentRevision == consent && stream.consentIsCurrent
        }
    }

    func handOffUnverifiedWindow(after actionID: String? = nil) {
        let reason = actionID == nil
            ? "Pip couldn’t verify a fresh view. Check the window and finish this step yourself."
            : "Pip couldn’t verify the result. Check whether the action already happened before repeating it."
        emergencyStop(reason: reason, interrupted: true)
    }

    func observeTarget(on conn: BrainConnection, target: DesktopTarget?, allowWindowChange: Bool = false,
                               after actionID: String? = nil, actionSession: String? = nil, voiceQuery: String? = nil,
                               capture: Bool = true, frameSince: Double = 0, routed: Bool = false,
                               continuity: ContinuityScope.Observation = .ordinary,
                               recovering: InspectionIdentity? = nil, replacingExpired: Bool = false,
                               declinedDraft: DeclinedDraft<AXUIElement>? = nil) async throws {
        guard hudVisible != false, connection === conn, let executor,
              let gate = conn.authority, let turn = gate.activeRevision else { throw CancellationError() }
        guard !stopIfSharingWithdrawn() else { throw CancellationError() }
        if actionID == nil {
            executor.resetVisualHold()
            executor.clearNewDocumentBinding()
        }
        frameProbe = nil
        if !replacingExpired { observationGeneration &+= 1 }
        let observationID = observationGeneration
        let mediaID = mediaGeneration
        let beforeScan = sharingScope
        overlayController.clearGuidance()
        guard backgroundStepIsCurrent(target) else { throw CancellationError() }
        let scoped = routed || backgroundSchedule.running
        if routed {
            guard activeMode == .background, !external, !liveEnabled, !conversations.isPrivate,
                  actionID == nil, voiceQuery == nil, !allowWindowChange, let target, target.window != nil,
                  appExperience.routes.contains(where: { $0.target == target }) else { throw CancellationError() }
        }
        let pinnedBackground = worksBehind && (actionID != nil || routed)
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
                  beforeScan.matches(sharingScope, includingPictures: mediaRequirement == .imageRequired), mediaID == mediaGeneration else { throw CancellationError() }
        }
        if let recovering {
            guard let stream, recovering.matches(stream), executor.currentCaptureBinding == recovering.binding, let selected,
                  selected.seq > recovering.sequence, selected.scope == recovering.scope,
                  mediaRequirement == .imageRequired, picturesAllowed, !executor.hasSensitiveContent,
                  !executor.captureHeld, !executor.scopeRevoked else {
                handOffUnverifiedWindow(after: actionID)
                throw CancellationError()
            }
            executor.resetVisualHold()
        }
        // A lesson points at known controls and has no use for the rest of the window.
        executor.readsText = paragraph == nil && paragraphEdit == nil && !scoped &&
            lesson == nil && readsScreenText(sharesWindow: sharesWindow)
        // Taken before the read, as the gate requires.
        let readTask = readGate.task
        let localRead = selected == nil ? nil : stream?.beginLocalAXRead()
        guard let target, pinnedBackground || allowWindowChange || foreground() == target,
              let rawObservation = executor.observe(mediaRequirement: mediaRequirement, matching: target,
                                                 allowWindowChange: allowWindowChange,
                                                 adaptiveLesson: lesson.map { $0.workflow != .photoshop } ?? false,
                                                 sessionID: actionSession, after: actionID),
              let observed = executor.observedTarget, pinnedBackground || foreground() == observed
        else {
            declinedDraft?.invalidate()
            if let localRead { stream?.discardLocalAXRead(localRead) }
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
        // Diagnostic only. The terminal reply has no correlated correction
        // receipt, so no identity or approval can cross the task boundary.
        if let declinedDraft {
            defer { declinedDraft.invalidate() }
            if let entry = currentTurn?.entryID, let actionSession, let actionID,
               !executor.compareDeclinedDraft(declinedDraft, turn: entry, session: actionSession, command: actionID) {
                noteTextEditFailure("new_document.declined_identity")
            }
        }
        if let recovering, rawObservation.scopeID != recovering.surface || observed != target {
            handOffUnverifiedWindow(after: actionID)
            throw CancellationError()
        }
        if scoped {
            guard observed == target, backgroundStepIsCurrent(observed), !executor.hasSensitiveContent else {
                throw BrainProtocolError.invalidEnvelope("Background window unavailable")
            }
        }
        boundTarget = observed
        var sharing = sharingScope
        try checkContinuityObservation(continuity, target: observed,
            complete: rawObservation.scanStatus == "complete" && rawObservation.layer == nil,
            safe: observed == target && !executor.hasSensitiveContent && !executor.captureHeld && !executor.scopeRevoked,
            observation: observationID)
        // From here the user can work in other apps. Reaching into this one takes over.
        if worksBehind { takeoverDetector?.watch(backgroundSchedule.scope ?? .app(observed.pid)) }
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

        func confirmSharingStatus() {
            guard observationID == observationGeneration, connection === conn,
                  sharingGate.staged == sharingScope, sharing == sharingScope else { return }
            sharingGate.confirmedObservation = observationID
            sharingGate.confirmedWindowText = sharesText
            objectWillChange.send()
        }

        func captureIsCurrent() -> Bool {
            let image = mediaRequirement == .imageRequired
            return sharing.matches(sharingScope, includingPictures: image) &&
                connection === conn && !stopIfLocalPlannerWithdrawn() && !Task.isCancelled &&
                (!sharesWindow || screenCaptureEnabled) && (!image || picturesAllowed) && (!sharesText || textAllowed) &&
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
            let candidate = sharesText ? releasingSelections() : observation
            let sent: DesktopObservation
            if localPlannerConnected {
                guard connection === conn, gate.activeRevision == turn, observationID == observationGeneration,
                      !stopIfLocalPlannerWithdrawn(), foreground() == observed,
                      let checked = executor.localPlannerAXObservation(candidate, target: observed,
                                                                       windowShared: sharesWindow) else {
                    if connection === conn && observationID == observationGeneration {
                        emergencyStop(reason: "Pip couldn’t verify the front window for local planning.", interrupted: true)
                    }
                    throw CancellationError()
                }
                sent = checked
            } else {
                sent = candidate
            }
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
                    verifiedAfterSend = try await sendVoiceAXReply(scope: sharing, stillCurrent: { captureIsCurrent() }, reply: reply)
                }
            } else {
                var hints: [AppOperationHint] = []
                if !continuity.isDestination, actionID == nil, sent.scanStatus == "complete", sent.layer == nil,
                   let scope = hintScope(for: observed, executor: executor) {
                    hints = appExperience.hints.matching(scope)
                }
                guard captureIsCurrent() else { throw CancellationError() }
                try await conn.sendAXElements(
                    sent.elements,
                    activeApp: sent.bundleID,
                    after: actionID,
                    guidanceRevision: revision,
                    binding: axBinding,
                    micAuthorized: micEnabled,
                    screenAuthorized: sharesText, windowShared: sharesWindow, sharing: sharingForBrain(includePictures: false),
                    observation: sent, appHints: hints, lesson: try evidence(), windowText: releasedWindowText
                )
            }
            guard verifiedAfterSend, captureIsCurrent(), !sharesText || windowAllowsText() else {
                if connection === conn, observationID == observationGeneration {
                    emergencyStop(reason: "Window changed while sharing the observation", interrupted: true)
                }
                throw CancellationError()
            }
            confirmSharingStatus()
            return
        }
        guard captureIsCurrent() else { throw CancellationError() }

        let scope = executor.captureScope()
        if selected == nil, stream?.consentIsCurrent == true, scope != nil, !executor.hasSensitiveContent {
            handOffUnverifiedWindow(after: actionID)
            throw CancellationError()
        }
        func expired(_ frame: CapturedObservationFrame) -> Bool {
            let age = frame.freshness()
            return age.ageSeconds > age.maxAgeSeconds
        }
        func identityFor(_ frame: CapturedObservationFrame, stream: WindowFrameStream) -> InspectionIdentity {
            InspectionIdentity(streamID: ObjectIdentifier(stream), generation: frame.captureGeneration,
                               layout: stream.currentLayoutRevision, consent: stream.consentRevision,
                               sequence: frame.seq, scope: frame.scope, surface: rawObservation.scopeID,
                               binding: executor.currentCaptureBinding)
        }
        func replaceExpired(_ frame: CapturedObservationFrame, stream: WindowFrameStream,
                            identity: InspectionIdentity, sentMetadata: Bool) async throws {
            guard captureIsCurrent(), windowStream === stream else { throw CancellationError() }
            frameProbe = nil
            latestSelectedLocalFrame = nil
            // Never resend a command-tagged observation or a voice reply.
            guard recovering == nil, actionID == nil, voiceQuery == nil, !taskStarted, lesson == nil,
                  !routed, !allowWindowChange, !executor.hasSensitiveContent, !executor.captureHeld,
                  !executor.scopeRevoked, !stream.hasPendingLocalNotice, identity.matches(stream),
                  executor.currentCaptureBinding == identity.binding else {
                handOffUnverifiedWindow(after: actionID)
                throw CancellationError()
            }
            stream.retireExpiredFrame(frame, read: sentMetadata ? localRead : nil)
            executor.holdForVisualInspection()
            if sentMetadata {
                guard await retireObservation(on: conn) else { throw CancellationError() }
            }
            guard captureIsCurrent(), windowStream === stream else { throw CancellationError() }
            guard identity.matches(stream), executor.currentCaptureBinding == identity.binding,
                  !stream.hasPendingLocalNotice else {
                handOffUnverifiedWindow(after: actionID)
                throw CancellationError()
            }
            return try await observeTarget(on: conn, target: target, frameSince: frame.timestamp.nextUp,
                                           continuity: continuity, recovering: identity, replacingExpired: true)
        }
        if let frame = selected, let stream, stream.target == observed, let scope,
           scope.invalidationReason(comparedTo: frame.scope) == nil,
           !WindowCaptureScope.containsSecureControl(in: rawObservation.elements), expired(frame) {
            if let localRead { stream.discardLocalAXRead(localRead) }
            return try await replaceExpired(frame, stream: stream, identity: identityFor(frame, stream: stream),
                                            sentMetadata: false)
        }
        var advisory: ObservationFreshnessState?
        var priorActionNotice = false
        if let frame = selected, let stream, stream.target == observed, let scope,
           !WindowCaptureScope.containsSecureControl(in: rawObservation.elements),
           scope.invalidationReason(comparedTo: frame.scope) == nil, stream.isCurrent(frame) {
            if let localRead {
                stream.finishLocalAXRead(rawObservation, read: localRead, frame: frame)
                if !stream.hasFreshLocalPair {
                    guard captureIsCurrent() else { throw CancellationError() }
                    let freshness = stream.localObservationFreshness
                    priorActionNotice = actionID != nil && stream.hasPriorActionNotice(for: localRead)
                    let hardStop =
                        !stream.consentIsCurrent ||
                        (stream.hasPendingLocalNotice && !priorActionNotice) ||
                        executor.hasSensitiveContent ||
                        freshness.invalidationReason == .scopeRevoked ||
                        freshness.invalidationReason == .secureControlDetected ||
                        freshness.invalidationReason == .captureHeld
                    if hardStop {
                        try await refuseSharedWindow()
                        return
                    }
                    if recovering != nil {
                        handOffUnverifiedWindow(after: actionID)
                        throw CancellationError()
                    }
                    // The first picture of an action's effect can arrive before the
                    // visual change settles. Deliver verification without granting input.
                    lastLocalObservationRejection = freshness.invalidationReason ?? .staleGeneration
                    guard rawObservation.scanStatus != "complete" ||
                            freshness.status == .crossModalSkewExceeded ||
                            priorActionNotice ||
                            (actionID != nil && freshness.status == .staleFrame &&
                             freshness.invalidationReason == nil && stream.confirmedLocalChange(frame)) ||
                            (actionID != nil && freshness.invalidationReason == .staleGeneration) else {
                        retireTurnObservation()
                        frameProbe = nil
                        throw CancellationError()
                    }
                    advisory = freshness
                } else if let selectedID = stream.selectLocalFrame(frame, backpressured: false, privacyAllowed: true) {
                    handleSelectedLocalFrame(selectedID)
                }
            }
            let layout = stream.currentLayoutRevision
            if advisory != nil {
                // The scoped picture can inform a reply, but this scan cannot authorize input.
                // Keep the inspection hold until a new observation resets it.
                latestSelectedLocalFrame = nil
                executor.bindAdvisoryScope(frame.scope, stream: stream)
            } else {
                executor.bindVisualFrame(frame, stream: stream)
                frameProbe = WindowPlanProbe(frame, layoutRevision: layout)
            }
            // Binding this exact frame establishes the visual identity for dispatch.
            sharing = sharingScope
            guard captureIsCurrent() else { throw CancellationError() }
            let binding = executor.currentCaptureBinding
            let identity = identityFor(frame, stream: stream)
            let sent = releasingSelections()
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
            if expired(frame) {
                return try await replaceExpired(frame, stream: stream, identity: identity, sentMetadata: true)
            }
            guard captureIsCurrent(), windowStream === stream,
                  advisory == nil ? executor.captureScope() == scope
                      : executor.advisoryScopeIsCurrent(scope, stream: stream),
                  executor.currentCaptureBinding == binding, stream.isCurrent(frame),
                  priorActionNotice ? localRead.map({ stream.hasPriorActionNotice(for: $0) }) == true
                      : !stream.hasPendingLocalNotice,
                  stream.currentLayoutRevision == layout,
                  !executor.hasSensitiveContent,
                  advisory.map({ prior in
                      let current = stream.localObservationFreshness
                      return current.status == prior.status && current.invalidationReason == prior.invalidationReason
                          && current.frameIdentity == prior.frameIdentity && current.axIdentity == prior.axIdentity
                  }) ?? stream.hasFreshLocalPair else {
                if connection === conn, observationID == observationGeneration {
                    emergencyStop(reason: "Window changed while sharing the observation", interrupted: true)
                }
                throw CancellationError()
            }
            inspectionOnly = advisory == nil ? nil : identity
            recoveredObservation = recovering != nil
            readGate.pictureSent()
            try await conn.sendScreenFrame(jpeg: frame.jpeg, seq: frame.seq, timestamp: frame.timestamp)
            confirmSharingStatus()
        } else {
            if let localRead { stream?.discardLocalAXRead(localRead) }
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

    /// The window changed after the Brain decided, before its next picture arrived. With continuous
    /// vision this is expected: send nothing and answer with a new observation. Consent, the
    /// window and the exact frame still have to match, or the caller stops the task.
    func visualPlanSuperseded(_ action: DesktopAction) -> Bool {
        guard continuousVision, visionPump?.isActive == true, lesson == nil, action.kind != "inspect",
              !action.id.hasPrefix("review-"), let probe = frameProbe, let stream = windowStream,
              stream.consentIsCurrent, stream.owns(probe),
              action.permit?.frameSeq == Int(probe.sequence) else { return false }
        return stream.hasPixelConflict(with: probe)
    }

    func startContinuousVision(on conn: BrainConnection) {
        guard continuousVision, connection === conn, taskStarted, isRunning, !external, lesson == nil,
              visionPump == nil, frameProbe != nil, picturesAllowed, screenCaptureEnabled,
              let stream = windowStream, let executor, let scopeID = executor.visualScopeID else { return }
        let observation = observationGeneration
        let sharing = sharingScope
        let media = mediaGeneration
        let turn = conn.authority?.activeRevision
        let isCurrent: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self, let probe = self.frameProbe else { return false }
            return self.connection === conn && self.taskStarted && !self.nativeActionPending &&
                self.sharingScope == sharing && self.windowStream === stream && observation == self.observationGeneration &&
                media == self.mediaGeneration && self.screenCaptureEnabled && self.picturesAllowed &&
                turn != nil && conn.authority?.activeRevision == turn && !executor.captureHeld && stream.owns(probe)
        }
        @MainActor final class PendingLocalDelivery {
            var identity: (generation: UInt64, revision: UInt64, base: UInt32, seq: UInt32, scope: WindowCaptureScope)?
            var retryable = false
            var selection: NativeObservationIdentity?
            var unsettled = false

            func clear() {
                identity = nil
                retryable = false
                selection = nil
                unsettled = false
            }
        }
        let pendingLocal = PendingLocalDelivery()
        let pump = VisionFramePump(source: .init(candidate: { [weak self] in
            guard let self, !self.stopIfSharingWithdrawn(), isCurrent(), let probe = self.frameProbe,
                  stream.consentIsCurrent, !stream.hasPendingLocalNotice else {
                pendingLocal.clear()
                return .unchanged
            }
            var frame = stream.latest()
            if frame != nil && !stream.hasPixelConflict(with: probe) { return .unchanged }
            // A window that changed once and went still has no fresh frame left to send.
            if frame == nil { frame = try? await stream.frame(since: 0) }
            guard !Task.isCancelled, isCurrent(), stream.consentIsCurrent else {
                pendingLocal.clear()
                return .unchanged
            }
            guard var frame else {
                pendingLocal.clear()
                return .needsObservation
            }
            guard probe.isReplaced(by: frame) else { return .unchanged }
            guard executor.canReplaceVisualFrame(with: frame, stream: stream) else {
                pendingLocal.clear()
                return .needsObservation
            }
            if stream.takePreSettleRecovery(frame) {
                let consent = stream.consentRevision
                let successor = try? await stream.frame(since: Date().timeIntervalSince1970)
                guard !Task.isCancelled, isCurrent(), self.frameProbe?.sequence == probe.sequence,
                      stream.consentRevision == consent, stream.consentIsCurrent,
                      !stream.hasPendingLocalNotice else {
                    pendingLocal.clear()
                    return .unchanged
                }
                guard let successor, successor.seq > frame.seq, successor.timestamp > frame.timestamp,
                      successor.scope == frame.scope, successor.captureGeneration == frame.captureGeneration,
                      stream.isCurrent(successor) else {
                    pendingLocal.clear()
                    return .needsObservation
                }
                guard probe.isReplaced(by: successor) else {
                    pendingLocal.clear()
                    return .unchanged
                }
                guard executor.canReplaceVisualFrame(with: successor, stream: stream) else {
                    pendingLocal.clear()
                    return .needsObservation
                }
                frame = successor
            }
            // The scan can outlast the picture.
            guard stream.isCurrent(frame) else {
                pendingLocal.clear()
                return .expired
            }
            guard !stream.hasPendingLocalNotice, stream.consentIsCurrent else {
                pendingLocal.clear()
                return .needsObservation
            }
            let freshness = stream.localObservationFreshness
            if freshness.invalidationReason == .scopeRevoked
                || freshness.invalidationReason == .secureControlDetected
                || freshness.invalidationReason == .captureHeld {
                pendingLocal.clear()
                return .needsObservation
            }
            // A retryable refusal leaves the selection undelivered. Keep only its identity
            // while the old pair ages out. A fresh successor can carry the same change
            // even when the policy has already consumed it and the pixels are identical.
            let currentRevision = stream.currentLayoutRevision
            let retry = pendingLocal.retryable && pendingLocal.identity.map {
                $0.generation == frame.captureGeneration && $0.revision == currentRevision
                    && $0.base == probe.sequence && $0.scope == frame.scope && $0.seq <= frame.seq
            } == true
            if retry, pendingLocal.identity?.seq == frame.seq {
                guard stream.isAuthorizedForDelivery(frame) else { return .unchanged }
                return .frame(frame)
            }
            let selected = stream.selectLocalFrame(frame)
            if selected != nil || (retry && stream.hasFreshLocalPair && stream.isAuthorizedForDelivery(frame)) {
                pendingLocal.identity = (frame.captureGeneration, currentRevision, probe.sequence, frame.seq, frame.scope)
                pendingLocal.selection = selected ?? freshness.frameIdentity
                pendingLocal.unsettled = false
                return .frame(frame)
            }
            if stream.allowsFreshUnsettledSingleFrame(frame, privacyAllowed: true) {
                pendingLocal.identity = (frame.captureGeneration, currentRevision, probe.sequence, frame.seq, frame.scope)
                pendingLocal.selection = nil
                pendingLocal.unsettled = true
                return .frame(frame)
            }
            if !retry { pendingLocal.clear() }
            return .unchanged
        }, send: { [weak self] frame in
            guard let self, let probe = self.frameProbe else {
                pendingLocal.clear()
                throw CancellationError()
            }
            pendingLocal.retryable = false
            self.readGate.pictureSent()
            try await conn.sendLaterFrame(frame, replacing: probe.sequence, scopeID: scopeID,
                                          binding: executor.currentCaptureBinding) {
                !self.stopIfSharingWithdrawn() && isCurrent() && stream.consentIsCurrent &&
                    !stream.hasPendingLocalNotice && stream.isAuthorizedForDelivery(frame) && stream.owns(probe)
            }
        }, bind: { [weak self] frame in
            guard let self, isCurrent(), stream.consentIsCurrent,
                  !stream.hasPendingLocalNotice,
                  stream.isAuthorizedForDelivery(frame),
                  executor.replaceVisualFrame(with: frame, stream: stream) else {
                pendingLocal.clear()
                return false
            }
            if let pending = pendingLocal.identity,
               pending.generation == frame.captureGeneration,
               pending.revision == stream.currentLayoutRevision,
               pending.seq == frame.seq {
                if let selection = pendingLocal.selection {
                    self.handleSelectedLocalFrame(selection)
                } else if pendingLocal.unsettled {
                    stream.markFreshUnsettledDelivered(frame)
                }
            }
            pendingLocal.clear()
            self.frameProbe = WindowPlanProbe(frame, layoutRevision: stream.currentLayoutRevision)
            // Marks placed on the old picture may no longer point at anything.
            self.annotationStore.clearAll()
            self.overlayController.update(annotations: [], companion: self.companion)
            return true
        }, retryRefused: {
            pendingLocal.retryable = true
        }, observeAgain: { [weak self] in
            pendingLocal.clear()
            guard let self, isCurrent() else { return }
            self.refreshNeedsPicture = true
            _ = await self.retireObservation(on: conn)
        }), cadence: .adaptive)
        visionPump = pump
        pump.start(stream.observationUpdates(checkStillEvery: .seconds(2)))
    }

    /// Production consumer for local frame selection advice. Records only the
    /// latest authorized native identity with zero egress, capture, or authority.
    func handleSelectedLocalFrame(_ identity: NativeObservationIdentity) {
        guard windowStream != nil, screenCaptureEnabled, !Task.isCancelled,
              authority?.isActive == true, identity.windowID != 0 else { return }
        latestSelectedLocalFrame = identity
        selectedLocalFrameCount += 1
        lastLocalObservationRejection = nil
        onLocalFrameSelected?(identity)
    }

    /// A preview may already be on the wire when the Mac retires the scan.
    /// Invalidate its source before yielding to the connection.
    func retireTurnObservation() {
        if sharingGate.confirmedObservation != nil {
            sharingGate.confirmedObservation = nil
            objectWillChange.send()
        }
        continuity = nil
        latestSelectedLocalFrame = nil
        currentTurn?.previewObservationRetired = true
        clearStreamingReply()
    }

    /// Returns false when the Brain could not be told, which ends the session.
    func retireObservation(on conn: BrainConnection) async -> Bool {
        guard connection === conn else { return false }
        retireTurnObservation()
        frameProbe = nil
        overlayController.clearGuidance()
        pendingApproval = nil
        editReviews.invalidate()
        reviewPanel.dismiss()
        noteTextEditFailure("observation.invalidated")
        do { try await conn.invalidateAXObservation() }
        catch {
            guard !Task.isCancelled, connection === conn else { return false }
            emergencyStop(reason: "Could not invalidate the observation")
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
        startContinuousVision(on: conn)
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
                // Changed controls need a new observation. With continuous vision it keeps its picture.
                var replacesPicture = invalid && self.continuousVision && self.frameProbe != nil
                if !invalid, .now >= nextSample, var probe = self.frameProbe, let stream = self.windowStream {
                    nextSample = .now + .milliseconds(500)
                    invalid = !stream.owns(probe)
                    // The pump delivers changed pixels. A review pauses it, so this check takes over.
                    if !invalid, self.visionPump?.isActive == true, stream.isStreaming, !executor.captureHeld { continue }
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
                        replacesPicture = false
                    } else {
                        self.frameProbe = probe
                    }
                }
                guard invalid else { continue }
                self.refreshNeedsPicture = replacesPicture
                guard await self.retireObservation(on: conn) else { return }
            }
        }
    }
}
