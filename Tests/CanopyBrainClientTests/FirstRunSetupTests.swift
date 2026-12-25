import Foundation
import os
import Testing
@testable import CanopyBrainClient

@Suite("First-run setup (Section 5)")
struct FirstRunSetupTests {
    private static func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suiteName = "canopy.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    private static let fixedNow = Date(timeIntervalSince1970: 1_766_100_000)

    @MainActor
    private static func makeModel(
        permissions: PermissionSnapshot = PermissionSnapshot(
            screenRecording: false,
            accessibility: false,
            microphone: false,
            inputMonitoring: false,
            camera: false
        ),
        desktopFindings: [NonmutatingDesktopProbeFinding] = [
            NonmutatingDesktopProbeFinding(targetName: "Open TextEdit · left", message: "Moves or resizes the focused window.", blocked: false)
        ],
        helperOK: Bool = true,
        brokerOK: Bool = true,
        secretStore: InMemorySecretStore = InMemorySecretStore(),
        defaults: UserDefaults? = nil
    ) -> FirstRunSetupModel {
        let targetDefaults = defaults ?? makeIsolatedDefaults().0
        let deps = FirstRunDependencies(
            permissionProvider: { permissions },
            desktopPreflightProvider: { desktopFindings },
            helperCheckProvider: {
                helperOK
                    ? (true, "Helper verified", nil)
                    : (false, "Helper signature mismatch", "Re-sign helper and click Recheck All.")
            },
            brokerCheckProvider: {
                brokerOK
                    ? (true, "Broker healthy", nil)
                    : (false, "Broker lock unavailable", "Fix Writer directory permissions.")
            },
            routeProbeProvider: { _ in nil },
            now: { fixedNow }
        )
        return FirstRunSetupModel(
            defaults: targetDefaults,
            secretStore: secretStore,
            dependencies: deps
        )
    }

    // MARK: - Step 1: Typed Input Default, Independent Opt-Ins, AX vs Drive, Local Dry Run

    @Test @MainActor func permissionRefreshTracksChangesInAccessibilityReach() {
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let reach = OSAllocatedUnfairLock(initialState: AccessibilityReach.chosenApps)
        let deps = FirstRunDependencies(permissionProvider: {
            let current = reach.withLock { $0 }
            return PermissionSnapshot(screenRecording: false, accessibility: current != .none,
                                      microphone: false, inputMonitoring: false,
                                      accessibilityChosenAppsOnly: current == .chosenApps)
        })
        let model = FirstRunSetupModel(defaults: defaults, secretStore: InMemorySecretStore(), dependencies: deps)
        #expect(model.permissions.accessibilityChosenAppsOnly)
        reach.withLock { $0 = .allApps }
        model.updatePermissionsIfChanged()
        #expect(model.permissions.accessibility && !model.permissions.accessibilityChosenAppsOnly)
        reach.withLock { $0 = .none }
        model.updatePermissionsIfChanged()
        #expect(!model.permissions.accessibility && !model.permissions.accessibilityChosenAppsOnly)
    }

    @Test @MainActor func step1DefaultsToTypedInputNoMediaAndNoRemoteSharing() {
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = Self.makeModel(defaults: defaults)
        #expect(model.step == .inputAndConsent)
        #expect(model.inputPreferences.typedInputEnabled == true)
        #expect(model.inputPreferences.microphoneOptIn == false)
        #expect(model.inputPreferences.screenImagesOptIn == false)
        #expect(model.inputPreferences.cameraOptIn == false)
        #expect(model.inputPreferences.axReadOptIn == false)
        #expect(model.inputPreferences.inputAuthorityOptIn == false)
        #expect(model.inputPreferences.hasAnyMediaOptIn == false)
        #expect(model.noRemoteSharing == true)
    }

