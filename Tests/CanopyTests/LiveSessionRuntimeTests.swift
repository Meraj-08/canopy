import ApplicationServices
import CanopyBrainClient
import CanopyOverlay
import Foundation
import Testing
@testable import Canopy

@MainActor
struct LiveSessionRuntimeTests {
    private let domain = "CanopyRuntimeTests." + UUID().uuidString
    private var settings: UserDefaults { UserDefaults(suiteName: domain)! }

    @Test func lostV2PreferenceCannotReactivateDormantRoutes() throws {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        for lost in ["fake:demo", "malformed", "ollama:missing"] {
            defaults.removePersistentDomain(forName: domain)
            var record = Preferences.Record()
            record.localOnly = false
            record.preferredPlannerModel = lost
            record.providerChain = "openai:dormant"
            record.plannerFallback = "ollama:fallback"
            record.savedRouteDigest = "old"
            defaults.set(try JSONEncoder().encode(record), forKey: Preferences.key)
            defaults.set(false, forKey: "canopy.localOnly")
            defaults.set(lost, forKey: "canopy.preferredPlannerModel")
            defaults.set(record.providerChain, forKey: "canopy.providerChain")
            defaults.set(record.plannerFallback, forKey: "canopy.plannerFallback")
            defaults.set(record.savedRouteDigest, forKey: "canopy.savedRouteDigest")
            for pass in 0...2 {
                let prefs = Preferences(defaults: defaults, modelExists: { $0 != "ollama:missing" })
                let session = LiveSessionController(defaults: defaults, foreground: { nil })
                #expect(session.configuredProviderChain.isEmpty, "choice \(lost), reopen \(pass)")
                #expect(session.preferredPlannerModel == nil && session.plannerFallback == nil)
                #expect(session.connection == nil && !prefs.unreadable && !prefs.value.localOnly)
                #expect(prefs.value.savedRouteDigest == nil && prefs.value.providerChain.isEmpty)
                #expect(defaults.object(forKey: "canopy.savedRouteDigest") == nil)
                if pass == 0 { try #require(prefs.update { $0.maxSpendUSD = 1.25 }) }
                else { #expect(prefs.value.maxSpendUSD == 1.25) }
            }
        }
    }

    @Test func privacyBeforePreferencesInitialization() {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(1.0, forKey: "canopy.maxSpendUSD")
        for choice in [nil, false, true, nil] as [Bool?] {
            defaults.set(choice, forKey: "canopy.localOnly")
            let session = LiveSessionController(defaults: defaults, foreground: { nil })
            let view = CanopySettingsView(liveSession: session)
            let expected = choice ?? true
            #expect(Preferences.localOnly(defaults) == expected)
            #expect(view.localOnly == expected)
            #expect(session.plannerLocalOnly == expected)
            if expected { #expect(!session.writtenHintsAllowed) }
            #expect(defaults.object(forKey: Preferences.key) == nil)
        }
    }

    @Test func malformedBudgetStopsActiveWork() async {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.isRunning = true
        await session.handleServerEvent(.invalidBudget)
        #expect(!session.isRunning && session.costBasis == .unknown)
        #expect(session.statusLine.contains("spending limit"))
    }

    @Test func planBudgetRequiresTheSelectedAgreement() async throws {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        let spec = "codex-acp:fixture"
        defaults.set(false, forKey: "canopy.localOnly")
        defaults.set(true, forKey: "canopy.subscriptionAllowCloud")
        defaults.set(spec, forKey: "canopy.preferredPlannerModel")
        defaults.set(spec, forKey: "canopy.providerManagedPlannerModel")
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.connectedProviders = [spec]
        session.isRunning = true
        let message = #"{"type":"budget.report","data":{"calls":12,"input_tokens":40,"output_tokens":30,"spent_usd":0,"max_usd":0,"remaining_usd":0,"cost_basis":"plan, extra charges possible"}}"#
        let event = try #require(BrainServerEvent.parse(jsonString: message))
        await session.handleServerEvent(event)
        #expect(session.isRunning && session.costBasis == .managed)
        defaults.removeObject(forKey: "canopy.providerManagedPlannerModel")
        await session.handleServerEvent(event)
        #expect(!session.isRunning && session.costBasis == .unknown)
    }

    @Test func originalTextEditGoalRemainsACompoundComposerRequest() {
        let request = "Open TextEdit, create a new blank document, and type Canopy test."
        let draft = GoalDraft()
        draft.text = request
        #expect(draft.readyToSubmit(isPrivate: false))
        #expect(draft.text == request)
        #expect(LiveSessionController.isNewTextEditSubmission(request))
        #expect(!LiveSessionController.isNewTextEditSubmission("Open TextEdit"))
    }

    @Test func watchEntryRoutesBeforeBrainAcrossTheRolloutFlag() {
        typealias Route = LiveSessionController.WatchSubmission
        #expect(Route.classify(" Stop! ", mode: .dryRun, enabled: false) == .stopAll)
        #expect(Route.classify("रुको।", mode: .dryRun, enabled: false) == .stopAll)
        #expect(Route.classify("STOP  WATCHING", mode: .drive, enabled: false) == .stopWatch)
        #expect(Route.classify("Type the word stop.", mode: .drive, enabled: true) == nil)
        #expect(Route.classify("Open Calculator", mode: .drive, enabled: true) == nil)

        let request = "Tell me if this export fails."
        #expect(Route.classify(request, mode: .drive, enabled: true) ==
                .offer(.export, .failureOnly, .english))
        for text in [request, "Don’t stop watching", "Watch this"] {
            #expect(Route.classify(text, mode: .drive, enabled: false) ==
                    .explain("Use the Watch picker to choose a job and start watching."))
            #expect(Route.classify(text, mode: .dryRun, enabled: true) ==
                    .explain("Choose an active mode, then use the Watch picker to review and start watching."))
        }
    }

