import AppKit
import Combine
import CoreAudio
import CryptoKit
import CanopyBrainClient
import CanopyOverlay
import CanopySpeech
import Foundation
import os
import SwiftUI

extension LiveSessionController {
    var listeningWhileTakenOver: Bool {
        micEnabled && pausedTask != nil && correctionPhase == .idle
    }

    func endFailedVoice(_ reason: String) {
        if listeningWhileTakenOver { setMicrophoneEnabled(false) }
        else { emergencyStop(reason: reason) }
    }

    var pipScreenOnly: Bool { screenCaptureEnabled && !micEnabled && !pipNeedsTaskStop }

    var pipStopLabel: String {
        if pipNeedsTaskStop { return "Stop task" }
        if micEnabled { return screenCaptureEnabled ? "End live session" : "Turn off microphone" }
        return pipScreenOnly ? "Stop sharing" : "Stop recording"
    }

    func stopPipMedia() {
        if micEnabled { setMicrophoneEnabled(false) }
        else if pipScreenOnly { setScreenCaptureEnabled(false) }
    }

    func stopPipActivity(on surface: ResponseTiming.PresentationSurface) {
        if reviewedVoice.isActive { reviewedVoice.stop() }
        if pipNeedsTaskStop {
            stopTask(stopTiming: .init(inputMs: ResponseTiming.currentUserInputEventMs(), surface: surface))
        } else {
            stopPipMedia()
        }
    }