    @Test @MainActor func step1IndependentOptInsAndDeniedCapabilityLeavesUnrelatedModesUsable() {
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        // Microphone denied, while AX, Screen Recording, and Camera are granted.
        let perms = PermissionSnapshot(
            screenRecording: true,
            accessibility: true,
            microphone: false,
            inputMonitoring: false,
            camera: true
        )
        let model = Self.makeModel(permissions: perms, defaults: defaults)

        model.inputPreferences.microphoneOptIn = true
        #expect(model.inputPreferences.screenImagesOptIn == false)
        #expect(model.inputPreferences.cameraOptIn == false)

        model.inputPreferences.screenImagesOptIn = true
        model.inputPreferences.cameraOptIn = true
        model.inputPreferences.axReadOptIn = true

        let usability = model.modeUsability
        #expect(usability.dryRunUsable == true)
        #expect(usability.typedInputUsable == true)
        #expect(usability.axReadUsable == true)
        #expect(usability.guideUsable == true)
        #expect(usability.voiceUsable == false)
        #expect(usability.screenImagesUsable == true)
        #expect(usability.cameraUsable == true)
        #expect(usability.driveAuthorityUsable == false)
        #expect(usability.deniedCapabilities.contains("Microphone"))

        // AX read access alone must NOT grant Drive input authority.
        let mediaAuth = perms.mediaAuthorization
        #expect(mediaAuth.axOnlyAuthorized == true)
        #expect(mediaAuth.microphoneAuthorized == false)
        #expect(mediaAuth.cameraAuthorized == true)
    }

    @Test @MainActor func step1DryRunWorksWithoutPermissionsAndNeverGrantsLiveAuthority() {
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let allDenied = PermissionSnapshot(
            screenRecording: false,
            accessibility: false,
            microphone: false,
            inputMonitoring: false,
            camera: false
        )
        let model = Self.makeModel(permissions: allDenied, defaults: defaults)
        #expect(model.modeUsability.dryRunUsable == true)

        let result = model.runLocalDryRun()
        #expect(result.isSimulation == true)
        #expect(result.isLiveConnection == false)
        #expect(result.grantedLiveAuthority == false)
        #expect(result.connectionBadgeText.localizedCaseInsensitiveContains("simulation"))
        #expect(result.connectionBadgeText.localizedCaseInsensitiveContains("not a live connection"))

        let dryRunAuthority = LiveExecutionAuthority(mode: .dryRun)
        #expect(dryRunAuthority.admit(detector: nil) == true)
        #expect(dryRunAuthority.commitWrite() == false)
    }

    // MARK: - Step 2: Per-Role Routes, All 6 Readiness Badges, & Handshake Confirmation