    @Test func reviewedTranscriptInPreviewNeverOpensAConnectionOrArmsWatch() {
        let session = LiveSessionController(defaults: settings, foreground: { nil })
        session.draft.text = "Watch this build."
        session.draft.reviewingVoice = true
        #expect(session.submitDraft())
        #expect(session.connectionState == .disconnected)
        #expect(!session.isRunning)
        #expect(session.pipWatch.phase == .closed)
        #expect(session.conversations.selectedConversation?.entries.last?.reply?.isEmpty == false)
    }

    @Test func queuedAudioFailureOnlyStopsTheOriginalActiveCapture() async {
        for afterSend in [nil, 7, 8] as [Int?] {
            for cancelled in [true, false] {
                var active: Int? = 7
                var sends = 0
                var stopped = false
                await LiveSessionController.sendCapturedAudio(generation: 7, activeGeneration: { active }, send: {
                    sends += 1
                    await Task.yield()
                    // nil represents reconciliation with a retained receipt socket.
                    active = afterSend
                    if cancelled { throw CancellationError() }
                    throw URLError(.networkConnectionLost)
                }, onFailure: { stopped = true })
                #expect(sends == 1)
                #expect(stopped == (afterSend == 7))
            }
        }
    }

    @Test func continuousVoiceClarificationStaysVisibleWithoutChangingTaskOrCapture() {
        let session = LiveSessionController(defaults: settings, foreground: { nil })
        defer { settings.removePersistentDomain(forName: domain) }
        let feedback = "Start with Canopy and repeat, or type your request."
        session.presentVoiceFeedback(feedback)
        #expect(session.statusLine != feedback)

        session.isLiveStreaming = true
        let previousState = session.companion.state
        let previousOutcome = session.companion.outcome
        session.presentVoiceFeedback(feedback)
        #expect(session.statusLine == feedback)
        #expect(session.companion.statusText == feedback)
        #expect(session.companion.state == previousState && session.companion.outcome == previousOutcome)
        #expect(session.isLiveStreaming && !session.isRunning)
        let activity = HUDActivity.resolve(companion: session.companion, liveMic: true)
        #expect(activity == .reply && !activity.hidesSessionDetails)
    }

