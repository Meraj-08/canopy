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
        pendingAppChoice = nil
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
        connectedProviders = []
        executor = nil
        boundTarget = nil
        inputDriver.removeEscapeMonitors()
        connectionState = .disconnected
        Task { await old?.stopAndDisconnect() }
    }

    func ensureConnected(mode: BrainExecutionMode) async throws {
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

    func launchChain(integration: BrainIntegrationMode, selected: [String]?) -> String {
        guard integration == .canopyUsesPlanner, !external else { return "" }
        return selected?.joined(separator: ",") ?? configuredProviderChain
    }

    func prepareManagedConnection(_ plan: BrainLaunchPlan, autoStart: Bool) async throws {
        guard !plan.mixesSubscriptionRoutes else { throw BrainProcessError.mixedSubscriptionRoutes }
        let running = await processManager.isRunning
        let previous = await processManager.requestedPlan
        if !needsManagedLaunch(running: running, active: previous, requested: plan) {
            if try await processManager.credentialsMatch(plan: plan, secrets: keychain) { return }
            try Task.checkCancellation()
            writtenHints.cancel()
            revokeTextChoice()
            requiresFreshSetupPlan = true
            if !autoStart { await processManager.stop() }
        }
        guard autoStart else { throw BrainProtocolError.invalidEnvelope("Restart the local Brain") }
        try Task.checkCancellation()
        try await processManager.start(plan: plan, secrets: keychain)
        try Task.checkCancellation()
        requiresFreshSetupPlan = false
    }

    private func connect(mode: BrainExecutionMode) async throws {
        try Task.checkCancellation()
        await credentialShutdown?.value
        try Task.checkCancellation()
        let autoStart = defaults.object(forKey: "canopy.autoStartBrain") as? Bool ?? true
        let savedCap = defaults.double(forKey: "canopy.maxSpendUSD")
        let maxSpendUSD = savedCap > 0 ? savedCap : self.maxUSD
        let localOnly = Preferences.localOnly(defaults)
        let integrationRaw = defaults.string(forKey: "canopy.integrationMode") ?? ""
        let integrationMode = BrainIntegrationMode(rawValue: integrationRaw) ?? .canopyUsesPlanner
        let savedRouteDigest = defaults.string(forKey: "canopy.savedRouteDigest")
        let preferred = integrationMode == .canopyUsesPlanner && !external ? preferredPlannerModel : nil
        let subscription = preferred.map(isSubscriptionModel) ?? false
        if let preferred, subscription, !isSupportedSubscriptionModel(preferred) {
            throw BrainProtocolError.invalidEnvelope("The selected subscription route is unavailable.")
        }
        if subscription && (!plannerCloudConsent || localOnly) {
            throw BrainProtocolError.invalidEnvelope("Enable subscription planner access or choose a model available in local-only mode")
        }
        let fallback = preferred.flatMap(effectiveFallback(for:))
        let selectedProviders = preferred.map { [$0.providerSpec, fallback?.providerSpec].compactMap { $0 } }
        let providerChain = launchChain(integration: integrationMode, selected: selectedProviders)
        // A digest pinned to a retired route cannot match the filtered chain.
        // Pin the exact provider echo instead, without updating the saved configuration.
        let migrated = preferred == nil && ["canopy.providerChain", "canopy.preferredPlannerModel"].contains { key in
            (defaults.string(forKey: key) ?? "").split(separator: ",")
                .contains { PlannerModelSelection.isRetired(String($0)) }
        }
        let expectedDigest = !migrated && savedRouteDigest?.isEmpty == false ? savedRouteDigest : nil
        let expectedProviders = selectedProviders ?? (migrated || providerChain.isEmpty
            ? providerChain.split(separator: ",").map(String.init) : nil)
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
            try await prepareManagedConnection(plan, autoStart: true)
        } else if let requested = await processManager.requestedPlan,
                  requested.providerChain == providerChain, requested.localOnly == localOnly {
            try await prepareManagedConnection(requested, autoStart: false)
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
                    generalActions: !external && lesson == nil,
                    micAuthorized: micEnabled,
                    screenAuthorized: screenCaptureEnabled, maxSpendUSD: maxSpendUSD,
                    localOnly: localOnly, integrationMode: integrationMode,
                    expectedRouteDigest: expectedDigest, expectedProviders: expectedProviders, revokedTasks: revoked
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
            connectedProviders = handshake.providers
            if let echoedCap = handshake.maxSpendUSD, echoedCap > 0 {
                self.maxUSD = echoedCap
            }
            if !migrated, expectedDigest == nil, let digest = handshake.routeDigest, !digest.isEmpty {
                defaults.set(digest, forKey: "canopy.savedRouteDigest")
            }
        }
        let granted = await conn.supportsGeneralActions
        let general = DesktopActionExecutor.allowsGeneralActions(requested: !external && lesson == nil,
            granted: granted, paired: external, integration: integrationMode)
        guard gate.isActive, !Task.isCancelled else {
            await conn.stopAndDisconnect()
            throw CancellationError()
        }
        executor = DesktopActionExecutor(ownerToken: ownerToken, authority: gate)
        executor?.generalActions = general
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

    static func locateRepoRoot() -> URL? {
        let parent = Bundle.main.bundleURL.deletingLastPathComponent()
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let roots = [Bundle.main.resourceURL, parent, parent.deletingLastPathComponent(), cwd]
        for root in roots.compactMap({ $0 }) {
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("brain/src/canopy_brain/cli.py").path) {
                return root
            }
        }
        return nil
    }
}
