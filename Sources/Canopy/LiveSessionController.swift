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
    @Published var statusLine: String = "Ready"
    @Published var spentUSD: Double = 0.0
    @Published var maxUSD: Double = 2.0
    @Published var redactionCount: Int = 0
    @Published var connectionState: BrainConnectionState = .disconnected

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
    private var liveRequested = false
    private var mediaGeneration = 0
    private var eventLoopTask: Task<Void, Never>?
    private var activeMode: BrainExecutionMode = .dryRun

    init() {
        let savedCap = UserDefaults.standard.double(forKey: "canopy.maxSpendUSD")
        if savedCap > 0 { self.maxUSD = savedCap }
    }

    func sendCommand(_ text: String, mode: BrainExecutionMode, liveEnabled: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isRunning else { return }
        selectMode(mode)
        isRunning = true
        statusLine = "Connecting to Canopy Brain…"

        let requestedGeneration = generation
        let requestedMedia = mediaGeneration
        Task { @MainActor in
            do {
                try await ensureConnected(mode: mode)
                guard requestedGeneration == generation, let conn = connection else { return }
                companion.transition(to: .thinking, text: trimmed)
                overlayController.show()
                overlayController.update(annotations: annotationStore.items, companion: companion)

                if liveEnabled && requestedMedia == mediaGeneration {
                    try await startLiveMedia()
                }
                guard requestedGeneration == generation else { return }
                if !isLiveStreaming {
                    try await observeTarget(on: conn)
                }
                guard requestedGeneration == generation else { return }
                statusLine = "Sent (\(mode.rawValue))"
                try await conn.sendTextRequest(trimmed)
            } catch {
                guard requestedGeneration == generation else { return }
                statusLine = "Brain error: \(error.localizedDescription)"
                companion.transition(to: .stopped, text: statusLine)
                overlayController.update(annotations: annotationStore.items, companion: companion)
                isRunning = false
            }
        }
    }

    func setLiveVoiceAndScreen(_ enabled: Bool, mode: BrainExecutionMode) {
        selectMode(mode)
        if !enabled {
            liveRequested = false
            mediaGeneration += 1
            isLiveStreaming = false
            audio.stop()
        }
        let current = generation
        let currentMedia = mediaGeneration
        Task { @MainActor in
            guard current == generation, currentMedia == mediaGeneration else { return }
            if enabled {
                do {
                    try await ensureConnected(mode: mode)
                    guard current == generation, currentMedia == mediaGeneration else { return }
                    try await startLiveMedia()
                } catch {
                    guard current == generation, currentMedia == mediaGeneration else { return }
                    isLiveStreaming = false
                    statusLine = "Live stream error: \(error.localizedDescription)"
                }
            } else {
                await stopLiveMedia()
            }
        }
    }

    func requestUndo() {
        Task { @MainActor in
            try? await connection?.sendUndoRequest()
            statusLine = "Undo requested"
        }
    }

    func emergencyStop(reason: String = "Stopped (Esc×2)") {
        generation += 1
        liveRequested = false
        mediaGeneration += 1
        connectionAttempt?.cancel()
        connectionAttempt = nil
        connectedMode = nil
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
        Task {
            await capturer.stop()
            await activeConn?.stopAndDisconnect()
        }
    }

    func shutdownOnQuit() {
        emergencyStop(reason: "Shutting down")
        Task {
            await processManager.stop()
        }
    }

    // MARK: - Private

    private func selectMode(_ mode: BrainExecutionMode) {
        if activeMode != mode { emergencyStop(reason: "Changing mode") }
        activeMode = mode
    }

    private func observeTarget(on conn: BrainConnection, refresh: Bool = false) async throws {
        guard let executor else { return }
        let target = refresh ? observedBundle : nil
        guard let observation = executor.observe(bundleID: target) else {
            observedBundle = nil
            try await conn.sendAXElements([])
            if !refresh && (activeMode == .drive || activeMode == .background) {
                throw BrainProtocolError.invalidEnvelope("Focus a supported application and enable Accessibility")
            }
            return
        }
        observedBundle = observation.bundleID
        try await conn.sendAXElements(observation.elements, activeApp: observation.bundleID)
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
        try await conn.connect(mode: mode, driveConsent: driveConsent, confirmations: confirmations)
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
        eventLoopTask?.cancel()
        eventLoopTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self, self.connection === conn, !Task.isCancelled else { break }
                await self.handleServerEvent(event)
            }
        }
    }

    private func startLiveMedia() async throws {
        guard !liveRequested, let conn = connection else { return }
        let current = mediaGeneration
        try await observeTarget(on: conn)
        guard connection === conn, current == mediaGeneration else { throw CancellationError() }
        liveRequested = true
        do {
            try await conn.setLive(true)
        } catch {
            liveRequested = false
            throw error
        }
    }

    // A missing speech provider must never leave the microphone running.
    private func beginCapture() async throws {
        guard liveRequested, !isLiveStreaming, let conn = connection else { return }
        let current = mediaGeneration
        isLiveStreaming = true
        companion.transition(to: .listening, text: "Live voice + screen")
        overlayController.show()
        overlayController.update(annotations: annotationStore.items, companion: companion)

        await capturer.start(intervalSeconds: 0.5) { seq, jpeg in
            try? await conn.sendScreenFrame(jpeg: jpeg, seq: seq)
        }

        guard connection === conn, current == mediaGeneration else { return }
        do {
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
        liveRequested = false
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

        case .execute(let action):
            await executeServerAction(action)

        case .taskUpdated(let status, let summary):
            statusLine = summary.isEmpty ? status : summary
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
            statusLine = "Error: \(msg)"
            isRunning = false

        case .disconnected:
            emergencyStop(reason: "Disconnected from Canopy Brain")
            connectionState = .disconnected
        }
    }

    private func executeServerAction(_ action: DesktopAction) async {
        guard let executor, let conn = connection, let sid = await conn.sessionID,
              connection === conn, !Task.isCancelled else { return }
        companion.transition(to: .acting, text: action.kind)
        overlayController.update(annotations: annotationStore.items, companion: companion)
        if activeMode == .drive && !UserDefaults.standard.bool(forKey: "canopy.driveConsent") {
            emergencyStop(reason: "Drive consent withdrawn")
            return
        }
        let result = await executor.execute(action, sessionID: sid, mode: activeMode)
        guard connection === conn, !Task.isCancelled else { return }
        do {
            try await observeTarget(on: conn, refresh: !(action.kind == "open" && result.verified))
            try await conn.sendActionResult(id: action.id, result: result)
        } catch {
            emergencyStop(reason: "Could not deliver verification")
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