    @Test func currentOfferRefusalLeavesExistingDraftAndStaleOffersAreSilent() {
        let session = LiveSessionController(defaults: settings, foreground: { nil })
        defer { settings.removePersistentDomain(forName: domain) }
        session.isLiveStreaming = true
        let recording = UUID()
        session.draft.text = "An unsent goal"
        let before = session.statusLine
        session.presentVoiceDraftOffer(.calculator, recording: UUID(), currentRecording: recording) {
            Issue.record("A stale recording must not check eligibility")
            return true
        }
        #expect(session.statusLine == before)

        session.presentVoiceDraftOffer(.calculator, recording: recording, currentRecording: recording) { true }
        #expect(session.voiceDraftReview.stage == .idle)
        #expect(session.draft.text == "An unsent goal")
        #expect(session.statusLine.contains("Repeat"))
        #expect(session.companion.statusText == session.statusLine)

        session.draft.text = ""
        session.presentVoiceDraftOffer(.calculator, recording: recording, currentRecording: recording) { false }
        #expect(session.voiceDraftReview.stage == .idle)
        #expect(session.draft.text.isEmpty && session.statusLine.contains("Repeat"))
    }

    @Test func drivePreservesWrittenRetryWithoutStagingASuggestion() {
        let session = LiveSessionController(defaults: settings, foreground: { nil })
        defer { settings.removePersistentDomain(forName: domain) }
        session.selectMode(.drive)
        session.isLiveStreaming = true
        let recording = UUID()
        session.presentVoiceDraftOffer(.calculator, recording: recording, currentRecording: recording) {
            Issue.record("Drive must leave suggestion review disabled")
            return true
        }
        #expect(session.voiceDraftReview.stage == .idle && session.draft.text.isEmpty)
        #expect(session.statusLine.contains("Repeat"))
        #expect(session.companion.statusText == session.statusLine)
    }

    @Test func expiryDiscardSupersessionAndStopRemoveTheVoiceOffer() {
        let session = LiveSessionController(defaults: settings, foreground: { nil })
        defer { settings.removePersistentDomain(forName: domain) }
        session.isLiveStreaming = true
        let recording = UUID()
        func offer() {
            session.presentVoiceDraftOffer(.calculator, recording: recording, currentRecording: recording) { true }
            #expect(session.voiceDraftReview.stage == .available)
            #expect(session.draft.text.isEmpty && session.statusLine.contains("suggestion"))
        }

        offer()
        session.expireVoiceDraft(now: ContinuousClock.now.advanced(by: .seconds(21)))
        #expect(session.voiceDraftReview.stage == .idle && session.statusLine.contains("Repeat"))
        #expect(session.companion.statusText == session.statusLine)

        offer()
        session.discardVoiceDraft()
        #expect(session.voiceDraftReview.stage == .idle && session.statusLine.contains("Repeat"))
        #expect(session.companion.statusText == session.statusLine)

        offer()
        session.updateVoiceFeedback("Try a quieter spot.")
        #expect(session.voiceDraftReview.stage == .idle && session.statusLine == "Try a quieter spot.")
        #expect(session.companion.statusText == session.statusLine)

        offer()
        session.emergencyStop(reason: "Stopped")
        #expect(session.voiceDraftReview.stage == .idle && session.statusLine == "Stopped")
        #expect(!session.isLiveStreaming && session.draft.text.isEmpty)
    }

    @Test func noModelReflectsSelectedPlannerWithoutPromotingTheMode() {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set("fake:demo", forKey: "canopy.providerChain")
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        #expect(session.plannerModelTitle == "No planner configured")
        session.selectPlannerModel(PlannerModelSelection(providerSpec: "ollama:local"))
        #expect(session.plannerModelTitle != "No planner configured")
        #expect(session.activeMode == .dryRun)
        session.selectPlannerModel(nil)
        #expect(session.plannerModelTitle == "No planner configured")
        #expect(!session.liveEnabled && !session.isRunning)
    }

