import AppKit
import CanopyBrainClient
import CanopyOverlay
import Foundation
import SwiftUI

/// End-to-end live macOS runtime coordinator connecting:
/// `BrainProcessManager` -> `BrainConnection` (WebSocket) -> `LiveScreenCapturer` (ScreenCaptureKit)
/// + `AudioCaptureStreamer` (AVAudioEngine) + `OverlayWindowController` + `LiveCGEventDriver` (Esc×2).
@MainActor
final class LiveSessionController: ObservableObject {
    @Published var isRunning: Bool = false
    @Published var isLiveStreaming: Bool = false
    @Published private(set) var activeMode: BrainExecutionMode = .dryRun
    @Published private(set) var liveEnabled = false
    @Published var statusLine: String = "Ready"
    @Published var spentUSD: Double = 0.0
    @Published var maxUSD: Double = 2.0
    @Published var redactionCount: Int = 0
    @Published var connectionState: BrainConnectionState = .disconnected

    private let reviewPanel = EditReviewPanel()
    private let processManager = BrainProcessManager()
    private var connection: BrainConnection?
    private let capturer = LiveScreenCapturer()
    private let audio = AudioCaptureStreamer()
    private let overlayController = OverlayWindowController()
    private let inputDriver = LiveCGEventDriver()
    private let keychain = KeychainStore()

    private var annotationStore = AnnotationStore()
    private var companion = CompanionModel()
    private var executor: DesktopActionExecutor?
    private var observedBundle: String?
    private var connectedMode: BrainExecutionMode?
    private var connectionAttempt: Task<Void, Error>?
    private var generation = 0
    private var taskStarted = false
    private var settlementTimeout: Task<Void, Never>?
    @Published private var interruption = ActionInterruption()
    var permitsLocalWorkflow: Bool {
        interruption.permitsLocalWorkflow(agentRunning: isRunning, liveEnabled: liveEnabled)
    }
    private let interruptedMessage = "An action may have changed the app. Check it, then submit a typed request to refresh only."
    private var mediaGeneration = 0
    private var observationGeneration = 0
    private var eventLoopTask: Task<Void, Never>?

    init() {
        let savedCap = UserDefaults.standard.double(forKey: "canopy.maxSpendUSD")
        if savedCap > 0 { self.maxUSD = savedCap }
    }

    func sendCommand(_ text: String, mode: BrainExecutionMode) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isRunning else { return }
        guard !interruption.draining else {
            statusLine = "Waiting for the interrupted desktop action to return. Check the app."
            return
        }
        guard interruption.permitsRequest else { return }
        selectMode(mode)
        if interruption.needsObservation && mode != .drive && mode != .background {
            statusLine = interruptedMessage
            return
        }
        isRunning = true
        statusLine = "Connecting to Canopy Brain…"

