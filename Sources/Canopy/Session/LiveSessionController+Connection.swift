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
    // Do not share conversation state, reviews or undo history between clients.
    func detachSession() {
        editReviews = EditReviewAdmission()
        revokeVoiceDraftRecovery()
        clearLesson()
        endSharing()
        authority?.revoke()
        authority = nil
        takeoverDetector?.disarm()
        takeoverDetector?.stopLiveMonitor()
        takeoverDetector = nil
        connectionAttempt?.cancel()
        connectionAttempt = nil
        generation += 1
        observationGeneration += 1
        eventLoopTask?.cancel()
        eventLoopTask = nil
        let old = connection
        connection = nil
        plannerSwitch.disconnect()
        plannerSwitchSupported = false
        connectedMode = nil
        recordConnectedProviders([])
        executor = nil
        boundTarget = nil
        inputDriver.removeEscapeMonitors()
        connectionState = .disconnected
        Task { await old?.stopAndDisconnect() }
    }

    func ensureConnected(mode: BrainExecutionMode) async throws {
        beginSharingForTask()
        if let conn = connection, connectedMode == mode {
            guard await conn.state == .connected, connection === conn, authority?.isActive == true else {
                if connection === conn { emergencyStop(reason: "Session no longer active", interrupted: true) }
                throw CancellationError()
            }
            return
        }
        if let pending = connectionAttempt { return try await pending.value }
        connectionState = .connecting
        let current = generation
        let pending = Task { try await self.connect(mode: mode) }
        connectionAttempt = pending
        defer {
            if generation == current {
                connectionAttempt = nil
                if connection == nil { connectionState = .disconnected }
            }
        }
        try await pending.value
    }

    private func connect(mode: BrainExecutionMode) async throws {
        try Task.checkCancellation()
        let autoStart = defaults.object(forKey: "canopy.autoStartBrain") as? Bool ?? true
        guard !preferences.unreadable else {
            throw BrainProtocolError.invalidEnvelope("Pip couldn’t read your saved settings. Your choices were not changed.")
        }
        let legacyChain = preferences.value.providerChain
        let savedCap = defaults.double(forKey: "canopy.maxSpendUSD")
        let maxSpendUSD = savedCap > 0 ? savedCap : self.maxUSD
        let localOnly = plannerLocalOnly
        let integrationRaw = defaults.string(forKey: "canopy.integrationMode") ?? ""
        let integrationMode = BrainIntegrationMode(rawValue: integrationRaw) ?? .canopyUsesPlanner
        let savedRouteDigest = defaults.string(forKey: "canopy.savedRouteDigest")
        let selection = integrationMode == .canopyUsesPlanner && !external ? preferredPlannerModel : nil
        let preferred = selection.flatMap { permittedChain($0.providerSpec).isEmpty ? nil : $0 }
        let subscription = preferred.map(isSubscriptionModel) ?? false
        if let preferred, subscription, !isSupportedSubscriptionModel(preferred) {
            throw BrainProtocolError.invalidEnvelope("The selected subscription route is unavailable.")
        }
        if subscription && (!plannerCloudConsent || localOnly) {
            throw BrainProtocolError.invalidEnvelope("Enable subscription planner access or choose a model available in local-only mode")
        }
        let fallback = preferred.flatMap(effectiveFallback(for:))
        let selectedProviders = preferred.map { [$0.providerSpec, fallback?.providerSpec].compactMap { $0 } }
        let requested = selectedProviders?.joined(separator: ",") ?? selection?.providerSpec ?? legacyChain
        let providerChain = permittedChain(requested)
        let expectedDigest = !providerChain.isEmpty && providerChain == requested && savedRouteDigest?.isEmpty == false
            ? savedRouteDigest : nil
        let driveConsent = defaults.bool(forKey: "canopy.driveConsent")
        let confirmations = defaults.object(forKey: "canopy.confirmations") as? Bool ?? true

        if mode == .drive && !driveConsent {
            throw BrainProtocolError.invalidEnvelope("Drive consent is required")
        }
        let gate = LiveExecutionAuthority(mode: mode)
        let takeoverConfig = HumanTakeoverConfig(pointerTolerance: PointerTolerance(
            storedValue: defaults.object(forKey: PointerTolerance.defaultsKey)
        ))
        let detector = mode == .drive ? HumanTakeoverDetector(revoking: gate, config: takeoverConfig) { [weak self, weak gate] event in
            guard let gate else { return }
            Task { @MainActor in
                guard let self, self.authority === gate else { return }
                self.emergencyStop(reason: event.kind == .monitorUnavailable
                    ? "Drive stopped because input monitoring failed" : "Drive stopped by human input",
                    takeover: event.kind != .monitorUnavailable)
            }
        } : nil
        detector?.arm(initialCursor: CGEvent(source: nil)?.location)
        guard gate.admit(detector: detector) else {
            detector?.stopLiveMonitor()
            throw BrainProtocolError.invalidEnvelope("Drive requires an active input monitor. Check Input Monitoring permission.")
        }
        authority = gate
        takeoverDetector = detector
        defer {
            if authority === gate && connection == nil {
                gate.revoke()
                detector?.stopLiveMonitor()
                takeoverDetector = nil
                authority = nil
            }
        }

        if autoStart, let repoRoot = brainRoot ?? Self.locateRepoRoot() {
            let plan = try BrainProcessManager.makeLaunchPlan(
                repoRoot: repoRoot,
                host: "127.0.0.1",
                port: port,
                providerChain: providerChain,
                maxSpendUSD: maxSpendUSD,
                localOnly: localOnly,
                pythonExecutable: pythonExecutable,
                subscriptionAllowCloud: subscription,
                subscriptionAllowFallback: fallback != nil,
                subscriptionProviderBilling: subscription && preferred?.providerSpec ==
                    defaults.string(forKey: "canopy.providerManagedPlannerModel")
                    ? preferred?.routeID : nil
            )
            let brainAlreadyRunning = await processManager.isRunning
            let activePlan = await processManager.activePlan
            if needsManagedLaunch(running: brainAlreadyRunning, active: activePlan, requested: plan) {
                try Task.checkCancellation()
                try await processManager.start(plan: plan, secrets: keychain)
                try Task.checkCancellation()
                requiresFreshSetupPlan = false
            }
        }
        let ownerToken = await processManager.ownerToken

        try Task.checkCancellation()
        guard !requiresFreshSetupPlan, let ownerToken, !ownerToken.isEmpty, let plan = await processManager.activePlan,
              plan.providerChain == providerChain, plan.localOnly == localOnly else {
            throw BrainProtocolError.invalidEnvelope("Start Canopy's authenticated local brain")
        }
        guard gate.isActive else { throw CancellationError() }
        let conn = BrainConnection(url: plan.websocketURL, ownerToken: ownerToken, authority: gate)
        let deadline = ContinuousClock.now + .seconds(6)
        while true {
            try Task.checkCancellation()
            guard gate.isActive, await processManager.isRunning else {
                throw BrainProtocolError.invalidEnvelope("Local brain stopped before it was ready")
            }
            do {
                let revoked = drivePause.revoked
                try await conn.connect(
                    mode: mode, driveConsent: driveConsent, confirmations: confirmations,
                    reportTaskStarts: true, refreshVoice: true, lessons: !external, visualReview: !external,
                    micAuthorized: micEnabled,
                    screenAuthorized: screenCaptureEnabled, maxSpendUSD: maxSpendUSD,
                    localOnly: localOnly, integrationMode: integrationMode,
                    expectedRouteDigest: expectedDigest, expectedProviders: providerChain.split(separator: ",").map(String.init),
                    revokedTasks: revoked
                )
                drivePause.acknowledge(revoked)
                guard drivePause.revoked.isEmpty else {
                    await conn.stopAndDisconnect()
                    throw CancellationError()
                }
                break
            } catch {
                let failure = error as NSError
                let warmingUp = (failure.domain == NSURLErrorDomain &&
                    [NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost].contains(failure.code)) ||
                    (failure.domain == NSPOSIXErrorDomain &&
                     [Int(ECONNREFUSED), Int(ENOTCONN)].contains(failure.code))
                guard warmingUp, ContinuousClock.now < deadline else { throw error }
                try await Task.sleep(for: .milliseconds(120))
            }
        }
        let handshake = await conn.routeHandshake
        let supportsSwitch = await conn.supportsPlannerSwitch
        guard gate.isActive, !Task.isCancelled else {
            await conn.stopAndDisconnect()
            throw CancellationError()
        }
        if let handshake {
            recordConnectedProviders(handshake.providers)
            if let echoedCap = handshake.maxSpendUSD, echoedCap > 0 {
                self.maxUSD = echoedCap
            }
            if expectedDigest == nil, let digest = handshake.routeDigest, !digest.isEmpty {
                if !providerChain.isEmpty { preferences.update { $0.savedRouteDigest = digest } }
            }
        }
        executor = DesktopActionExecutor(ownerToken: ownerToken, authority: gate)
        connectedMode = mode
        self.connection = conn
        plannerSwitchSupported = supportsSwitch && !external && integrationMode == .canopyUsesPlanner
        self.connectionState = .connected

        if mode != .drive && defaults === UserDefaults.standard {
            inputDriver.installDoubleEscapeMonitor { [weak self] in
                self?.emergencyStop(reason: "Emergency Stop (Esc×2)")
            }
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
}