    @Test func consentAndTargetAreRequiredBeforeReservingOrConnecting() {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(false, forKey: "canopy.driveConsent")
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.setHUDVisible(true)
        session.sendCommand("Open Calculator", mode: .drive)
        #expect(session.statusLine.contains("consent"))
        #expect(HUDActivity.resolve(companion: session.companion) == .blocked)
        defaults.set(true, forKey: "canopy.driveConsent")
        for mode in [BrainExecutionMode.drive, .guide, .background] {
            session.sendCommand("Open Calculator", mode: mode)
            #expect(session.statusLine.contains("outside Canopy"))
            #expect(session.connectionState == .disconnected && !session.isRunning)
            #expect(session.lastGoalText.isEmpty)
        }
    }

    @Test func hideRevokesQueuedWorkAndPreventsLateRestarts() async {
        let manager = BrainProcessManager()
        let session = LiveSessionController(defaults: settings, foreground: { nil }, processManager: manager)
        session.setHUDVisible(true)
        session.sendCommand("  draft  ", mode: .dryRun)
        #expect(session.companion.state == .thinking && session.isRunning)
        session.setHUDVisible(false)
        session.setMicrophoneEnabled(true)
        session.setScreenCaptureEnabled(true)
        session.sendCommand("hidden command", mode: .dryRun)
        await Task.yield()
        #expect(session.lastGoalText == "draft")
        #expect(session.companion.state == .stopped)
        #expect(session.connectionState == .stopped)
        #expect(!session.isRunning && !session.liveEnabled)
        #expect(await manager.ownerToken == nil)
        session.setHUDVisible(true)
        #expect(!session.isRunning && !session.liveEnabled)
        #expect(session.statusLine == "Ready" && session.companion.state == .idle)
        #expect(session.connectionState == .stopped)
    }

    @Test func reopeningKeepsAnUnresolvedWriteWarning() {
        let session = LiveSessionController(defaults: settings, foreground: { nil })
        session.setHUDVisible(false)
        let warning = "Canopy hidden. A desktop change may have occurred. Check the target."
        session.statusLine = warning
        session.setHUDVisible(true)
        #expect(session.statusLine == warning)
        #expect(session.companion.state == .stopped)
    }

    @Test func rejectsSelfPrivateAppsAndWindowOrProcessSubstitution() throws {
        #expect(DesktopTarget(pid: getpid(), bundle: "example.app", window: nil) == nil)
        #expect(DesktopTarget(pid: 101, bundle: "dev.canopy.Canopy", window: nil) == nil)
        #expect(DesktopTarget(pid: 101, bundle: "com.apple.Passwords", window: nil) == nil)
        let a = AXUIElementCreateApplication(101)
        let b = AXUIElementCreateSystemWide()
        let submitted = try #require(DesktopTarget(pid: 101, bundle: "example.app", window: a))
        #expect(submitted != DesktopTarget(pid: 102, bundle: "example.app", window: a))
        #expect(submitted != DesktopTarget(pid: 101, bundle: "example.app", window: b))
        #expect(submitted != DesktopTarget(pid: 101, bundle: "other.app", window: a))
    }

    @Test func fakePlannerReceiptCannotMasqueradeAsVerifiedWork() {
        let fake = #"{"type":"task.updated","data":{"route":"planner","provider":"fake:demo","task":{"status":"completed","summary":"Sent!"}}}"#
        guard case .taskUpdated(let status, let summary) = BrainServerEvent.parse(jsonString: fake) else {
            Issue.record("Missing demo preview")
            return
        }
        #expect(status == "preview" && summary.contains("Demo planner") && !summary.contains("Sent!"))
        let live = fake.replacingOccurrences(of: "fake:demo", with: "ollama:local")
        #expect(BrainServerEvent.parse(jsonString: live) == .taskUpdated(status: "completed", summary: "Sent!"))
    }