    @Test @MainActor func decodesLegacyOfflineSimulationOwnershipAndCostBasis() throws {
        let decoder = JSONDecoder()
        let ownership = try decoder.decode(RouteOwnership.self, from: Data(#""Built-in offline simulation""#.utf8))
        let costBasis = try decoder.decode(RouteCostBasis.self, from: Data(#""$0.00 (offline simulation)""#.utf8))
        #expect(ownership == .noModel)
        #expect(costBasis == .zeroDirect)

        // Unrecognized values never fail decoding and never report free cost.
        let unknownOwnership = try decoder.decode(RouteOwnership.self, from: Data(#""Future provider type""#.utf8))
        #expect(unknownOwnership == .unknown)
        let unknownCost = try decoder.decode(
            RouteCostDetail.self,
            from: Data(#"{"basis":"Future billing tier","summary":"$0.00","inputPer1MTokensUSD":0,"outputPer1MTokensUSD":0}"#.utf8)
        )
        #expect(unknownCost.basis == .unpriceable)
        #expect(!unknownCost.isPriceable)
        #expect(unknownCost.summary == "Unknown cost")
        #expect(unknownCost.inputPer1MTokensUSD == nil && unknownCost.outputPer1MTokensUSD == nil)

        // Full saved Preferences record with legacy values stays readable and preserves settings.
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        var routes = RouteCatalog.defaultRoutes()
        routes[.planning] = RouteCatalog.geminiFlash(for: .planning)
        let encoder = JSONEncoder()
        let modernData = try encoder.encode(routes)
        let legacyString = String(decoding: modernData, as: UTF8.self)
            .replacingOccurrences(of: #""No model (this Mac)""#, with: #""Built-in offline simulation""#)
            .replacingOccurrences(of: #""$0.00 (direct commands)""#, with: #""$0.00 (offline simulation)""#)
        defaults.set(Data(legacyString.utf8), forKey: "canopy.roleRoutesJSON")
        defaults.set(7.5, forKey: "canopy.maxSpendUSD")
        defaults.set(false, forKey: "canopy.localOnly")
        defaults.set("gemini:gemini-2.5-flash", forKey: "canopy.preferredPlannerModel")

        let prefs = Preferences(defaults: defaults)
        #expect(!prefs.unreadable)
        #expect(prefs.effective.maxSpendUSD == 7.5)
        #expect(prefs.effective.localOnly == false)
        #expect(prefs.effective.preferredPlannerModel == "gemini:gemini-2.5-flash")

        let decodedRoutes = try decoder.decode([RouteRole: RoleRouteConfiguration].self, from: Data(legacyString.utf8))
        #expect(decodedRoutes[.verification]?.ownership == .noModel)
        #expect(decodedRoutes[.verification]?.costBasis.basis == .zeroDirect)
        #expect(decodedRoutes[.planning]?.providerSpec == "gemini:gemini-2.5-flash")

        // Unrecognized ownership in one route blocks only that route.
        let oneUnknownJSON = String(decoding: modernData, as: UTF8.self)
            .replacingOccurrences(of: #""No model (this Mac)""#, with: #""Future ownership kind""#)
        let oneUnknownDecoded = try decoder.decode([RouteRole: RoleRouteConfiguration].self, from: Data(oneUnknownJSON.utf8))
        let evaluated = RouteReadinessEvaluator.evaluate(
            route: oneUnknownDecoded[.verification]!,
            noRemoteSharing: true,
            integrationMode: .canopyUsesPlanner,
            permissions: PermissionSnapshot(screenRecording: false, accessibility: false, microphone: false, inputMonitoring: false, camera: false),
            microphoneOptIn: false,
            screenImagesOptIn: false,
            secretStore: InMemorySecretStore(),
            maxSpendUSD: 2.0
        )
        #expect(evaluated.readiness.status == .blocked)
        #expect(oneUnknownDecoded[.planning]?.providerSpec == "gemini:gemini-2.5-flash")
    }

    @Test @MainActor func step2CoversAllSixReadinessBadgesAndUnknownVersionDefault() throws {
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let secrets = InMemorySecretStore()
        let perms = PermissionSnapshot(
            screenRecording: true,
            accessibility: true,
            microphone: true,
            inputMonitoring: false,
            camera: false
        )
        let model = Self.makeModel(permissions: perms, secretStore: secrets, defaults: defaults)

        // 1. unconfigured (default vision route)
        let defaultVision = try #require(model.roleRoutes[.vision])
        #expect(defaultVision.readiness.status == .unconfigured)
        #expect(defaultVision.readiness.disclosedVersion == "unknown")

        // 2. degraded (no planning route)
        let defaultPlanning = try #require(model.roleRoutes[.planning])
        #expect(defaultPlanning.readiness.status == .degraded)
        #expect(defaultPlanning.endpoint.isEmpty && defaultPlanning.providerSpec.isEmpty)
        #expect(!defaultPlanning.supportsText && !defaultPlanning.supportsVision)
        #expect(defaultPlanning.ownership == .noModel)

        // 3. blocked (selecting remote Gemini while noRemoteSharing == true)
        model.selectRoute(RouteCatalog.geminiFlash(for: .planning), for: .planning)
        let blockedByPolicy = try #require(model.roleRoutes[.planning])
        #expect(blockedByPolicy.readiness.status == .blocked)
        #expect(blockedByPolicy.readiness.reason.contains("no-remote-sharing"))
        #expect(blockedByPolicy.effectiveFallbacks(noRemoteSharing: true).count == 1)
        #expect(!blockedByPolicy.expectedData.isEmpty)

        // Opt into remote sharing, still blocked because GEMINI_API_KEY is missing from Keychain.
        model.noRemoteSharing = false
        let blockedByKey = try #require(model.roleRoutes[.planning])
        #expect(blockedByKey.readiness.status == .blocked)
        #expect(blockedByKey.readiness.reason.contains("GEMINI_API_KEY"))

        // 4. availableForText (local text-only model on a vision-enabled task)
        model.noRemoteSharing = true
        model.inputPreferences.screenImagesOptIn = true
        model.selectRoute(RouteCatalog.ollamaLlamaText(for: .planning), for: .planning)
        let textOnly = try #require(model.roleRoutes[.planning])
        #expect(textOnly.readiness.status == .availableForText)
        #expect(textOnly.readiness.disclosedVersion == "unknown")

        // 5. availableForVision (VLM configured before live endpoint probe)
        model.selectRoute(RouteCatalog.ollamaQwenVL(for: .vision), for: .vision)
        let unprobedVision = try #require(model.roleRoutes[.vision])
        #expect(unprobedVision.readiness.status == .availableForVision)

        // 6. qualifiedForThisTask (VLM verified with probe, disclosed version, & screen opt-in)
        let probe = RouteProbeResult(
            isReachable: true,
            disclosedVersion: "ollama-0.6.2",
            supportsText: true,
            supportsVision: true,
            checkedAt: Self.fixedNow
        )
        model.applyProbeResult(probe, for: .vision)
        let qualifiedVision = try #require(model.roleRoutes[.vision])
        #expect(qualifiedVision.readiness.status == .qualifiedForThisTask)
        #expect(qualifiedVision.readiness.disclosedVersion == "ollama-0.6.2")
        #expect(qualifiedVision.readiness.checkedAt == Self.fixedNow)
    }

    @Test @MainActor func step2RouteChangesRequireNewHandshakeAndConfirmMatchingEcho() {
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = Self.makeModel(defaults: defaults)
        model.applyPreset(.localOllama)
        #expect(!model.handshakeState.isVerified)

        let digest = model.currentRouteDigest()
        let validEcho: [String: Any] = [
            "max_spend_usd": model.maxSpendUSD,
            "local_only": model.noRemoteSharing,
            "integration_mode": model.integrationMode.rawValue,
            "route_digest": digest,
            "providers": ["ollama:qwen2.5-vl"],
        ]
        let confirmed = model.confirmRunningBrainHandshake(echoData: validEcho, sessionID: "sess_local_1")
        #expect(confirmed.isVerified)
        #expect(defaults.string(forKey: "canopy.savedRouteDigest") == digest)

        // Changing maxSpendUSD invalidates saved digest and demands a new handshake.
        model.maxSpendUSD = 5.0
        #expect(!model.handshakeState.isVerified)
        #expect(defaults.string(forKey: "canopy.savedRouteDigest") == nil)

        // Stale digest echo is rejected.
        let staleResult = model.confirmRunningBrainHandshake(echoData: validEcho, sessionID: "sess_local_2")
        #expect(!staleResult.isVerified)
    }

    // MARK: - Step 3: Nonmutating Preflight Capability Checks & Recheck

    @Test @MainActor func step3NonmutatingPreflightChecksReportFixesAndSupportRecheck() {
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = OSAllocatedUnfairLock(initialState: (axGranted: false, helperValid: false))
        let deps = FirstRunDependencies(
            permissionProvider: {
                let ax = state.withLock { $0.axGranted }
                return PermissionSnapshot(
                    screenRecording: false,
                    accessibility: ax,
                    microphone: false,
                    inputMonitoring: false,
                    camera: false
                )
            },
            desktopPreflightProvider: {
                let ax = state.withLock { $0.axGranted }
                return [
                    NonmutatingDesktopProbeFinding(
                        targetName: "Read TextEdit",
                        message: ax ? "Reads a visible excerpt locally." : "Enable Accessibility for Canopy in System Settings before running.",
                        blocked: !ax
                    )
                ]
            },
            helperCheckProvider: {
                let valid = state.withLock { $0.helperValid }
                return valid
                    ? (true, "Helper signature valid", nil)
                    : (false, "Helper signature changed", "Recheck after re-signing.")
            },
            brokerCheckProvider: {
                (true, "Broker ownership verified", nil)
            },
            now: { Self.fixedNow }
        )

        let model = FirstRunSetupModel(defaults: defaults, secretStore: InMemorySecretStore(), dependencies: deps)
        model.inputPreferences.axReadOptIn = true

        let initialReport = model.runPreflightChecks()
        #expect(initialReport.isMutating == false)
        #expect(initialReport.requiredReviewedStepList == false)
        #expect(initialReport.hasBlockers == true)
        #expect(initialReport.items.contains { $0.category == .signedHelper && $0.status == .blocked && $0.actionableFix != nil })
        #expect(initialReport.items.contains { $0.category == .appAvailability && $0.status == .blocked })
        #expect(Set(initialReport.items.map(\.category)) == Set(PreflightCheckCategory.allCases))

        // Recheck after signature & Accessibility fixes.
        state.withLock {
            $0.axGranted = true
            $0.helperValid = true
        }
        let recheckReport = model.runPreflightChecks()
        #expect(recheckReport.hasBlockers == false)
        #expect(recheckReport.items.contains { $0.category == .signedHelper && $0.status == .passed })
        #expect(recheckReport.items.contains { $0.category == .appAvailability && $0.status == .passed })
    }

    // MARK: - Step 4: Guided Disposable-Target Practice & Truthful Simulation Labeling

    @Test @MainActor func step4PracticeFlowCoversGuideDriveStopVerifyUndoAndNeverLabelsSimulationAsLive() throws {
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = Self.makeModel(defaults: defaults)
        #expect(model.practiceState.canTrySupportedUndo == false)

        // 1. Practice Guide without modifying target or granting Drive.
        model.practiceGuideOnDisposableTarget()
        #expect(model.practiceState.practicedGuide == true)
        #expect(model.practiceState.driveGrantedSeparately == false)
        #expect(model.practiceState.currentContent == model.practiceState.initialContent)

        // 2. Grant Drive separately (still simulation because no live authenticated brain).
        model.grantDriveSeparatelyForPractice()
        #expect(model.practiceState.driveGrantedSeparately == true)
        #expect(model.practiceState.liveAuthorityActive == false)
        #expect(model.practiceState.connectionKind == .simulationDryRun)
        #expect(model.practiceState.connectionKind.isLiveConnection == false)

        // 3. Apply disposable change, trigger Stop/interrupt, verify change, try supported Undo.
        model.beginAndApplyDisposableChange()
        #expect(model.practiceState.appliedChange == true)
        #expect(model.practiceState.currentContent == model.practiceState.proposedContent)
        #expect(model.practiceState.canTrySupportedUndo == true)

        model.triggerStopInterruptDuringPractice()
        #expect(model.practiceState.triggeredStopInterrupt == true)
        #expect(model.practiceState.liveAuthorityActive == false)

        #expect(model.verifyDisposableChange() == true)
        #expect(model.practiceState.verifiedChange == true)

        #expect(model.trySupportedUndoOnDisposableTarget() == true)
        #expect(model.practiceState.triedSupportedUndo == true)
        #expect(model.practiceState.currentContent == model.practiceState.initialContent)
        #expect(model.practiceState.allMilestonesCompleted == true)

        // 4. Written readiness summary never claims simulation is a live connection.
        let summary = model.generateWrittenReadinessSummary()
        #expect(summary.contains("Simulation (Dry Run) — not a live connection"))
        #expect(!summary.contains("Authenticated Live Connection"))

        // 5. Persist stores compatible preferences.
        model.persist(to: defaults)
        #expect(defaults.bool(forKey: "canopy.localOnly") == true)
        #expect(defaults.string(forKey: "canopy.providerChain") == "")
        #expect(defaults.bool(forKey: "canopy.driveConsent") == false)

        // Undo cannot run again when content is already restored.
        #expect(model.practiceState.canTrySupportedUndo == false)
        #expect(model.trySupportedUndoOnDisposableTarget() == false)
    }

    @Test @MainActor func step1DeniedCameraLeavesVoiceScreenAndAXUsable() {
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let perms = PermissionSnapshot(
            screenRecording: true,
            accessibility: true,
            microphone: true,
            inputMonitoring: false,
            camera: false
        )
        let model = Self.makeModel(permissions: perms, defaults: defaults)
        model.inputPreferences.microphoneOptIn = true
        model.inputPreferences.screenImagesOptIn = true
        model.inputPreferences.cameraOptIn = true

        let usability = model.modeUsability
        #expect(usability.cameraUsable == false)
        #expect(usability.voiceUsable == true)
        #expect(usability.screenImagesUsable == true)
        #expect(usability.axReadUsable == true)
        #expect(usability.dryRunUsable == true)
        #expect(usability.deniedCapabilities == ["Camera"])
    }

    @Test @MainActor func step3RemoteTestPayloadRequiresExplicitCostConsent() throws {
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let secrets = InMemorySecretStore()
        try secrets.setSecret("sk-or-v1-test", for: "OPENROUTER_API_KEY")

        let model = Self.makeModel(secretStore: secrets, defaults: defaults)
        model.noRemoteSharing = false
        let openRouter = RouteCatalog.openRouterGPT41Mini(for: .planning)
        #expect(openRouter.aggregatorRoutingNote != nil)
        model.selectRoute(
            openRouter,
            for: .planning,
            probe: RouteProbeResult(isReachable: true, disclosedVersion: "2026-12", supportsText: true, supportsVision: true, checkedAt: Self.fixedNow)
        )

        // Without network cost consent, remote test payload stays paused (warning).
        let unconsented = model.runPreflightChecks()
        let planningItem = try #require(unconsented.items.first { $0.id == "model-planning" })
        #expect(planningItem.status == .warning)

        // With explicit consent, remote model check passes.
        model.consentedToTestPayloadNetworkCost = true
        let consented = model.runPreflightChecks()
        let planningConsented = try #require(consented.items.first { $0.id == "model-planning" })
        #expect(planningConsented.status == .passed)
    }

    @Test @MainActor func firstLaunchResumeSkipAndFinish() throws {
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(FirstRunSetupModel.shouldPresentSetup(defaults: defaults, hasPriorData: false))
        #expect(!FirstRunSetupModel.shouldPresentSetup(defaults: defaults, hasPriorData: true))
        let model = Self.makeModel(defaults: defaults)
        model.beginSetup(autoResume: true)
        #expect(defaults.data(forKey: Preferences.key) != nil)
        let allowed = Set([Preferences.key, "canopy.localOnly", "canopy.driveConsent", "canopy.confirmations",
                           "canopy.subscriptionAllowCloud", "canopy.integrationMode", "canopy.maxSpendUSD",
                           "canopy.providerChain"])
        #expect(Set(defaults.persistentDomain(forName: suite)?.keys.map { $0 } ?? []) == allowed)
        #expect(!defaults.bool(forKey: "canopy.driveConsent") && !defaults.bool(forKey: "canopy.subscriptionAllowCloud"))
        model.applyPreset(.localOllama)
        model.apiKeyInput = "unsaved-draft-marker"
        model.advance(skipping: true)
        #expect(model.page == .share)
        model.advance(skipping: true)
        #expect(model.page == .share)
        #expect(!model.finishSetup())
        #expect(!model.disclosureCovered)
        model.advance()
        model.advance(skipping: true)
        #expect(model.page == .permissions)
        model.advance()
        #expect(model.page == .voice)
        #expect(defaults.string(forKey: "canopy.providerChain") == "")
        let data = try #require(defaults.data(forKey: Preferences.key))
        #expect(!String(decoding: data, as: UTF8.self).contains("unsaved-draft-marker"))
        #expect(FirstRunSetupModel.shouldPresentSetup(defaults: defaults, hasPriorData: true))

        let resumed = Self.makeModel(defaults: defaults)
        resumed.beginSetup()
        #expect(resumed.page == .voice)
        #expect(resumed.disclosureCovered)
        #expect(resumed.currentRouteDigest() == model.currentRouteDigest())
        resumed.advance(skipping: true)
        #expect(resumed.page == .practice)
        resumed.back()
        resumed.back()
        #expect(resumed.page == .permissions)
        resumed.advance()
        resumed.advance()
        #expect(resumed.finishSetup())
        #expect(!resumed.finishSetup())
        #expect(defaults.string(forKey: "canopy.providerChain") == model.legacyProviderChainString)
        #expect(!FirstRunSetupModel.shouldPresentSetup(defaults: defaults, hasPriorData: false))
        let manual = Self.makeModel(defaults: defaults)
        manual.beginSetup()
        #expect(manual.page == .agent)
    }

    @Test @MainActor func changedRecipientRevokesAcknowledgmentAndCostConsent() {
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("existing", forKey: "canopy.savedRouteDigest")
        #expect(!FirstRunSetupModel.shouldPresentSetup(defaults: defaults, hasPriorData: false))
        for role in RouteRole.allCases {
            let model = Self.makeModel(defaults: defaults)
            model.beginSetup()
            model.applyPreset(.localOllama)
            model.advance()
            model.advance()
            model.advance()
            model.selectRoute(RouteCatalog.localWhisper(), for: .transcription)
            #expect(model.page == .voice)
            #expect(model.disclosureCovered)
            model.consentedToTestPayloadNetworkCost = true
            model.selectRoute(role == .transcription ? RouteCatalog.openAIWhisper() :
                                RouteCatalog.openRouterGPT41Mini(for: role), for: role)
            #expect(model.page == .share)
            #expect(!model.disclosureCovered)
            #expect(!model.consentedToTestPayloadNetworkCost)
            #expect(!model.finishSetup())
            #expect(defaults.string(forKey: "canopy.savedRouteDigest") == "existing")
            model.back()
        }
    }

    @Test @MainActor func staleDraftCannotRestoreRevokedDriveConsent() {
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "canopy.driveConsent")
        let model = Self.makeModel(defaults: defaults)
        model.beginSetup()
        for _ in 0..<4 { model.advance() }
        defaults.set(false, forKey: "canopy.driveConsent")
        #expect(!model.finishSetup())
        let reopened = Self.makeModel(defaults: defaults)
        reopened.beginSetup()
        #expect(reopened.page == .agent)
        #expect(!reopened.inputPreferences.inputAuthorityOptIn)
    }

    @Test @MainActor func reviewingSavedRemoteRouteDoesNotReadSecrets() {
        struct NoAccess: SecretStoring {
            func setSecret(_ value: String, for account: String) throws { Issue.record("Unexpected write") }
            func getSecret(for account: String) throws -> String? {
                Issue.record("Unexpected read")
                return nil
            }
            func deleteSecret(for account: String) throws { Issue.record("Unexpected delete") }
            func configuredAccounts(_ accounts: [String]) -> [String] {
                Issue.record("Unexpected lookup")
                return []
            }
        }
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let existing = Self.makeModel(defaults: defaults)
        existing.applyPreset(.geminiWithLocalFallback)
        existing.persist()
        let snapshot = existing.permissions
        let model = FirstRunSetupModel(defaults: defaults, secretStore: NoAccess(), checkStoredKeys: false,
                                       dependencies: FirstRunDependencies(permissionProvider: { snapshot }))
        model.beginSetup()
        model.refreshPermissions()
        model.advance()
        #expect(model.roleRoutes[.planning]?.readiness.reason.contains("not checked") == true)
        let report = model.runPreflightChecks()
        #expect(report.items.first { $0.category == .brokerOwnership }?.status == .warning)
    }

    @Test @MainActor func newerLegacyDraftRestoresExactProposalWithoutGrants() throws {
        struct Draft: Encodable {
            let autoResume = true
            let page: SetupPage
            let mode = BrainIntegrationMode.externalAgentUsesCanopy
            let localOnly = false
            let cap = 4.0
            var routes = RouteCatalog.defaultRoutes()
            let inputs = InputModalityPreferences(inputAuthorityOptIn: true)
        }
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = Preferences(defaults: defaults)
        for page in SetupPage.allCases {
            var old = Draft(page: page)
            old.routes[.vision] = RouteCatalog.geminiFlash(for: .vision)
            old.routes[.planning] = RouteCatalog.ollamaQwenVL(for: .planning)
            let json = String(decoding: try JSONEncoder().encode(old), as: UTF8.self)
                .replacingOccurrences(of: "qwen2.5-vl", with: "custom-local")
            defaults.set(Data(json.utf8), forKey: "canopy.setup.draft.v1")
            let store = Preferences(defaults: defaults)
            let model = Self.makeModel(defaults: defaults)
            model.beginSetup(preferences: store)
            #expect(model.page == page && model.integrationMode == old.mode)
            #expect(model.roleRoutes[.planning]?.providerSpec == "ollama:custom-local")
            #expect(model.roleRoutes[.vision]?.providerSpec == old.routes[.vision]?.providerSpec)
            #expect(!model.disclosureCovered && !model.finishSetup())
            #expect(store.value.localOnly && !store.value.driveConsent && store.value.providerChain.isEmpty)
        }
    }
}