    private func watchVoiceConfirmation(_ route: VoiceRoute, timeout: Duration = .seconds(30)) {
        voiceWatch?.cancel()
        voiceWatch = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, self.requestedVoice == route else { return }
            self.stopVoiceStart(.confirmation)
        }
    }

    func setMicrophoneEnabled(_ enabled: Bool) {
        guard enabled != micEnabled else { return }
        guard enabled else {
            let parked = pausedTask != nil && !taskStarted && !isRunning &&
                (!nativeActionPending || listeningWhileTakenOver) && authority?.hasUnresolvedWrite != true
            // Keep the checkpoint, never its old media grants.
            resumeLiveMicrophone = false
            correctionScreenTarget = nil
            return emergencyStop(reason: parked ? "Paused. Microphone off. Type Resume to continue." : "Microphone stopped",
                                 preservingCorrection: parked)
        }
        launchVoiceAttempted = false
#if DEBUG
        if let route = submissionFixture?.simulatedMicrophone, let connection {
            requestedVoice = route
            micEnabled = true
            watchVoiceConfirmation(route, timeout: submissionFixture?.confirmationTimeout ?? .seconds(30))
            Task { @MainActor in
                guard self.connection === connection, self.requestedVoice == route else { return }
                do { try await connection.setLive(true, route: route, liveCorrections: true) }
                catch { if self.connection === connection { self.stopVoiceStart(.confirmation) } }
            }
            return
        }
#endif
        voiceStartFailure = nil
        guard voiceStartIssue == nil else { return }
        let joiningTask = isRunning
        guard let route = voiceChoice.liveRoute() else {
            voiceStartFailure = voiceChoice.selection.provider == .apple ? .reviewOnly : .whisper
            return
        }
        followPointerChoice()
        voiceStartFailure = voiceAccessBlocker()
        guard voiceStartIssue == nil else { return }
        if voiceChoice.showsMicrophoneChoice {
            voiceChoice.refreshMicrophones()
            guard !voiceChoice.selectedMicrophoneMissing, !voiceChoice.availableMicrophones.isEmpty else {
                voiceStartFailure = .device
                return
            }
        }
        let target = foreground()
        guard canStart(activeMode, target: target) else {
            voiceStartFailure = routeRefusal != nil || localPlannerRefusal(for: activeMode) != nil ? .planner : .target
            return
        }
        if joiningTask {
            guard target == boundTarget else {
                voiceStartFailure = .target
                return
            }
        } else {
            if !liveEnabled { selectMode(activeMode) }
            discardPausedTask()
            prepareForTeaching(startingMedia: .microphone)
            // A new recording starts with a fresh read gate. Joining a task keeps its history.
            readGate.beginTask()
        }
        voiceStartupTarget = target
        requestedVoice = route
        micEnabled = true
        statusLine = "Confirming local \(route.modelTitle)…"
        watchVoiceConfirmation(route)
        let current = generation
        let currentMedia = mediaGeneration
        voiceStartupTask = Task { @MainActor in
            guard !Task.isCancelled, current == generation, currentMedia == mediaGeneration else { return }
            var failure = VoiceStartIssue.connection
            do {
                if !joiningTask { try await ensureConnected(mode: activeMode) }
                guard current == generation, currentMedia == mediaGeneration else { return }
                guard let conn = connection else { return stopVoiceStart(.connection) }
                failure = .target
                if !joiningTask { try await observeTarget(on: conn, target: target) }
                guard current == generation, currentMedia == mediaGeneration else { return }
                let verifiedLocal = await conn.routeHandshake?.localOnly == true
                guard current == generation, currentMedia == mediaGeneration, connection === conn else { return }
                guard voiceStartupTargetIsCurrent else { return stopVoiceStart(.target) }
                let reviewDraft = !joiningTask && verifiedLocal && prepareVoiceDraftRecovery(route: route, target: boundTarget)
                failure = .confirmation
                try await conn.setLive(true, route: route, reviewDraft: reviewDraft,
                                       liveCorrections: true, strokeRevisions: activeMode == .drive)
            } catch {
                guard current == generation, currentMedia == mediaGeneration else { return }
                stopVoiceStart(failure)
            }
        }
    }

    // A task socket has one authenticated recording. Retire it completely, including
    // pending transcription, before forwarding new audio. Do not observe the window
    // here: only a subsequent, admitted request may ask for a fresh observation.
    func handoffListening(to target: DesktopTarget?) {
        let epoch = generation
        // Retain consumed request IDs across sockets until the physical mic is off.
        statusLine = pausedTask == nil ? "Stopped · Reconnecting microphone…" : "Paused · Reconnecting microphone…"
        voiceHandoff = Task { [weak self] in
            guard let self, generation == epoch, !Task.isCancelled else { return }
            guard captureID != nil, let old = confirmedVoice, let route = voiceChoice.liveRoute(),
                  voiceChoice.liveRoute(recording: old.recording) == old,
                  voiceAccessBlocker() == nil, foreground() == target, canStart(activeMode, target: target)
            else { return endFailedVoice("Listening ended. Check the window and microphone.") }
            requestedVoice = route
            do {
                try await handoffConnect(self)
                guard generation == epoch, !Task.isCancelled else { return }
                guard let conn = connection, foreground() == target, hudVisible != false,
                      micEnabled, !isRunning, !taskStarted else { throw CancellationError() }
                boundTarget = target
                voiceStartupTarget = target
                try await handoffStart(conn, route, activeMode == .drive, listeningWhileTakenOver)
                guard generation == epoch, !Task.isCancelled else { return }
                try await Task.sleep(for: .seconds(30))
                if generation == epoch { stopVoiceStart(.confirmation) }
            } catch {
                if generation == epoch && !Task.isCancelled { stopVoiceStart(.connection) }
            }
        }
    }

    func endSharing(revokeVoiceDraft: Bool = true) {
        if screenCaptureEnabled && revokeVoiceDraft { revokeVoiceDraftRecovery() }
        writtenHints.cancel()
        windowStream?.close()
        windowStream = nil
        screenCaptureEnabled = false
        screenGeneration &+= 1
        observationGeneration &+= 1
        frameProbe = nil
        latestSelectedLocalFrame = nil
        lastLocalObservationRejection = nil
    }

    /// `windows` is replaced only in tests, which never capture the screen.
    func makeWindowStream(for target: DesktopTarget, windows: WindowFacts = .live) -> WindowFrameStream {
        let epoch = screenGeneration
        return WindowFrameStream(target: target, authorized: { [weak self] in
            guard let self, self.screenGeneration == epoch, self.screenCaptureEnabled, self.hudVisible != false,
                  self.authority?.isActive == true else { return false }
            if let required = self.productionE2ETargetDocument,
               !target.matchesDocument(required) { return false }
            return self.worksBehind || self.foreground() == target
        }, lostConsent: { [weak self] in
            guard let self, self.screenGeneration == epoch, self.screenCaptureEnabled else { return }
            self.emergencyStop(reason: "Shared window changed or became unavailable", interrupted: true)
        }, windows: windows)
    }

    func setScreenCaptureEnabled(_ enabled: Bool) {
        guard !backgroundSchedule.running else { return }
        guard enabled != screenCaptureEnabled else { return }
        guard enabled else {
            if isRunning || nativeActionPending {
                emergencyStop(reason: "Screen sharing revoked", interrupted: true)
                return
            }
            overlayController.clearGuidance()
            endSharing()
            let gen = executor?.revokeCaptureScope() ?? 0
            let activeConn = connection
            let bundle = observedBundle
            Task {
                do { try await activeConn?.sendObservationHeld(generation: gen, reason: .scopeRevoked, scopeBundle: bundle) }
                catch {
                    if connection === activeConn { emergencyStop(reason: "Could not revoke screen sharing") }
                }
            }
            if !micEnabled {
                statusLine = "Screen sharing revoked"
            }
            return
        }
        guard !listeningWhileTakenOver, voiceHandoff == nil, hudVisible != false, !isRunning, !reviewedVoice.isActive, correctionPhase == .idle else { return }
        followPointerChoice()
        let target = foreground()
        guard canStart(activeMode, target: target) else { return }
        if !liveEnabled { selectMode(activeMode) }
        guard let target, target.window != nil else {
            taskView.blocker = .noWindow
            statusLine = "Focus an accessible window outside Canopy to share it"
            return
        }
        guard PermissionManager.currentSnapshot().screenRecording else {
            taskView.blocker = .noScreenRecording
            statusLine = "Grant Screen Recording permission in Setup to share a window"
            return
        }
        revokeVoiceDraftRecovery()
        discardPausedTask()
        configureScreenCapture(target)
        prepareScreenCapture(target)
    }

    func configureScreenCapture(_ target: DesktopTarget) {
        prepareForTeaching(startingMedia: .screen)
        windowStream = makeWindowStream(for: target)
        screenCaptureEnabled = true
    }

    private func prepareScreenCapture(_ target: DesktopTarget) {
        let current = generation
        let currentScreen = screenGeneration
        Task { @MainActor in
            guard current == generation, currentScreen == screenGeneration else { return }
            do {
                try await ensureConnected(mode: activeMode)
                guard current == generation, currentScreen == screenGeneration, let conn = connection else { return }
                // A concurrent mic start or submission already requests a visual observation.
                guard !isRunning, !micEnabled || isLiveStreaming else { return }
                try await observeTarget(on: conn, target: target)
            } catch {
                guard current == generation, currentScreen == screenGeneration, !isRunning else { return }
                endSharing()
                statusLine = "Screen capture error: \(error.localizedDescription)"
            }
        }
    }

    func setLiveVoiceAndScreen(_ enabled: Bool) {
        guard enabled else {
            emergencyStop(reason: "Live voice and screen stopped")
            return
        }
        setMicrophoneEnabled(true)
        if micEnabled { setScreenCaptureEnabled(true) }
    }

    // The socket may outlive its capture to confirm an interrupted edit.
    static func sendCapturedAudio(generation: Int, activeGeneration: () -> Int?,
                                  send: () async throws -> Void, onFailure: () -> Void) async {
        guard activeGeneration() == generation else { return }
        do { try await send() }
        catch {
            guard activeGeneration() == generation else { return }
            onFailure()
        }
    }

    func audioDestination(captured: ContinuousClock.Instant) -> BrainConnection? {
        guard isLiveStreaming, micEnabled, voiceHandoff == nil,
              acceptAudioAfter.map({ captured > $0 }) ?? true else { return nil }
        return audioConnection
    }

    private var audioConnection: BrainConnection? {
        if let retiringVoice, !retiringVoice.draining { return retiringVoice.connection }
        return connection
    }

    func audioDestination(for chunk: AudioCaptureChunk) -> BrainConnection? {
        guard let start = chunk.captureStart, let destination = audioDestination(captured: start) else { return nil }
        takeoverSpeech?.observe(chunk.seq, captured: start)
        return destination
    }

    func deliverCapturedAudio(_ chunk: AudioCaptureChunk, deviceSession: UUID) async {
        let (pcm, seq, rms) = (chunk.pcm16, chunk.seq, chunk.rms)
        guard captureID == deviceSession, isLiveStreaming else { return }
        guard captureDeviceCurrent() else {
            endFailedVoice(VoiceInputDeviceMonitor.interruptionMessage)
            return
        }
        // An overdue callback must not renew an expired recording
        // just because the main actor has not run the watchdog yet.
        guard liveAudioIsCurrent() else {
            endFailedVoice("Voice interrupted. Start again or keep typing.")
            return
        }
        let now = ContinuousClock.now
        lastAudio = now
        var crossing: RetiringVoice?
        if let old = retiringVoice, !old.draining {
            guard let start = chunk.captureStart, let last = old.sends.lastTap,
                  chunk.tapSequence == last &+ 1, audioDestination(captured: start) === old.connection else {
                return endFailedVoice("Voice interrupted. Start again or keep typing.")
            }
            old.sends.lastTap = chunk.tapSequence
            if let boundary = old.cutover, start > boundary, let route = old.next {
                old.draining = true
                acceptAudioAfter = boundary
                requestedVoice = route
                localVoicePause.startRecording()
                crossing = old
            }
        }
        guard let conn = audioDestination(for: chunk) else { return }
        if let sends = takeoverSpeech?.sends {
            if let last = sends.lastTap, chunk.tapSequence != last &+ 1 {
                return endFailedVoice("Voice interrupted. Start again or keep typing.")
            }
            sends.lastTap = chunk.tapSequence
        }
        let current = mediaGeneration
        if let sends = takeoverSpeech?.sends ?? (retiringVoice?.connection === conn ? retiringVoice?.sends : nil) {
            // Never send the same packet to both routes, even if confirmation
            // arrives while this send is suspended. Only negative controls apply.
            sends.count += 1
            defer {
                sends.count -= 1
                if sends.count == 0 && retiringVoice?.draining == true { sends.finished.continuation.yield() }
            }
            do { try await sendVoicePCM(conn, pcm, seq) }
            catch {
                if takeoverSpeech?.sends === sends || retiringVoice?.sends === sends {
                    endFailedVoice("Voice connection lost.")
                }
            }
            return
        }
        observeVoiceLevel(rms, samples: pcm.count / 2, seq: seq, now: now)
        guard connection === conn, current == mediaGeneration else { return }
        if correctionPhase == .idle,
           VoiceMeter.detectsSound(rms: Float(rms), previouslyActive: false) {
            responseTiming.speechStarted()
            preliminarySpeech.markSpeechStart()
        }
        companion.updateAudioLevel(rms)
        overlayController.update(annotations: annotationStore.items, companion: companion)
        await forwardCapturedAudio(pcm, seq: seq, generation: current, on: conn)
        crossing?.crossed.continuation.yield()
    }

    func activeVoiceGeneration(on conn: BrainConnection) -> Int? {
        audioConnection === conn && micEnabled && isLiveStreaming && voiceHandoff == nil ? mediaGeneration : nil
    }

    func forwardCapturedAudio(_ pcm: Data, seq: UInt32, generation: Int, on conn: BrainConnection) async {
        await Self.sendCapturedAudio(generation: generation, activeGeneration: {
            self.activeVoiceGeneration(on: conn)
        }, send: {
            try await self.sendVoicePCM(conn, pcm, seq)
        }, onFailure: {
            self.endFailedVoice("Voice connection lost.")
        })
    }

    // Joining a running task skips observation. Its window can still change while
    // the helper confirms the route, even if the app and task stay the same.
    var voiceStartupTargetIsCurrent: Bool {
        guard let target = voiceStartupTarget else { return activeMode == .dryRun && boundTarget == nil }
        return boundTarget == target && foreground() == target
    }

    func connectionForVoiceConfirmation(_ route: VoiceRoute) -> BrainConnection? {
        // A queued event from a retired recording cannot stop its replacement.
        // The socket still rejects any mismatch on its own pending route.
        guard micEnabled, let requestedVoice, requestedVoice.recording == route.recording else { return nil }
        guard !isLiveStreaming, requestedVoice == route,
              voiceChoice.liveRoute(recording: route.recording) == route, let conn = connection else {
            stopVoiceStart(.confirmation)
            return nil
        }
        guard voiceStartupTargetIsCurrent else {
            stopVoiceStart(.target)
            return nil
        }
        return conn
    }

    // A missing speech provider must never leave the microphone running.
    func beginCapture(_ route: VoiceRoute, takeoverControls: Bool = false) async throws {
#if DEBUG
        if submissionFixture?.simulatedMicrophone != nil {
            guard requestedVoice == route, micEnabled, authority?.isActive == true else { throw CancellationError() }
            voiceWatch?.cancel()
            isLiveStreaming = true
            captureID = UUID()
            lastAudio = .now
            if takeoverControls, let pausedTask, let boundTarget {
                authority?.pauseForCorrection()
                takeoverSpeech = TakeoverSpeech(recording: route.recording, checkpoint: pausedTask, target: boundTarget)
            }
            return
        }
#endif
        if voiceHandoff != nil {
            guard requestedVoice?.recording == route.recording else { return }
            guard isLiveStreaming, liveAudioIsCurrent(), voiceStartupTargetIsCurrent,
                  requestedVoice == route, voiceChoice.liveRoute(recording: route.recording) == route,
                  authority?.isActive == true, captureDeviceCurrent(), voiceAccessBlocker() == nil,
                  hudVisible != false else { return stopVoiceStart(.confirmation) }
            if listeningWhileTakenOver {
                // This socket can carry audio but may never write or observe a window.
                authority?.pauseForCorrection()
                if takeoverControls, let pausedTask, let boundTarget, boundTarget.window != nil,
                   authority?.acceptsTakeoverControl == true {
                    takeoverSpeech = TakeoverSpeech(recording: route.recording, checkpoint: pausedTask, target: boundTarget)
                }
            }
            voiceHandoff?.cancel()
            voiceHandoff = nil
            if activeMode == .drive { inputDriver.removeEscapeMonitors() }
            acceptAudioAfter = .now
            localVoicePause.startRecording()
            voiceStartupTarget = nil
            statusLine = listeningWhileTakenOver ? (canSpeakContinue ? "Paused. " + HUDPresentation.spokenContinueInstructions
                : "Paused. Listening for Stop or Mic off. Type Resume to continue.")
                : "Stopped · Listening"
            if listeningWhileTakenOver && drivePause.needsCanvasProof { statusLine = takeoverInstructions }
            companion.transition(to: .listening, text: statusLine)
            if listeningWhileTakenOver { presentVoiceFeedback(statusLine) }
            return
        }
        guard let conn = connectionForVoiceConfirmation(route) else { return }
        let current = mediaGeneration
        do {
            if !isRunning {
                do { try await observeTarget(on: conn, target: boundTarget) }
                catch {
                    guard connection === conn, current == mediaGeneration else { return }
                    return stopVoiceStart(.target)
                }
            }
            guard connection === conn, current == mediaGeneration, micEnabled, !Task.isCancelled else { return }
            guard authority?.isActive == true, voiceChoice.liveRoute(recording: route.recording) == route else {
                return stopVoiceStart(.confirmation)
            }
            guard voiceStartupTargetIsCurrent else { return stopVoiceStart(.target) }
            if let issue = voiceAccessBlocker() { return stopVoiceStart(issue) }
            let deviceSession = UUID()
            captureID = deviceSession
            let selectedUID = voiceChoice.selectedMicrophoneUID
            let selectedDeviceID: AudioDeviceID?
            if let selectedUID {
                guard let resolved = VoiceInputDeviceMonitor.inputDevice(forUID: selectedUID) else {
                    return stopVoiceStart(.device)
                }
                selectedDeviceID = resolved
                guard inputMonitor.start(targetDevice: {
                    VoiceInputDeviceMonitor.inputDevice(forUID: selectedUID)
                }, onInterruption: { [weak self] in
                    guard let self, self.captureID == deviceSession else { return }
                    self.endFailedVoice(VoiceInputDeviceMonitor.interruptionMessage)
                }) else {
                    return stopVoiceStart(.device)
                }
            } else {
                selectedDeviceID = nil
                guard inputMonitor.start(onInterruption: { [weak self] in
                    guard let self, self.captureID == deviceSession else { return }
                    self.endFailedVoice(VoiceInputDeviceMonitor.interruptionMessage)
                }) else {
                    return stopVoiceStart(.device)
                }
            }
            // The privacy indicator must be visible before capture. Confirm the
            // live session to the menu only after the engine starts successfully.
            companion.transition(to: .listening, text: "Starting microphone…")
            overlayController.show()
            overlayController.update(annotations: [], companion: companion)
            try overlayController.startWhileListening {
                try audio.startMicrophone(preferredDeviceID: selectedDeviceID) { [weak self] (chunk: AudioCaptureChunk) in
                    Task { @MainActor [weak self] in
                        await self?.deliverCapturedAudio(chunk, deviceSession: deviceSession)
                    }
                }
            }
            localVoicePause.startRecording()
            voiceStartupTarget = nil
            isLiveStreaming = true
            companion.transition(to: .listening, text: "Local \(route.modelTitle) · Listening")
            overlayController.update(annotations: annotationStore.items, companion: companion)
            statusLine = "Listening · Local \(route.modelTitle) · \(VoiceRoute.revision.prefix(8))"
            voiceWatch?.cancel()
            lastAudio = .now
            voiceWatch = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                    guard let self, self.captureID == deviceSession, let route = self.requestedVoice else { return }
                    if self.listeningWhileTakenOver, self.voiceHandoff == nil,
                       self.foreground() != self.boundTarget {
                        return self.setMicrophoneEnabled(false)
                    }
                    if self.voiceDraftBinding != nil && !self.voiceDraftPrivacyAllowed {
                        self.revokeVoiceDraftRecovery()
                    } else {
                        self.expireVoiceDraft(now: .now)
                    }
                    guard self.liveAudioIsCurrent(),
                          self.voiceChoice.liveRoute(recording: route.recording) == route else {
                        self.endFailedVoice("Voice interrupted. Start again or keep typing.")
                        return
                    }
                }
            }
        } catch {
            guard connection === conn, current == mediaGeneration else { return }
            throw error
        }
    }
}