    @Test func retiredPreferenceDoesNotActivateDormantCloudChain() throws {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set("openai:older", forKey: "canopy.providerChain")
        defaults.set("fake:demo", forKey: "canopy.preferredPlannerModel")
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        let plan = try BrainProcessManager.makeLaunchPlan(
            repoRoot: .temporaryDirectory, providerChain: session.configuredProviderChain)
        #expect(session.preferredPlannerModel == nil)
        #expect(!plan.arguments.contains("--provider"))
        #expect(defaults.string(forKey: "canopy.providerChain") == "openai:older")
        #expect(defaults.string(forKey: "canopy.preferredPlannerModel") == "fake:demo")
    }

    @Test func savedChainsReachLaunchWithoutRewritingSettings() throws {
        let cases: [(String?, String)] = [
            (nil, ""), ("fake:demo", ""), ("fake:demo,ollama:x", ""),
            ("fake:demo,openai:x", ""), ("fake:demo,codex-acp:plan", ""),
            (" fake:demo ,unknown:x,lmstudio:m,openai:paid,vllm:v", ""),
            ("fake:demo,ollama:x,openai:paid", ""),
            ("ollama:real,openai:custom", "ollama:real,openai:custom")
        ]
        for (saved, expected) in cases {
            let suite = UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            if let saved { defaults.set(saved, forKey: "canopy.providerChain") }
            let session = LiveSessionController(defaults: defaults, foreground: { nil })
            let plan = try BrainProcessManager.makeLaunchPlan(
                repoRoot: .temporaryDirectory, providerChain: session.configuredProviderChain)
            #expect(session.preferredPlannerModel == nil)
            #expect(plan.providerChain == expected, "saved chain \(saved ?? "none")")
            #expect(!plan.arguments.contains { $0.contains("fake:") })
            if expected.isEmpty {
                #expect(!plan.arguments.contains("--provider"))
                #expect(session.plannerModelTitle == "No planner configured")
                let menu = MenuBarRecipientDisclosure.from(liveSession: session, defaults: defaults)
                #expect(menu.headline == "No planner configured")
                #expect(menu.plannerLabel == "None configured")
            } else {
                let flag = try #require(plan.arguments.firstIndex(of: "--provider"))
                #expect(plan.arguments[flag + 1] == expected)
            }
            #expect(defaults.string(forKey: "canopy.providerChain") == saved)
        }
    }