        let requestedGeneration = generation
        Task { @MainActor in
            do {
                try await ensureConnected(mode: mode)
                guard requestedGeneration == generation, let conn = connection else { return }
                companion.transition(to: .thinking, text: trimmed)
                overlayController.show()
                overlayController.update(annotations: annotationStore.items, companion: companion)

                guard !taskStarted, interruption.permitsRequest else { return }
                if interruption.needsObservation {
                    guard let target = interruption.recoveryTarget,
                          let observation = executor?.observeForRecovery(target, mode: mode) else {
                        statusLine = "Focus the interrupted window in " + (interruption.recoveryTarget?.bundleID ?? "the original app")
                            + " and retry the observation. No command sent."
                        isRunning = false
                        return
                    }
                    guard let id = interruption.beginRecovery() else { return }
                    statusLine = "Confirming recovery observation…"
                    settlementTimeout = Task { @MainActor [weak self] in
                        do { try await Task.sleep(for: .seconds(7)) } catch { return }
                        guard let self, self.generation == requestedGeneration, self.interruption.recoveryID == id else { return }
                        self.emergencyStop(reason: "Recovery observation not accepted")
                    }
                    try await conn.sendAXElements(observation.elements, activeApp: observation.bundleID, recoveryID: id)
                    guard await conn.executionSessionID != nil, requestedGeneration == generation,
                          connection === conn, !taskStarted, !Task.isCancelled else { return }
                    if interruption.recoveryProgress(id: id) { finishRecovery(observation.bundleID) }
                    return
                }
                try await observeTarget(on: conn, refresh: liveEnabled && activeMode == .background)
                guard requestedGeneration == generation, connection === conn, !taskStarted,
                      interruption.permitsRequest else { return }
                statusLine = "Sent (\(mode.rawValue))"
                try await conn.sendTextRequest(trimmed)
            } catch {
                guard requestedGeneration == generation else { return }
                if interruption.recoveryID != nil {
                    emergencyStop(reason: "Could not deliver recovery observation")
                    return
                }
                statusLine = "Brain error: \(error.localizedDescription)"
                companion.transition(to: .stopped, text: statusLine)
                overlayController.update(annotations: annotationStore.items, companion: companion)
                isRunning = taskStarted || !interruption.permitsRequest
            }
        }
    }

    private func finishRecovery(_ bundle: String) {
        settlementTimeout?.cancel()
        settlementTimeout = nil
        observedBundle = bundle
        statusLine = "App observed. No command sent. Check the result and issue a new instruction if needed."
        companion.transition(to: .idle, text: statusLine)
        overlayController.update(annotations: annotationStore.items, companion: companion)
        isRunning = false
    }

    func selectMode(_ mode: BrainExecutionMode) {
        guard mode != activeMode else { return }
        emergencyStop(reason: "Changing mode")
        activeMode = mode
    }

    func setLiveVoiceAndScreen(_ enabled: Bool) {
        guard enabled != liveEnabled else { return }
        guard enabled else {
            // Drop queued actions as well as stopping the microphone. A new
            // session is required before another desktop permit can be used.
            emergencyStop(reason: "Live voice and screen stopped")
            return
        }
        guard !isRunning, interruption.permitsRequest else { return }
        guard !interruption.needsObservation else { statusLine = interruptedMessage; return }
        liveEnabled = true
        let current = generation
        let currentMedia = mediaGeneration
        Task { @MainActor in
            guard current == generation, currentMedia == mediaGeneration else { return }
            do {
                try await ensureConnected(mode: activeMode)
                guard current == generation, currentMedia == mediaGeneration, let conn = connection else { return }
                try await observeTarget(on: conn)
                guard current == generation, currentMedia == mediaGeneration else { return }
                try await conn.setLive(true)
            } catch {
                guard current == generation, currentMedia == mediaGeneration else { return }
                emergencyStop(reason: "Live stream error: \(error.localizedDescription)")
            }
        }
    }

    func requestUndo() {
        guard !isRunning, interruption.permitsUndo, let conn = connection else { return }
        isRunning = true
        statusLine = "Undo requested"
        Task { @MainActor in
            guard connection === conn else { return }
            do { try await conn.sendUndoRequest() }
            catch {
                if connection === conn { emergencyStop(reason: "Could not request undo") }
            }
        }
    }

    func emergencyStop(reason: String = "Stopped (Esc×2)") {
        settlementTimeout?.cancel()
        settlementTimeout = nil
        interruption.stop()
        let reason = interruption.needsObservation ? interruptedMessage : reason
        generation += 1
        liveEnabled = false
        taskStarted = false
        mediaGeneration += 1
        connectionAttempt?.cancel()
        connectionAttempt = nil
        connectedMode = nil
        reviewPanel.dismiss()
        executor = nil
        observedBundle = nil
        eventLoopTask?.cancel()
        eventLoopTask = nil
        audio.stop()
        inputDriver.releaseAllHeldInputs()
        inputDriver.removeEscapeMonitors()
        annotationStore.clearAll()
        companion.transition(to: .stopped, text: reason)
        overlayController.update(annotations: [], companion: companion)
        overlayController.hide()
        isLiveStreaming = false
        isRunning = false
        statusLine = reason
        connectionState = .stopped

        let activeConn = connection
        connection = nil
        // A stalled capture shutdown must not delay retirement of socket sends.
        Task { await activeConn?.stopAndDisconnect() }
        Task { await capturer.stop() }
    }

    func shutdownOnQuit() {
        emergencyStop(reason: "Shutting down")
        Task {
            await processManager.stop()
        }
    }

    // MARK: - Private

    private func observeTarget(on conn: BrainConnection, refresh: Bool = false,
                               after actionID: String? = nil, voiceQuery: String? = nil) async throws {
        guard let executor else { throw CancellationError() }
        observationGeneration &+= 1
        let observationID = observationGeneration
        let mediaID = mediaGeneration
        let target = refresh ? observedBundle : nil
        if refresh && activeMode == .background && target == nil {
            throw BrainProtocolError.invalidEnvelope("Background target unavailable")
        }
        guard let observation = executor.observe(bundleID: target),
              activeMode != .drive || NSWorkspace.shared.frontmostApplication?.bundleIdentifier == observation.bundleID
        else {
            if let voiceQuery {
                try await conn.replyToVoiceQuery(voiceQuery, observation: nil)
                return
            }
            observedBundle = nil
            try await conn.sendAXElements([], after: actionID)
            if actionID == nil && (activeMode == .drive || activeMode == .background) {
                throw BrainProtocolError.invalidEnvelope("Focus a supported application and enable Accessibility")
            }
            return
        }
        observedBundle = observation.bundleID
        if voiceQuery == nil {
            try await conn.sendAXElements(observation.elements, activeApp: observation.bundleID, after: actionID)
        }
        // Recheck both the AX target and the user's sharing consent after
        // ScreenCaptureKit yields. Missing/unsafe captures leave this turn AX-only.
        guard connection === conn, isLiveStreaming, liveEnabled,
              mediaID == mediaGeneration, observationID == observationGeneration else { return }
        let scope = executor.captureScope()
        var frame: (seq: UInt32, jpeg: Data)?
        if let scope { frame = try? await capturer.captureOnce(scope: scope) }
        guard connection === conn, isLiveStreaming, liveEnabled, !Task.isCancelled,
              mediaID == mediaGeneration, observationID == observationGeneration else { return }
        let sameWindow = scope == nil || executor.captureScope() == scope
        if let voiceQuery {
            let sameTarget = sameWindow && (activeMode == .background ||
                NSWorkspace.shared.frontmostApplication?.bundleIdentifier == observation.bundleID)
            try await conn.replyToVoiceQuery(voiceQuery, observation: sameTarget ? observation : nil,
                                             frame: sameTarget ? frame : nil)
        } else if sameWindow, let frame {
            try await conn.sendScreenFrame(jpeg: frame.jpeg, seq: frame.seq)
        }
    }

    private func ensureConnected(mode: BrainExecutionMode) async throws {
        if let conn = connection, connectedMode == mode, await conn.state == .connected { return }
        if let pending = connectionAttempt { return try await pending.value }
        let current = generation
        let pending = Task { try await self.connect(mode: mode) }
        connectionAttempt = pending
        defer { if generation == current { connectionAttempt = nil } }
        try await pending.value
    }

    private func connect(mode: BrainExecutionMode) async throws {
        let autoStart = UserDefaults.standard.object(forKey: "canopy.autoStartBrain") as? Bool ?? true
        let providerChain = UserDefaults.standard.string(forKey: "canopy.providerChain") ?? "fake:demo"
        let driveConsent = UserDefaults.standard.bool(forKey: "canopy.driveConsent")
        let confirmations = UserDefaults.standard.object(forKey: "canopy.confirmations") as? Bool ?? true

        var ownerToken: String? = await processManager.ownerToken
        let brainAlreadyRunning = await processManager.isRunning
        if autoStart && !brainAlreadyRunning {
            if let repoRoot = Self.locateRepoRoot() {
                let plan = try BrainProcessManager.makeLaunchPlan(
                    repoRoot: repoRoot,
                    host: "127.0.0.1",
                    port: 8765,
                    providerChain: providerChain
                )
                try await processManager.start(plan: plan, secrets: keychain)
                ownerToken = await processManager.ownerToken
                try? await Task.sleep(for: .milliseconds(350))
            }
        }

        try Task.checkCancellation()
        guard let ownerToken, !ownerToken.isEmpty else {
            throw BrainProtocolError.invalidEnvelope("Start Canopy's authenticated local brain")
        }
        if mode == .drive && !driveConsent {
            throw BrainProtocolError.invalidEnvelope("Drive consent is required")
        }
        let conn = BrainConnection(ownerToken: ownerToken)
        try await conn.connect(mode: mode, driveConsent: driveConsent, confirmations: confirmations,
                               reportTaskStarts: true, refreshVoice: true)
        guard !Task.isCancelled else {
            await conn.stopAndDisconnect()
            throw CancellationError()
        }
        executor = DesktopActionExecutor(ownerToken: ownerToken)
        connectedMode = mode
        self.connection = conn
        self.connectionState = .connected

        inputDriver.installDoubleEscapeMonitor { [weak self] in
            self?.emergencyStop(reason: "Emergency Stop (Esc×2)")
        }

        let stream = await conn.eventStream()
        guard connection === conn, !Task.isCancelled else { return }
        eventLoopTask?.cancel()
        eventLoopTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self, self.connection === conn, !Task.isCancelled else { break }
                await self.handleServerEvent(event)
            }
        }
    }

    // A missing speech provider must never leave the microphone running.
    private func beginCapture() async throws {
        guard liveEnabled, !isLiveStreaming, let conn = connection else { return }
        let current = mediaGeneration
        isLiveStreaming = true
        companion.transition(to: .listening, text: "Live voice + screen")
        overlayController.show()
        overlayController.update(annotations: annotationStore.items, companion: companion)

        do {
            try await observeTarget(on: conn, refresh: true)
            guard connection === conn, current == mediaGeneration else { return }
            try audio.startMicrophone { [weak self] pcm, seq, rms in
                Task { @MainActor [weak self] in
                    guard let self, self.connection === conn, self.isLiveStreaming,
                          current == self.mediaGeneration else { return }
                    self.companion.updateAudioLevel(rms)
                    self.overlayController.update(annotations: self.annotationStore.items, companion: self.companion)
                    try? await conn.sendAudioPCM16(pcm, seq: seq)
                }
            }
        } catch {
            await stopLiveMedia()
            throw error
        }
    }

    private func stopLiveMedia(notifyBrain: Bool = true) async {
        let conn = connection
        liveEnabled = false
        mediaGeneration += 1
        isLiveStreaming = false
        audio.stop()
        await capturer.stop()
        if notifyBrain { try? await conn?.setLive(false) }
        companion.transition(to: .idle, text: "Canopy ready")
        overlayController.update(annotations: annotationStore.items, companion: companion)
    }

    private func handleServerEvent(_ event: BrainServerEvent) async {
        switch event {
        case .sessionCreated(let sid):
            statusLine = "Connected (\(sid.prefix(8)))"

        case .statusUpdate(let msg):
            if !msg.isEmpty {
                statusLine = msg
                companion.transition(to: .thinking, text: msg)
                overlayController.update(annotations: annotationStore.items, companion: companion)
            }

        case .drawAnnotation(let id, let kind, let x, let y, let w, let h, let label):
            let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            let rect = CGRect(
                x: x * screenFrame.width,
                y: y * screenFrame.height,
                width: max(24, w * screenFrame.width),
                height: max(24, h * screenFrame.height)
            )
            let mappedKind = AnnotationKind(rawValue: kind.lowercased()) ?? .circle
            let ann = ScreenAnnotation(id: id, kind: mappedKind, rect: rect, label: label)
            _ = annotationStore.add(ann)
            annotationStore.pruneExpired(now: Date().timeIntervalSince1970)
            companion.transition(to: .guiding, text: label ?? "Guiding")
            overlayController.show()
            overlayController.update(annotations: annotationStore.items, companion: companion)

        case .clearOverlay:
            annotationStore.clearAll()
            overlayController.update(annotations: [], companion: companion)

        case .voiceObservation(let requestID):
            guard let conn = connection, liveEnabled, isLiveStreaming, !taskStarted else { return }
            do {
                guard !isRunning, interruption.acceptLifecycle(event) else {
                    try await conn.replyToVoiceQuery(requestID, observation: nil)
                    return
                }
                isRunning = true
                statusLine = "Checking voice target…"
                try await observeTarget(on: conn, refresh: activeMode == .background, voiceQuery: requestID)
            } catch {
                if connection === conn { emergencyStop(reason: "Could not refresh the voice target") }
            }

        case .review(let review):
            guard taskStarted else { emergencyStop(reason: "Unexpected review request"); return }
            presentReview(review)

        case .execute(let action):
            guard taskStarted else { emergencyStop(reason: "Unexpected desktop action"); return }
            reviewPanel.dismiss()
            await executeServerAction(action)

        case .taskStarted(let mode, let target, _):
            guard interruption.acceptLifecycle(event) else {
                emergencyStop(reason: "Uncorrelated task start")
                return
            }
            guard !taskStarted, mode == activeMode, mode != .background || (target != nil && target == observedBundle) else {
                emergencyStop(reason: "Execution mode or background target changed")
                return
            }
            interruption.rememberTarget(executor?.recoveryTarget())
            taskStarted = true
            isRunning = true
            statusLine = "Working…"

        case .interruptedMutation:
            interruption.stop(serverReportedChange: true)
            emergencyStop(reason: interruptedMessage)

        case .taskUpdated(let status, let summary, let turn):
            guard let turn, interruption.acceptLifecycle(event) else { return }
            let current = generation
            settlementTimeout = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(7)) } catch { return }
                guard let self, self.generation == current, self.interruption.settlingTurn == turn else { return }
                self.emergencyStop(reason: "Task confirmation lost")
            }
            taskStarted = false
            reviewPanel.dismiss()
            executor?.clearReview()
            statusLine = summary.isEmpty ? status : summary
            isRunning = true

        case .recoveryAccepted(let id, let bundle):
            if interruption.recoveryProgress(id: id, acceptedBundle: bundle) { finishRecovery(bundle) }

        case .taskSettled:
            _ = interruption.acceptLifecycle(event)

        case .taskReady:
            guard interruption.acceptLifecycle(event) else { return }
            settlementTimeout?.cancel()
            settlementTimeout = nil
            isRunning = false
            companion.transition(to: isLiveStreaming ? .listening : .idle, text: statusLine)
            overlayController.update(annotations: annotationStore.items, companion: companion)

        case .budgetUpdate(let report):
            spentUSD = report.spentUSD
            maxUSD = report.maxUSD
            if report.remainingUSD <= 0 {
                emergencyStop(reason: "BudgetGuard cap reached")
            }

        case .privacyRedacted(let count):
            redactionCount += count

        case .liveState("listening"):
            do {
                try await beginCapture()
            } catch {
                statusLine = "Live stream error: \(error.localizedDescription)"
            }

        case .liveState("stopped"):
            await stopLiveMedia(notifyBrain: false)

        case .liveState:
            break

        case .voiceUnavailable(let message):
            await stopLiveMedia(notifyBrain: false)
            statusLine = message

        case .voiceOut(let pcm16, _):
            companion.transition(to: .speaking, text: "Speaking")
            overlayController.update(annotations: annotationStore.items, companion: companion)
            audio.playVoiceOut(pcm16: pcm16)

        case .error(let msg):
            if interruption.recoveryID != nil {
                emergencyStop(reason: "Recovery observation rejected")
                return
            }
            statusLine = "Error: \(msg)"
            // A rejected second command or bad packet does not finish the worker.
            isRunning = taskStarted || !interruption.permitsRequest

        case .disconnected:
            emergencyStop(reason: "Disconnected from Canopy Brain")
            connectionState = .disconnected
        }
    }

    private func presentReview(_ review: EditReview) {
        guard let executor, let conn = connection else { return }
        let reply: @MainActor (Bool) -> Void = { [weak self] approved in
            guard let self, self.connection === conn else { return }
            let enabled = UserDefaults.standard.object(forKey: "canopy.confirmations") as? Bool ?? true
            let fresh = approved && enabled ? executor.approveReview(review, mode: self.activeMode) : nil
            if fresh == nil { executor.clearReview() }
            self.statusLine = fresh == nil ? "Edit declined or target changed" : "Verifying reviewed edit…"
            Task {
                do { try await conn.replyToReview(review, approval: fresh) }
                catch {
                    if self.connection === conn { self.emergencyStop(reason: "Could not send edit decision") }
                }
            }
        }
        guard executor.beginReview(review, mode: activeMode) else { reply(false); return }
        statusLine = "Waiting for your review"
        isRunning = true
        reviewPanel.present(review, reply: reply)
    }

    private func executeServerAction(_ action: DesktopAction) async {
        guard let executor, let conn = connection, let sid = await conn.executionSessionID,
              connection === conn, !Task.isCancelled else { return }
        companion.transition(to: .acting, text: action.kind)
        overlayController.update(annotations: annotationStore.items, companion: companion)
        if activeMode == .drive && !UserDefaults.standard.bool(forKey: "canopy.driveConsent") {
            emergencyStop(reason: "Drive consent withdrawn")
            return
        }
        guard let ticket = interruption.begin(session: sid, command: action.id) else {
            emergencyStop(reason: interruptedMessage)
            return
        }
        if !["inspect", "verify", "wait"].contains(action.kind) {
            interruption.rememberTarget(executor.recoveryTarget(for: action))
        }
        let mode = activeMode
        let result = await conn.executeNative(sessionID: sid) {
            guard self.connection === conn, !Task.isCancelled else { return DesktopResult.interrupted }
            return await executor.execute(action, sessionID: sid, mode: mode)
        }
        interruption.returned(ticket)
        guard await conn.executionSessionID == sid, connection === conn, !Task.isCancelled else { return }
        do {
            try await observeTarget(on: conn, refresh: !(action.kind == "open" && result.verified),
                                    after: action.id)
            guard await conn.executionSessionID == sid, connection === conn, !Task.isCancelled else { return }
            try await conn.sendActionResult(id: action.id, result: result)
        } catch {
            if connection === conn { emergencyStop(reason: "Could not deliver verification") }
        }
    }

    private static func locateRepoRoot() -> URL? {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        if FileManager.default.fileExists(atPath: cwd.appendingPathComponent("brain/src/canopy_brain").path) {
            return cwd
        }
        let parent = Bundle.main.bundleURL.deletingLastPathComponent()
        for root in [parent, parent.deletingLastPathComponent()] {
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("brain/src/canopy_brain").path) {
                return root
            }
        }
        return nil
    }
}
