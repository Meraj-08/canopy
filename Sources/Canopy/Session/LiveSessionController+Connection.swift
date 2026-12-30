import AppKit
import Combine
import CryptoKit
import CanopyBrainClient
import CanopyOverlay
import CanopySpeech
import Foundation
import os
import SwiftUI

struct GeneralActionAccess {
    var drive, consent, localOwner, localTurn, localPlanner, unpaired: Bool
    var monitor, risk, approvals, outsideLesson, outsideWatch: Bool
    var localSession: Bool = true

    /// Match the helper's adaptive.clean and lesson.request entry prefixes.
    /// Only narrows the connection. The helper still validates the actual goal.
    static func startsLesson(_ text: String) -> Bool {
        let clean = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let prefix = #"^(?:(?:pip|canopy)[,.:! ]+)?(?:actually,? )?(?:please )?(?:teach me|show me how to|walk me through|guide me through)\b"#
        return clean.range(of: prefix, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Speech goes straight to the helper. Negotiate lessons before either
    /// media control starts so adding the microphone never drops a shared window.
    enum Media { case microphone, screen }

    static func needsTeachingConnection(idle: Bool, general: Bool, startingMedia: Media?, goal: String) -> Bool {
        _ = startingMedia
        return idle && general && startsLesson(goal)
    }

    enum Reuse: Equatable { case idle, ready, limited, stop }

    func reuse(general: Bool) -> Reuse {
        // Sharing and the microphone can be opened with no task at all.
        // They have no authority to execute a command.
        guard drive, localTurn else { return .idle }
        guard general else { return .limited }
        return allowed ? .ready : .stop
    }

    var sessionAllowed: Bool {
        drive && consent && localOwner && localSession && localPlanner && unpaired &&
            monitor && risk && approvals && outsideLesson && outsideWatch
    }

    var allowed: Bool {
        sessionAllowed && localTurn
    }
}

/// Act never starts unless Pip can notice the user taking over.
struct TakeoverListenerUnavailable: Error {}

extension LiveSessionController {
    /// Retire the previous socket before the caller captures its generation.
    func prepareForTeaching(startingMedia: GeneralActionAccess.Media? = nil, goal: String = "") {
        guard activeMode == .drive, GeneralActionAccess.needsTeachingConnection(
            idle: !isRunning && !nativeActionPending && currentTurn == nil && grant == nil,
            general: executor?.generalActions == true, startingMedia: startingMedia, goal: goal) else { return }
        detachSession()
    }

    func generalAccess(localOwner: Bool? = nil, reviewing: Bool = false) -> GeneralActionAccess {
        let effective = preferences.effective
        return GeneralActionAccess(
            drive: activeMode == .drive, consent: !preferences.unreadable && grantsStillCurrent && effective.driveConsent,
            // On reuse only an executor enabled after the authenticated reply qualifies.
            localOwner: localOwner ?? (connection != nil && executor?.generalActions == true),
            localTurn: !external && currentTurn != nil && grant != nil,
            localPlanner: effective.integration == BrainIntegrationMode.canopyUsesPlanner.rawValue,
            unpaired: staticMCPPairs.isEmpty && goalPort?.hasActivePairs != true,
            monitor: authority?.isActive == true && takeoverDetector?.isMonitoring == true && takeoverDetector?.isArmed == true,
            risk: DesktopActionExecutor.generalRiskReady,
            approvals: effective.confirmations &&
                (reviewing ? !NSScreen.screens.isEmpty : reviewPanel.canPresentAction),
            outsideLesson: lesson == nil && lessonResume == nil && !GeneralActionAccess.startsLesson(lastGoalText),
            outsideWatch: pipWatch.phase == .closed,
            localSession: !external)
    }

    private func explainLimitedDrive(mediaFirst: Bool = false) {
        let line = mediaFirst
            ? "This session started without a task. Pip can only use basic steps. Stop sharing and the microphone, then start a new task to enable typing and clicking."
            : "Pip is limited here. It can’t type or click outside the basic supported steps in this session."
        statusLine = line
        companion.transition(to: .thinking, text: line)
        if let currentTurn {
            conversations.recordStep(ConversationStep(id: "limited-drive", summary: line, verification: .refused),
                                     for: currentTurn.entryID)
        }
    }

    // Do not share conversation state, reviews or undo history between clients.
    func detachSession(preservingHistoryCheck: Bool = false) {
        if !preservingHistoryCheck { historyCheck = nil }
        clearStreamingReply()
        // A capture cannot move to another connection, even between tasks.
        if micEnabled || isLiveStreaming {
            return emergencyStop(reason: "Voice session closed.", interrupted: true)
        }
        detachSessionState(preservingHistoryCheck: preservingHistoryCheck)
    }

    // Only a confirmed controls-only reader may keep the capture while its
    // desktop session is detached. Its paused gate cannot post input.
    func retireTakeoverControls(_ source: BrainConnection, speech: TakeoverSpeech) {
        retiringVoice = RetiringVoice(connection: source, reader: eventLoopTask, speech: speech)
        takeoverSpeech = nil
        eventLoopTask = nil
        connection = nil
        authority = nil
        clearStreamingReply()
        detachSessionState(preservingHistoryCheck: false)
    }

    private func detachSessionState(preservingHistoryCheck: Bool) {
        stopPairedObservationWindow()
        editReviews = EditReviewAdmission()
        revokeVoiceDraftRecovery()
        clearLesson()
        endSharing()
        authority?.revoke()
        agentCursor.dismiss(.stopped)
        authority = nil
        takeoverDetector?.disarm()
        takeoverDetector?.stopLiveMonitor()
        takeoverDetector = nil
        connectionAttempt?.cancel()
        connectionAttempt = nil
        generation += 1
        observationGeneration += 1
        connectionHealth.reset()
        plannerSwitch.disconnect()
        localPlannerConnected = false
        liveViewUse.launched = false
        liveViewUse.connected = false
        connectedMode = nil
        recordConnectedProviders([])
        executor?.clearMailReview()
        executor = nil
        boundTarget = nil
        if retiringVoice != nil {
            registerEscapeMonitor { [weak self] in self?.doubleEscape(inputMs: $0) }
        } else {
            inputDriver.removeEscapeMonitors()
        }
        connectionState = .disconnected
        // A stopped queue can still settle its one notice on the originating socket.
        // No executor or writer survives, and a new request must connect afresh.
        if preservingHistoryCheck { retainHistorySocket(dismiss: false) }
        else { closeSessionSocket() }
    }

    func retainHistorySocket(dismiss: Bool) {
        guard let conn = connection else { return }
        conn.restrictToHistory()
        historyExpiry?.cancel()
        historyExpiry = Task { [weak self, weak conn] in
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            guard let conn else { return }
            guard let self else { return await conn.stopAndDisconnect() }
            self.expireHistoryCheck(on: conn)
        }
        if dismiss {
            Task { [weak self] in
                do { try await conn.dismissForHistory() }
                catch { self?.expireHistoryCheck(on: conn) }
            }
        }
    }

    func expireHistoryCheck(on conn: BrainConnection) {
        guard connection === conn, conn.isHistoryOnly else { return }
        if stoppedWrite != nil {
            statusLine = "Changes are still blocked. Type a request in Act to review the interrupted step."
        }
        closeSessionSocket()
    }

    func closeSessionSocket(preservingTask: Bool = false) {
        historyExpiry?.cancel()
        historyExpiry = nil
        checkingHistory = nil
        stoppedWrite = nil
        historyCheck = nil
        eventLoopTask?.cancel()
        eventLoopTask = nil
        let old = connection
        connection = nil
        Task.detached { await old?.stopAndDisconnect(preservingTask: preservingTask) }
    }

    private var grantsStillCurrent: Bool {
        let saved = preferences.value
        let effective = preferences.effective
        return saved.localPlannerConsent == effective.localPlannerConsent &&
            (!localPlannerConnected || (localPlannerChosen && effective.supportsLocalPlanner)) &&
            saved.localOnly == effective.localOnly && saved.driveConsent == effective.driveConsent &&
            saved.confirmations == effective.confirmations && saved.subscriptionAllowCloud == effective.subscriptionAllowCloud &&
            saved.providerManagedPlannerModel == effective.providerManagedPlannerModel &&
            saved.providerChain == effective.providerChain && saved.plannerFallback == effective.plannerFallback &&
            saved.preferredPlannerModel == effective.preferredPlannerModel
    }

    /// Media is enabled synchronously, before its startup task is scheduled.
    /// A typed turn can arrive before that task runs or while the helper starts.
    func initialNegotiation() -> GeneralActionNegotiation {
        GeneralActionNegotiation(external: external, liveEnabled: liveEnabled, hasTurn: currentTurn != nil)
    }

    /// A local planner can never work behind another app or downgrade to a limited handshake.
    func admitPlannerHandshake(_ native: DesktopActionExecutor, localPlanner: Bool, mode: BrainExecutionMode) -> Bool {
        guard localPlanner else { return true }
        native.worksBehind = false
        return native.generalActions && mode == .drive && !external &&
            localPlannerChosen && localPlannerRefusal(for: mode) == nil
    }

    func ensureConnected(mode: BrainExecutionMode) async throws {
        if claudeSDKSelected && (preferredPlannerModel?.providerSpec != Self.claudeSDKModel
            || plannerFallback != nil || external || plannerLocalOnly) {
            throw BrainProtocolError.invalidEnvelope(Self.claudeSDKDisconnectMessage)
        }
        if connection?.isHistoryOnly == true { closeSessionSocket() }
        if let refusal = localPlannerRefusal(for: mode) {
            if connection != nil || connectionAttempt != nil { plannerPrivacyChanged() }
            throw BrainProtocolError.invalidEnvelope(refusal)
        }
        if let routeRefusal { throw BrainProtocolError.invalidEnvelope(routeRefusal) }
        if !grantsStillCurrent {
            if connection != nil || connectionAttempt != nil { plannerPrivacyChanged() }
            _ = preferences.update { _ in }
            throw CancellationError()
        }
        if connection != nil, preferences.effective.maxSpendUSD < maxUSD {
            lowerLimit(to: preferences.effective.maxSpendUSD)
            throw CancellationError()
        }
        beginSharingForTask()
        if let conn = connection, connectedMode == mode {
            let socketState = await conn.state
            guard socketState == .connected, connection === conn, authority?.isActive == true, grantsStillCurrent else {
                if connection === conn {
                    emergencyStop(reason: "Session no longer active", interrupted: true,
                                  transportLost: socketState == .disconnected)
                }
                throw CancellationError()
            }
            let access = generalAccess()
            if localPlannerConnected && !access.sessionAllowed {
                emergencyStop(reason: "Local planning is no longer available.")
                throw CancellationError()
            }
            switch access.reuse(general: executor?.generalActions == true) {
            case .idle, .ready: break
            case .limited: explainLimitedDrive(mediaFirst: executor?.startedWithoutTask == true)
            case .stop:
                emergencyStop(reason: "Your approval changed. Pip can’t type or click in this session.")
                throw CancellationError()
            }
            return
        }
        if let pending = connectionAttempt { return try await pending.value }
        connectionState = .connecting
        let current = generation
        let initial = initialNegotiation()
        let healthAttempt = connectionHealth.beginAttempt()
        let pending = Task { try await self.connect(mode: mode, initial: initial, healthAttempt: healthAttempt) }
        connectionAttempt = pending
        defer {
            if generation == current {
                connectionAttempt = nil
                if connection == nil { connectionState = .disconnected }
            }
        }
        do { try await pending.value }
        catch {
            connectionHealth.end(healthAttempt)
            throw error
        }
    }

    func canInstallConnection(_ gate: LiveExecutionAuthority) -> Bool {
        authority === gate && gate.isActive && !Task.isCancelled && grantsStillCurrent
    }

    func configureHandoffInput(_ detector: HumanTakeoverDetector?, mode: BrainExecutionMode) {
        // Keep Esc×2 and monitor health live without taking ordinary clicks or
        // scrolls away from the user. A new task must explicitly reclaim input.
        if mode == .drive && voiceHandoff != nil { detector?.watch(.nothing) }
    }

    func configureSessionEscape(mode: BrainExecutionMode) {
        // Keep Guide's existing two-key sequence intact across a socket handoff.
        guard mode != .drive, voiceHandoff == nil else { return }
        registerEscapeMonitor { [weak self] inputMs in self?.doubleEscape(inputMs: inputMs) }
    }

    func handleTakeover(_ event: TakeoverEvent, gate: LiveExecutionAuthority) {
        // A second input can already be queued on the just-retired detector.
        discardInterruptedInk(from: gate)
        guard authority === gate else { return }
        if event.kind == .doubleEscape { return doubleEscape(inputMs: Double(event.timestampMs)) }
        if listeningWhileTakenOver { return setMicrophoneEnabled(false) }
        let takeover = event.kind != .monitorUnavailable
        emergencyStop(reason: event.kind == .monitorUnavailable
            ? "Canopy stopped because it could no longer notice your own clicks and keys."
            : event.inTargetApp ? "Canopy stopped because you used the app it was working in."
            : "Canopy stopped because you took over.",
            takeover: takeover,
            stopTiming: takeover ? .init(inputMs: Double(event.timestampMs)) : nil, keepListening: takeover)
    }

    private func connect(mode: BrainExecutionMode, initial: GeneralActionNegotiation, healthAttempt: UUID) async throws {
        try Task.checkCancellation()
        let autoStart = defaults.object(forKey: "canopy.autoStartBrain") as? Bool ?? true
        guard !preferences.unreadable else {
            throw BrainProtocolError.invalidEnvelope("Pip couldn’t read your saved settings. Your choices were not changed.")
        }
        let routes = plannerRoutes
        let localChoice = localPlannerChosen && mode == .drive && !external
        if let refusal = localPlannerRefusal(for: mode) { throw BrainProtocolError.invalidEnvelope(refusal) }
        let savedCap = preferences.effective.maxSpendUSD
        // Resume restores the checkpoint's budget in the helper. An ordinary
        // reconnect must carry even a reservation whose final report never arrived.
        if !drivePause.isResuming {
            previousSpendUSD = max(previousSpendUSD, spentUSD, committedUSD)
        }
        let offset = outsideTaskUSD
        let maxSpendUSD = savedCap - previousSpendUSD - offset
        guard maxSpendUSD > 0 else {
            taskView.blocker = .spendingLimit(Decimal(savedCap))
            throw BrainProtocolError.invalidEnvelope("You reached your spending limit.")
        }
        let localOnly = plannerLocalOnly
        let integrationRaw = preferences.effective.integration
        let integrationMode = BrainIntegrationMode(rawValue: integrationRaw) ?? .canopyUsesPlanner
        let separatePair = external && routes.personal != routes.paired
        let savedRouteDigest = separatePair ? preferences.effective.pairedRouteDigest : preferences.effective.savedRouteDigest
        let selection = external ? nil : routes.preferred
        let preferred = selection.flatMap { permittedChain($0.providerSpec).isEmpty ? nil : $0 }
        let subscription = preferred.map(isSubscriptionModel) ?? false
        if let preferred, subscription, !isSupportedSubscriptionModel(preferred) {
            throw BrainProtocolError.invalidEnvelope("The selected subscription route is unavailable.")
        }
        if subscription && (!plannerCloudConsent || localOnly) {
            throw BrainProtocolError.invalidEnvelope("Enable subscription planner access or choose a model available in local-only mode")
        }
        let fallback = preferred.flatMap(effectiveFallback(for:))
        let requested = routes.route(pairedRequest: external, useFallback: fallback != nil).joined(separator: ",")
        let providerChain = permittedChain(requested)
        let hosted = external || localOnly ? nil : preferences.effective.approvedHostedModel
        let sdk = claudeSDKSelected
        if sdk && (external || providerChain != Self.claudeSDKModel || localOnly) {
            throw BrainProtocolError.invalidEnvelope(Self.claudeSDKDisconnectMessage)
        }
        // The running helper holds a paused task's checkpoint. Turning live view on must not replace it.
        var resumingWithout = false
        if drivePause.isResuming, let held = await processManager.requestedPlan { resumingWithout = !held.usesLiveView }
        try Task.checkCancellation()
        let live = !localChoice && wantsLiveView && !resumingWithout
        // The digest covers a live view too, and the saved one is for a session without it.
        let expectedDigest = !live && savedCap == maxSpendUSD && !providerChain.isEmpty && providerChain == requested && savedRouteDigest?.isEmpty == false
            ? savedRouteDigest : nil
        let driveConsent = preferences.effective.driveConsent
        let confirmations = preferences.effective.confirmations

        if mode == .drive && !driveConsent {
            throw BrainProtocolError.invalidEnvelope("Pip needs your OK to use your pointer and keyboard.")
        }
        let controlsOnly = listeningWhileTakenOver
        let gate = LiveExecutionAuthority(mode: mode, controlsOnly: controlsOnly)
        let takeoverConfig = HumanTakeoverConfig(pointerTolerance: PointerTolerance(
            storedValue: defaults.object(forKey: PointerTolerance.defaultsKey)
        ))
        var detector = mode == .drive || mode == .background ? HumanTakeoverDetector(revoking: gate, config: takeoverConfig) { [weak self, weak gate] event in
            guard let gate else { return }
            Task { @MainActor in
                self?.handleTakeover(event, gate: gate)
            }
        } : nil
        detector?.arm(initialCursor: CGEvent(source: nil)?.location)
        configureHandoffInput(detector, mode: mode)
        if mode == .background { detector?.watch(backgroundSchedule.scope ?? .nothing) }
        guard gate.admit(detector: detector), !backgroundSchedule.running || detector?.isMonitoring == true else {
            gate.revoke()
            detector?.stopLiveMonitor()
            if !inputMonitoringAllowed() { taskView.blocker = .noInputMonitoring }
            throw TakeoverListenerUnavailable()
        }
        if mode == .background, detector?.isMonitoring != true {
            detector?.stopLiveMonitor()
            detector = nil
        }
        let watching = detector
        authority = gate
        takeoverDetector = watching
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
                subscriptionAllowFallback: subscription && fallback != nil,
                subscriptionProviderBilling: subscription && preferred?.providerSpec ==
                    preferences.effective.providerManagedPlannerModel
                    ? preferred?.routeID : nil,
                liveView: live
            )
            let brainAlreadyRunning = await processManager.isRunning
            // Compare what was asked for: the brain may be on another port because this one was busy.
            let runningPlan = await processManager.requestedPlan
            if needsManagedLaunch(running: brainAlreadyRunning, active: runningPlan, requested: plan) {
                try Task.checkCancellation()
                try await processManager.start(plan: plan, secrets: keychain, claudeSDK: sdk,
                    approvedHostedModel: hosted?.selection.providerSpec == providerChain ? hosted : nil)
                guard sdk == claudeSDKSelected else { throw CancellationError() }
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
        let conn: BrainConnection
        var negotiation = initial
        let deadline = ContinuousClock.now + .seconds(6)
        while true {
            let candidate = BrainConnection(url: plan.websocketURL, ownerToken: ownerToken, authority: gate)
            let localOwner = plan.isLoopbackHost && BrainProcessManager.isValidOwnerToken(ownerToken)
            var general = false
            var localPlanner = false
            while true {
                try Task.checkCancellation()
                guard gate.isActive, await processManager.isRunning else {
                    throw BrainProtocolError.invalidEnvelope("Local brain stopped before it was ready")
                }
                do {
                    let access = generalAccess(localOwner: localOwner)
                    general = !negotiation.limited && mode == .drive && driveConsent && confirmations &&
                        integrationMode == .canopyUsesPlanner && access.sessionAllowed
                    let request = try requestLocalPlanner(mode: mode, general: general, providers: providerChain,
                                                          launchedWithLiveView: plan.usesLiveView)
                    guard !localPlanner || request else { throw CancellationError() }
                    localPlanner = request
                    let revoked = drivePause.revoked
                    try await candidate.connect(
                        mode: mode, targetApp: backgroundSchedule.current?.target.bundle,
                        scopedBackground: backgroundSchedule.running,
                        driveConsent: driveConsent, confirmations: confirmations,
                        reportTaskStarts: true, refreshVoice: true,
                        productionE2EEvidence: productionE2EObserver != nil,
                        lessons: !external, visualReview: !external,
                        generalActions: general,
                        micAuthorized: micEnabled,
                        screenAuthorized: screenCaptureEnabled, maxSpendUSD: maxSpendUSD,
                        localOnly: localOnly, integrationMode: integrationMode,
                        expectedRouteDigest: expectedDigest, expectedProviders: providerChain.split(separator: ",").map(String.init),
                        trackReservations: !localOnly, liveView: live, localPlanner: localPlanner, revokedTasks: revoked,
                        privateHistory: conversations.isPrivate, historyControls: true
                    )
                    guard canInstallConnection(gate) else {
                        await candidate.stopAndDisconnect()
                        throw CancellationError()
                    }
                    drivePause.acknowledge(revoked)
                    guard drivePause.revoked.isEmpty else {
                        await candidate.stopAndDisconnect()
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
                    connectionHealth.retrying(healthAttempt)
                    try await Task.sleep(for: .milliseconds(120))
                }
            }
            let handshake = await candidate.routeHandshake
            let granted = await candidate.supportsGeneralActions
            let vision = await candidate.supportsContinuousVision
            let liveGranted = await candidate.supportsLiveView
            guard gate.isActive, !Task.isCancelled else {
                await candidate.stopAndDisconnect()
                throw CancellationError()
            }
            if !live, maxSpendUSD == savedCap, expectedDigest == nil, !providerChain.isEmpty, providerChain == requested,
               let digest = handshake?.routeDigest, !digest.isEmpty {
                preferences.update {
                    if separatePair { $0.pairedRouteDigest = digest }
                    else { $0.savedRouteDigest = digest }
                }
            }
            // A synchronous preferences observer can stop this connection during digest persistence.
            guard canInstallConnection(gate), routeRefusal == nil, plannerRoutes.providers == routes.providers,
                  preferences.effective.maxSpendUSD >= savedCap, !live || wantsLiveView else {
                await candidate.stopAndDisconnect()
                throw CancellationError()
            }
            let native = DesktopActionExecutor(ownerToken: ownerToken, authority: gate)
            native.actionPace = preferences.effective.actionPace
            setAgentCursorVisible(mode == .drive && preferences.effective.agentCursorVisible)
            applyAgentCursorPace(preferences.effective.actionPace)
            negotiation.configure(native,
                requested: general && generalAccess(localOwner: localOwner).sessionAllowed, granted: granted,
                paired: external || goalPort?.hasActivePairs == true, integration: integrationMode)
            guard admitPlannerHandshake(native, localPlanner: localPlanner, mode: mode) else {
                await candidate.stopAndDisconnect()
                throw CancellationError()
            }
            // A partial echo may already have enabled the general planner.
            // Never install a narrow executor on that session.
            if negotiation.retryLimited(requested: general, admitted: native.generalActions) {
                try await candidate.discardGeneralHandshake()
                guard canInstallConnection(gate) else { throw CancellationError() }
                continue
            }
            let checker = localOnly ? nil : handshake?.checkerCompany
            guard discloseChecker(checker, providers: handshake?.providers ?? []) else {
                await candidate.stopAndDisconnect()
                throw CancellationError()
            }
            recordConnectedProviders(handshake?.providers ?? [])
            checkerCompany = checker
            connectionOffsetUSD = offset
            self.maxUSD = min(savedCap, previousSpendUSD + offset + (handshake?.maxSpendUSD ?? maxSpendUSD))
            if mode == .drive && !native.generalActions { explainLimitedDrive(mediaFirst: negotiation.mediaFirst) }
            executor = controlsOnly ? nil : native
            continuousVision = !controlsOnly && vision && !external
            localPlannerConnected = localPlanner
            liveViewUse.launched = live
            liveViewUse.connected = liveGranted && continuousVision
            refreshNeedsPicture = false
            if !controlsOnly { native.connect(to: readGate) }
            connectedMode = mode
            conn = candidate
            self.connection = conn
            self.connectionState = .connected
            break
        }

        configureSessionEscape(mode: mode)

        let ping = await conn.transportHealthPing { [weak connectionHealth] in
            connectionHealth?.end(healthAttempt)
        }
        guard connection === conn, !Task.isCancelled else { return }
        if let ping { connectionHealth.connected(healthAttempt, ping: ping) }
        else { connectionHealth.end(healthAttempt) }
        await installEventReader(on: conn)
    }

    func installEventReader(on conn: BrainConnection) async {
        await conn.onDraftDecline { [weak self, weak conn] review in
            guard let self, let conn, self.connection === conn, self.authority === conn.authority,
                  self.isRunning, self.taskStarted, self.activeMode == .drive, self.correctionPhase == .idle,
                  let turn = self.currentTurn, !turn.uncertain, !turn.confirmedDraftDecline,
                  let comparison = self.executor?.currentDraftDecline(review, turn: turn.entryID, current: {
                      self.generalAccess(reviewing: true).allowed && self.targetIsCurrent
                  }) else { return }
            turn.confirmDraftDecline()
            self.stageDraftComparison(comparison, turn: turn)
        }
        let stream = await conn.eventStream(onHistory: { [weak self, weak conn] notice in
            guard let self, let conn, self.connection === conn else { return }
            self.receiveHistoryCheck(notice)
        }, onPause: { @MainActor [weak self, weak conn] in
            guard let conn, !conn.isHistoryOnly else { return }
            self?.beginLiveCorrection(on: conn)
        }, immediate: { @MainActor [weak self, weak conn] event in
            guard let conn, !conn.isHistoryOnly else { return }
            await self?.receiveDuringAction(event, on: conn)
        }, onStroke: { [weak self, weak conn] command, sequence, final, packets in
            guard let self, let conn, self.connection === conn, !conn.isHistoryOnly else { return }
            self.receiveStrokeTranscript(command: command, sequence: sequence, final: final, packets: packets)
        })
        guard connection === conn, !Task.isCancelled else { return }
        eventLoopTask?.cancel()
        eventLoopTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                if self.connection !== conn {
                    self.receiveRetiringVoice(event, on: conn)
                    if self.retiringVoice?.connection !== conn { break }
                    continue
                }
                if conn.isHistoryOnly {
                    if case .disconnected = event { self.expireHistoryCheck(on: conn) }
                    continue
                }
                await self.handleServerEvent(event)
            }
        }
    }
}