    // Opt in with an explicit Python 3.11+ venv containing the brain dependencies.
    // The real local server runs the worktree's sources. No AX, media or writer grant.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"] != nil))
    func authenticatedOfflineHUDRoundTrip() async throws {
        try await exerciseHUD(chain: "ollama:hud-fixture")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"] != nil))
    func authenticatedRetiredPlannerStillRunsDirectCommands() async throws {
        try await exerciseHUD(chain: "fake:demo", preference: "fake:demo")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"] != nil))
    func retiredPrimaryDoesNotPromoteDormantRoutes() async throws {
        for localOnly: Bool? in [nil, true, false] {
            try await exerciseHUD(chain: "fake:demo,openai:x", localOnly: localOnly)
        }
        try await exerciseHUD(chain: "fake:demo,ollama:x", localOnly: nil)
        try await exerciseHUD(chain: "fake:demo,ollama:x,openai:x", localOnly: false)
        try await exerciseHUD(chain: "fake:demo,openai:x", preference: "ollama:hud-fixture")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"] != nil))
    func retiredPreferenceStaysDisconnectedAfterMigration() async throws {
        try await exerciseHUD(chain: "openai:x", preference: "fake:demo", localOnly: false, migrate: true)
        try await exerciseHUD(chain: "ollama:x", preference: "fake:demo", localOnly: nil, migrate: true)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"] != nil))
    func explicitChoiceAfterMigration() async throws {
        try await exerciseHUD(chain: "openai:x", preference: "fake:demo", migrate: true, reselect: true)
        try await exerciseHUD(chain: "fake:demo,openai:x", preference: "ollama:hud-fixture", migrate: true)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"] != nil))
    func missingLocalModelNeverStartsDormantCloud() async throws {
        try await exerciseHUD(chain: "openai:dormant", preference: "ollama:hud-missing", localOnly: false)
    }

    private func exerciseHUD(chain: String, preference: String? = nil, localOnly: Bool? = true,
                             migrate: Bool = false, reselect: Bool = false) async throws {
        let missing = preference == "ollama:hud-missing"
        let withPlanner = reselect || (preference ?? chain) == "ollama:hud-fixture"
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(chain, forKey: "canopy.providerChain")
        if let preference { defaults.set(preference, forKey: "canopy.preferredPlannerModel") }
        if !withPlanner && !missing { defaults.set("old-digest", forKey: "canopy.savedRouteDigest") }
        if let localOnly { defaults.set(localOnly, forKey: "canopy.localOnly") }
        defaults.set(true, forKey: "canopy.autoStartBrain")
        if missing {
            for _ in 0..<2 {
                let delegate = CanopyAppDelegate(defaults: defaults, hasPriorData: true)
                let early = delegate.liveSession
                try #require(early.preferredPlannerModel?.providerSpec == preference)
                try #require(early.configuredProviderChain.isEmpty && early.connection == nil)
                #expect(defaults.string(forKey: "canopy.providerChain") == chain)
            }
        }
        if migrate {
            defaults.set("fixture", forKey: "canopy.unrelated")
            let store = Preferences(defaults: defaults)
            try #require(!store.unreadable && store.value.providerChain.isEmpty)
            try #require(defaults.object(forKey: "canopy.savedRouteDigest") == nil)
            let initial = preference == "fake:demo" ? nil : preference
            try #require(store.value.preferredPlannerModel == initial)
            let saved = store.update { $0.maxSpendUSD = 1.25 }
            try #require(saved)
            for _ in 0..<2 {
                let reopened = Preferences(defaults: defaults)
                try #require(!reopened.unreadable && reopened.value.providerChain.isEmpty)
                try #require(reopened.value.preferredPlannerModel == initial)
                #expect(reopened.value.maxSpendUSD == 1.25)
                #expect(reopened.value.localOnly == (localOnly ?? true))
                #expect(defaults.string(forKey: "canopy.unrelated") == "fixture")
            }
            if reselect {
                let selected = store.update { $0.preferredPlannerModel = "ollama:hud-fixture" }
                try #require(selected)
                try #require(Preferences(defaults: defaults).value.preferredPlannerModel == "ollama:hud-fixture")
            }
        }
        let manager = BrainProcessManager()
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let python = try #require(ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"])
        let scratch = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let wrapper = scratch.appending(path: "python")
        let launcher = """
        #!/bin/sh
        python='\(python.replacingOccurrences(of: "'", with: "'\\''"))'
        if [ "$1" = -m ] && [ "$2" = canopy_brain.cli ]; then
            shift 2
            export CANOPY_HUD_MARKER="$(dirname "$0")/missing"
            exec "$python" Tests/Fixtures/hud_planner.py "$@"
        fi
        exec "$python" "$@"
        """
        try Data(launcher.utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        var samples = 0
        let session = LiveSessionController(defaults: defaults, foreground: {
            samples += 1
            return samples == 1 ? DesktopTarget(pid: 999999, bundle: "example.app", window: nil) : nil
        }, processManager: manager,
            brainRoot: root, pythonExecutable: (withPlanner || missing) ? wrapper.path : python,
            port: Int.random(in: 49152...65535))
        session.setHUDVisible(true)
        if migrate {
            let plan = await manager.requestedPlan
            #expect(session.connection == nil && session.connectionState == .disconnected && plan == nil)
            #expect(session.plannerLocalOnly == (localOnly ?? true))
        }
        func submit(_ text: String) async throws {
            session.draft.load(text)
            try #require(session.submitDraft())
            #expect(!session.submitDraft())
            #expect(session.draft.text.isEmpty && session.activeRequest == text)
            let deadline = ContinuousClock.now + .seconds(15)
            while session.isRunning && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(!session.isRunning && session.connectionState == .connected, "\(session.statusLine)")
            #expect(session.companion.statusText == session.statusLine)
            #expect(session.verifiedActions.isEmpty && session.unresolvedActions.isEmpty)
        }
        do {
            try await submit("Open Calculator")
            #expect(samples >= 2)
            #expect(session.statusLine.contains("Target changed"))
            #expect(HUDActivity.resolve(companion: session.companion) == .blocked)
            let launch = try #require(await manager.requestedPlan)
            #expect(defaults.string(forKey: "canopy.providerChain") == (migrate ? "" : chain))
            let expectedPreference = migrate ? (withPlanner ? "ollama:hud-fixture" : nil) : preference
            #expect(defaults.string(forKey: "canopy.preferredPlannerModel") == expectedPreference)
            #expect(!launch.arguments.contains { $0.contains("openai:") })
            if missing {
                try #require(launch.providerChain == "ollama:hud-missing" && !launch.localOnly)
                try #require(session.connectedProviders == ["ollama:hud-missing"])
                try await submit("Explain the structure of this example project")
                #expect(FileManager.default.fileExists(atPath: scratch.appending(path: "missing").path))
                #expect(session.connectedProviders == ["ollama:hud-missing"])
                #expect(await manager.requestedPlan == launch)
                #expect(session.preferredPlannerModel?.providerSpec == preference)
            } else if withPlanner {
                try #require(launch.providerChain == "ollama:hud-fixture")
                try await submit("Explain the structure of this example project")
                #expect(session.statusLine.contains("Preview only: 3 command"))
                #expect(HUDActivity.resolve(companion: session.companion) == .idle)
                #expect(session.connectedProviders == ["ollama:hud-fixture"])
            } else {
                // Do not submit a non-direct request unless the signed session has no providers.
                try #require(session.connectedProviders.isEmpty && launch.providerChain.isEmpty)
                try #require(!launch.arguments.contains("--provider"))
                #expect(session.preferredPlannerModel == nil)
                if migrate {
                    let handshake = await session.connection?.routeHandshake
                    let digest = try #require(handshake?.routeDigest)
                    #expect(!digest.isEmpty && digest != "old-digest")
                    #expect(defaults.string(forKey: "canopy.savedRouteDigest") == digest)
                } else {
                    #expect(defaults.string(forKey: "canopy.savedRouteDigest") == "old-digest")
                }
                try await submit("Explain the structure of this example project")
                #expect(session.statusLine.contains("needs a model"))
                #expect(HUDActivity.resolve(companion: session.companion) == .blocked)
            }
            try await submit(withPlanner ? "Open Calculator" : "Open Notes")
            #expect(session.statusLine.contains("Preview only: 2 command"))
            #expect(HUDActivity.resolve(companion: session.companion) == .idle)
            #expect(!session.statusLine.contains("Demo planner"))
            #expect(!session.liveEnabled)
            let entries = try #require(session.conversations.selectedConversation?.entries)
            if missing {
                try #require(entries.count == 3)
                #expect([ConversationEntry.Status.blocked, .failed].contains(entries[1].status), "\(entries[1].status)")
                #expect(entries.last?.status == .preview)
            } else if withPlanner {
                #expect(entries.map(\.status) == [.failed, .preview, .preview])
                #expect(entries[1].reply?.contains("Preview only: 3 command") == true)
            } else {
                #expect(entries.map(\.status) == [.failed, .blocked, .preview])
            }
            #expect(entries.last?.reply == session.statusLine)
            #expect(session.activeRequest == nil)
        } catch {
            session.emergencyStop()
            await manager.stop()
            throw error
        }
        session.emergencyStop()
        await manager.stop()
        #expect(session.connectionState == .stopped && session.companion.state == .stopped)
        #expect(await manager.isRunning == false)
    }
}
