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
    private var permitGuard = LocalPermitGuard()
    private var eventLoopTask: Task<Void, Never>?
    private var activeMode: BrainExecutionMode = .dryRun

    init() {
        let savedCap = UserDefaults.standard.double(forKey: "canopy.maxSpendUSD")
        if savedCap > 0 { self.maxUSD = savedCap }
    }

    func sendCommand(_ text: String, mode: BrainExecutionMode, liveEnabled: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        activeMode = mode
        isRunning = true
        statusLine = "Connecting to Canopy Brain…"

        Task { @MainActor in
            do {
                try await ensureConnected(mode: mode)
                companion.transition(to: .thinking, text: trimmed)
                overlayController.show()
                overlayController.update(annotations: annotationStore.items, companion: companion)

                if liveEnabled {
                    try await startLiveMedia()
                }
                try await connection?.sendTextRequest(trimmed)
                statusLine = "Sent (\(mode.rawValue)): \(trimmed)"
            } catch {
                statusLine = "Brain error: \(error.localizedDescription)"
                companion.transition(to: .stopped, text: statusLine)
                overlayController.update(annotations: annotationStore.items, companion: companion)
                isRunning = false
            }
        }
    }

    func setLiveVoiceAndScreen(_ enabled: Bool, mode: BrainExecutionMode) {
        activeMode = mode
        Task { @MainActor in
            if enabled {
                do {
                    try await ensureConnected(mode: mode)
                    try await startLiveMedia()
                } catch {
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

    private func ensureConnected(mode: BrainExecutionMode) async throws {
        if let conn = connection, await conn.state == .connected {
            return
        }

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

        let conn = BrainConnection(
            url: URL(string: "ws://127.0.0.1:8765/v1/session")!,
            ownerToken: ownerToken
        )
        try await conn.connect(
            mode: mode,
            targetApp: nil,
            driveConsent: driveConsent,
            confirmations: confirmations
        )
        self.connection = conn
        self.connectionState = .connected

        inputDriver.installDoubleEscapeMonitor { [weak self] in
            self?.emergencyStop(reason: "Emergency Stop (Esc×2)")
        }

        let stream = await conn.eventStream()
        eventLoopTask?.cancel()
        eventLoopTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self else { break }
                await self.handleServerEvent(event)
            }
        }
    }

    private func startLiveMedia() async throws {
        guard !isLiveStreaming else { return }
        isLiveStreaming = true
        companion.transition(to: .listening, text: "Live voice + screen")
        overlayController.show()
        overlayController.update(annotations: annotationStore.items, companion: companion)

        let conn = self.connection
        await capturer.start(intervalSeconds: 0.5) { seq, jpeg in
            try? await conn?.sendScreenFrame(jpeg: jpeg, seq: seq)
        }

        try? audio.startMicrophone { [weak self] pcm, seq, rms in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.companion.updateAudioLevel(rms)
                self.overlayController.update(annotations: self.annotationStore.items, companion: self.companion)
            }
            Task {
                try? await conn?.sendAudioPCM16(pcm, seq: seq)
            }
        }
    }

    private func stopLiveMedia() async {
        isLiveStreaming = false
        audio.stop()
        await capturer.stop()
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

        case .actionCommand(let id, let kind, _, let text, let x, let y, let permit):
            await executeServerAction(id: id, kind: kind, text: text, x: x, y: y, permit: permit)

        case .budgetUpdate(let report):
            spentUSD = report.spentUSD
            maxUSD = report.maxUSD
            if report.remainingUSD <= 0 {
                emergencyStop(reason: "BudgetGuard cap reached")
            }

        case .privacyRedacted(let count):
            redactionCount += count

        case .voiceOut(let pcm16, _):
            companion.transition(to: .speaking, text: "Speaking")
            overlayController.update(annotations: annotationStore.items, companion: companion)
            audio.playVoiceOut(pcm16: pcm16)

        case .error(let msg):
            statusLine = "Error: \(msg)"
            isRunning = false

        case .disconnected:
            connectionState = .disconnected
            isRunning = false
            isLiveStreaming = false
        }
    }

    private func executeServerAction(
        id: String,
        kind: String,
        text: String?,
        x: Double?,
        y: Double?,
        permit: DispatchPermitToken?
    ) async {
        // Mode & permit verification before any mutation
        if activeMode == .dryRun || activeMode == .guide {
            try? await connection?.sendActionResult(id: id, ok: true, message: "[\(activeMode.rawValue)] previewed \(kind)")
            return
        }
        if let permit {
            let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "*"
            if case .failure(let err) = permitGuard.verifyAndConsume(permit, expectedTarget: frontBundle, now: Date().timeIntervalSince1970) {
                try? await connection?.sendActionResult(id: id, ok: false, message: "Permit rejected: \(err)")
                return
            }
        }

        let speedRaw = UserDefaults.standard.string(forKey: "canopy.cursorSpeed") ?? CursorSpeedPreset.normal.rawValue
        let speed = CursorSpeedPreset(rawValue: speedRaw) ?? .normal

        companion.transition(to: .acting, text: kind)
        overlayController.update(annotations: annotationStore.items, companion: companion)

        switch kind.lowercased() {
        case "click", "double_click":
            guard activeMode == .drive, let x, let y else {
                try? await connection?.sendActionResult(id: id, ok: false, message: "Click requires Drive mode and coordinates")
                return
            }
            await inputDriver.clickNormalized(nx: x, ny: y, doubleClick: kind.lowercased() == "double_click", speed: speed)
            try? await connection?.sendActionResult(id: id, ok: true, message: "Dispatched \(kind)")

        case "key", "chord":
            guard activeMode == .drive, let text else {
                try? await connection?.sendActionResult(id: id, ok: false, message: "Key chord requires Drive mode")
                return
            }
            let ok = inputDriver.sendChord(text)
            try? await connection?.sendActionResult(id: id, ok: ok, message: ok ? "Sent \(text)" : "Unmapped chord \(text)")

        case "type":
            guard activeMode == .drive, let text else {
                try? await connection?.sendActionResult(id: id, ok: false, message: "Type requires Drive mode")
                return
            }
            inputDriver.typeUnicode(text)
            try? await connection?.sendActionResult(id: id, ok: true, message: "Typed \(text.count) chars")

        default:
            try? await connection?.sendActionResult(id: id, ok: true, message: "Handled \(kind)")
        }
    }

    private static func locateRepoRoot() -> URL? {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        if FileManager.default.fileExists(atPath: cwd.appendingPathComponent("brain/src/canopy_brain").path) {
            return cwd
        }
        let bundleParent = Bundle.main.bundleURL.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: bundleParent.appendingPathComponent("brain/src/canopy_brain").path) {
            return bundleParent
        }
        return nil
    }
}
