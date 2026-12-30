import ApplicationServices
@testable import CanopyBrainClient
import CanopyOverlay
import CoreVideo
import Foundation
import ScreenCaptureKit
import Testing
@testable import Canopy

@MainActor
struct LiveSessionRuntimeTests {
    private let domain = "CanopyRuntimeTests." + UUID().uuidString
    private var settings: UserDefaults { UserDefaults(suiteName: domain)! }

    @Test func originalTextEditGoalRemainsACompoundComposerRequest() {
        let request = "Open TextEdit, create a new blank document, and type Canopy test."
        let draft = GoalDraft()
        draft.text = request
        #expect(draft.readyToSubmit(isPrivate: false))
        #expect(draft.text == request)
        #expect(LiveSessionController.isNewTextEditSubmission(request))
        #expect(!LiveSessionController.isNewTextEditSubmission("Open TextEdit"))
    }

    @Test func travelTrialUsesOrdinaryComposerAndStopRevokesQueuedWork() async throws {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.setHUDVisible(true)
        session.enterPlanOnly()
        let request = "Open a blank TextEdit document. Find the departure time on the local travel page "
            + "and put it in that document. Wait for my correction before saving."
        session.draft.load(request)
        try #require(session.submitDraft())
        #expect(session.activeRequest == request && session.isRunning)
        // Stop on the same main-actor turn, while submission is queued and before it can open a transport.
        session.draft.load("Stop")
        try #require(session.submitDraft())
        await Task.yield()
        #expect(!session.isRunning && session.activeRequest == nil && session.connection == nil)
        #expect(session.activeMode == .drive && session.chosenMode == .act)
        #expect(session.pendingApproval == nil && session.verifiedActions.isEmpty)
        let entry = try #require(session.conversations.selectedConversation?.entries.last)
        #expect(entry.status == .stopped && entry.reply == "Stopped")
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

    @Test func reviewedTranscriptNeverOpensAConnectionOrArmsWatch() {
        let session = LiveSessionController(defaults: settings, foreground: { nil })
        session.draft.text = "Watch this build."
        session.draft.reviewingVoice = true
        #expect(session.submitDraft())
        #expect(session.connectionState == .disconnected)
        #expect(!session.isRunning)
        // Without a window there is nothing to watch, and Pip says so.
        guard case .notice = session.pipWatch.phase else {
            Issue.record("Watch must only explain itself here: \(session.pipWatch.phase)")
            return
        }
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
        session.selectMode(.guide)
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

    @Test func retainedOnlineChoiceWaitsForConfirmation() {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set("gemini:fixture,ollama:local", forKey: "canopy.providerChain")
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.setHUDVisible(true)
        let saved = session.preferences.value.providerChain
        #expect(saved == "gemini:fixture,ollama:local")
        #expect(session.needsOnlineConfirmation && !session.writtenHintsAllowed)
        #expect(session.permittedChain(saved).isEmpty)
        #expect(session.permittedChain("ollama:local,gemini:fixture") == "ollama:local")
        session.writtenHints.presented = true
        session.writtenHints.question = "Help with this window"
        session.writtenHints.send(toGoogleWithConsent: session)
        #expect(session.writtenHints.request == nil)
        #expect(session.preferences.update { $0.localOnly = false })
        let reopened = LiveSessionController(defaults: defaults, foreground: { nil })
        #expect(!reopened.needsOnlineConfirmation)
        #expect(reopened.permittedChain(saved) == saved)
    }

    @Test func noModelReflectsSelectionWithoutPromotingTheMode() {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set("fake:demo", forKey: "canopy.providerChain")
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        #expect(!session.hasPlannerModel)
        session.selectPlannerModel(PlannerModelSelection(providerSpec: "ollama:local"))
        #expect(session.hasPlannerModel)
        #expect(session.activeMode == .drive)
        session.selectPlannerModel(nil)
        #expect(!session.hasPlannerModel)
        #expect(!session.liveEnabled && !session.isRunning)
    }

    @Test func consentAndTargetAreRequiredBeforeReservingOrConnecting() {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(false, forKey: "canopy.driveConsent")
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.setHUDVisible(true)
        session.sendCommand("Open Calculator", mode: .drive)
        #expect(session.statusLine.contains("needs your OK"))
        #expect(HUDActivity.resolve(companion: session.companion) == .blocked)
        #expect(!session.preferences.effective.driveConsent)
        #expect(session.preferences.update { $0.driveConsent = true })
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

    enum WindowLoss: Sendable, CaseIterable {
        case windowClosed, focusChanged
    }

    @Test(arguments: WindowLoss.allCases)
    func pairedTaskObservationRefusesAfterPostActionWindowLoss(_ loss: WindowLoss) async throws {
        let defaults = settings
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: directory)
        }
        let broker = try ExecutionBroker(directory: directory)
        guard case .accepted(let grant) = try broker.admit(caller: "pair", request: "1", body: "goal") else {
            Issue.record("Could not create a task grant")
            return
        }
        var foreground: DesktopTarget?
        let session = LiveSessionController(defaults: defaults, foreground: { foreground })
        #expect(session.preferences.update { $0.localOnly = false })
        session.enterPlanOnly()
        let authority = LiveExecutionAuthority(mode: .dryRun)
        #expect(authority.admit(detector: nil))
        session.authority = authority
        session.external = true
        session.grant = grant
        session.isRunning = true
        session.taskStarted = true

        let observe = {
            try await session.preparePairedObservation(id: grant.id, rawID: grant.id.uuidString, view: .task)
        }
        await #expect(throws: PairedObservationRefusal.taskUnavailable) { try await observe() }

        session.pairedObservationAllowsWindowlessTask = true
        let reply = try await observe()
        #expect(reply.isCurrent())

        // The closed target's synthetic PID has no running app. In the focus
        // case the same app identity now points at a different AX window.
        let pid = pid_t.max
        let target = try #require(DesktopTarget(pid: pid, bundle: "example.app",
                                                window: AXUIElementCreateApplication(pid)))
        let otherWindow = try #require(DesktopTarget(pid: pid, bundle: target.bundle,
                                                     window: AXUIElementCreateSystemWide()))
        session.boundTarget = target
        foreground = loss == .focusChanged ? otherWindow : target
        let connection = BrainConnection(authority: authority)
        session.connection = connection
        session.executor = DesktopActionExecutor(ownerToken: "fixture", authority: authority)

        // The disconnected fixture reaches the empty AX send after clearing
        // the binding, without sending traffic or needing a live window.
        await #expect(throws: BrainProtocolError.invalidEnvelope("Not connected")) {
            try await session.observeTarget(on: connection, target: target, after: "action")
        }
        #expect(session.boundTarget == nil)
        #expect(session.isRunning && session.taskStarted && authority.isActive)
        #expect(!reply.isCurrent())
        await #expect(throws: PairedObservationRefusal.taskUnavailable) { try await observe() }
    }

    @Test func typedRefusalKeepsSecretsOutOfTaskAndHistory() {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        let text = "my password is blue horse 42"
        session.draft.text = text
        #expect(!session.submitDraft())
        #expect(session.blocker == .secretInRequest)
        #expect(session.taskView.request.isEmpty && session.draft.text == text)
        #expect(session.activeEntryID == nil && session.connectionState == .disconnected)
    }

    @Test func activeFallbackRetainsEveryConnectedRecipient() async throws {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.recordConnectedProviders(["openai:first", "anthropic:second", "gemini:third"])
        let active = try #require(PlannerModelSelection(providerSpec: "anthropic:second"))
        for _ in 0..<2 {
            await session.handleServerEvent(.plannerModelActive(active))
            #expect(session.connectedProviders == ["anthropic:second", "openai:first", "gemini:third"])
        }
        session.detachSession()
        #expect(session.connectedProviders.isEmpty)
    }

    @Test func typedStateUsesReceiptsInsteadOfDisplayText() async throws {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        #expect(session.taskState == .idle)
        session.pendingApproval = "Review"
        #expect(session.taskState == .asking)
        session.pendingApproval = nil
        #expect(session.taskState == .working)
        session.isRunning = true
        await session.handleServerEvent(.taskUpdated(status: "completed", summary: "Done"))
        #expect(session.taskState == .ended(.reply("Done")))
        session.isRunning = true
        let event = try #require(BrainServerEvent.parse(jsonString:
            #"{"type":"task.updated","data":{"route":"planner","provider_error":"no_model","task":{"status":"blocked"}}}"#))
        await session.handleServerEvent(event)
        #expect(session.blocker == .noModel && !session.taskView.usedModel)
        session.endTask(.completed, summary: "Done", unresolved: true)
        #expect(session.taskState == .ended(.mayHaveChanged))
    }

    @Test func progressDoesNotShowFutureStepsAsWork() throws {
        let raw = #"{"type":"task.progress","data":{"id":"\#(UUID())","steps":[{"request":"First","condition":"","state":"sent","done":false},{"request":"Second","condition":"","state":"pending","done":false},{"request":"Third","condition":"","state":"pending","done":false}]}}"#
        guard case .taskProgress(_, let steps) = BrainServerEvent.parse(jsonString: raw) else {
            Issue.record("Missing progress")
            return
        }
        #expect(LiveSessionController.visibleSteps(steps, running: true).map(\.mark) == [.sent, .working])
        #expect(LiveSessionController.visibleSteps(steps, running: false).map(\.mark) == [.sent])
    }

    @Test func fakePlannerReceiptCannotMasqueradeAsVerifiedWork() {
        let fake = #"{"type":"task.updated","data":{"route":"planner","provider":"fake:demo","task":{"status":"completed","summary":"Sent!"}}}"#
        guard case .taskUpdated(let status, let summary) = BrainServerEvent.parse(jsonString: fake) else {
            Issue.record("Missing no-model refusal")
            return
        }
        #expect(status == "no_model" && summary.contains("needs a model") && !summary.contains("Sent!"))
        let live = fake.replacingOccurrences(of: "fake:demo", with: "ollama:local")
        #expect(BrainServerEvent.parse(jsonString: live)?.lifecycleEvent == .taskUpdated(status: "completed", summary: "Sent!"))
    }

    // Opt in with an explicit Python 3.11+ venv containing the brain dependencies.
    // The real local server runs the worktree's sources. No AX, media or writer grant.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"] != nil))
    func authenticatedOfflineHUDRoundTrip() async throws {
        try await exerciseHUD(directOnly: false)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"] != nil))
    func authenticatedDirectOnlyRoundTrip() async throws {
        try await exerciseHUD(directOnly: true)
    }

    private func exerciseHUD(directOnly: Bool) async throws {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(directOnly ? "fake:demo" : "ollama:hud-fixture", forKey: "canopy.providerChain")
        defaults.set(true, forKey: "canopy.localOnly")
        defaults.set(true, forKey: "canopy.autoStartBrain")
        let manager = BrainProcessManager()
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        var samples = 0
        let session = LiveSessionController(defaults: defaults, foreground: {
            samples += 1
            return samples == 1 ? DesktopTarget(pid: 999999, bundle: "example.app", window: nil) : nil
        }, processManager: manager,
            brainRoot: root, pythonExecutable: ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"],
            port: Int.random(in: 49152...65535))
        session.setHUDVisible(true)
        func submit(_ text: String) async throws {
            session.enterPlanOnly()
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
            if directOnly {
                try #require(session.connectedProviders.isEmpty && !session.hasPlannerModel)
                try await submit("Explain the structure of this example project")
                #expect(session.blocker == .noModel)
                #expect(!session.taskView.usedModel)
            } else {
                #expect(session.connectedProviders == ["ollama:hud-fixture"])
            }
            try await submit("Open Calculator")
            #expect(session.statusLine.contains("Preview only"))
            #expect(HUDActivity.resolve(companion: session.companion) == .idle)
            #expect(session.blocker == nil)
            #expect(!session.liveEnabled)
            let entries = try #require(session.conversations.selectedConversation?.entries)
            if directOnly {
                #expect(entries.map(\.status) == [.failed, .blocked, .preview])
                #expect(entries[1].reply?.contains("needs a model") == true)
            } else {
                #expect(entries.map(\.status) == [.failed, .preview])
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

    @Test func onlineConfirmationNamesEverySavedCompanyAndBindsTheRoute() throws {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        let store = session.preferences
        #expect(store.update { $0.providerChain = "ollama:local,openai:gpt,gemini:backup,openai:other" })
        let shown = try #require(session.onlineConfirmation)
        #expect(shown.companies == ["OpenAI", "Google"])
        #expect(store.update { $0.providerChain = "openai:new,unknown:other" })
        #expect(!session.confirmOnline(shown))
        let unknown = try #require(session.onlineConfirmation)
        #expect(!session.confirmOnline(unknown) && store.value.localOnly)
        #expect(store.update { $0.providerChain = "ollama:local,openai:gpt" })
        let exact = try #require(session.onlineConfirmation)
        #expect(exact.companies == ["OpenAI"])
        #expect(session.confirmOnline(exact) && !session.plannerLocalOnly)
    }

    @Test func neutralResultsAndSafeError() async {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.emergencyStop()
        #expect(session.taskState == .idle)
        for status in ["preview", "response", "dispatched"] {
            session.isRunning = true
            await session.handleServerEvent(.taskUpdated(status: status, summary: "Result"))
            #expect(session.taskState == .ended(status == "dispatched" ? .sentNotChecked : .reply("Result")))
        }
        session.isRunning = true
        await session.handleServerEvent(.error("private diagnostic"))
        #expect(!session.statusLine.contains("private diagnostic"))
        #expect(session.taskState == .ended(.notPossible("Pip couldn’t finish this request. Please try again.")))
    }

    @Test func correctionRequiresAcceptance() async {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        for status in ["blocked", "disconnected", "completed"] {
            let session = LiveSessionController(defaults: defaults, foreground: { nil })
            let text = "Actually use Monday"
            session.pendingCorrection = text
            session.awaitingCorrection = true
            session.isRunning = true
            if status == "disconnected" { await session.handleServerEvent(.disconnected) }
            else { await session.handleServerEvent(.taskUpdated(status: status, summary: "Result")) }
            #expect(!session.awaitingCorrection && session.pendingCorrection == nil)
            if status == "completed" { #expect(session.draft.text.isEmpty) }
            else {
                #expect(session.draft.text == text)
                #expect(session.taskState == .ended(.needsWholeRequest(pending: text)))
                #expect(!session.isRunning && session.pausedTask == nil)
            }
        }
    }

    @Test func loweringLimitStopsAndCarriesSpend() {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        for state in ["idle", "running", "connecting"] {
            defaults.removePersistentDomain(forName: domain)
            let session = LiveSessionController(defaults: defaults, foreground: { nil })
            session.spentUSD = 0.10
            session.authority = LiveExecutionAuthority(mode: .dryRun)
            session.connectionState = state == "connecting" ? .connecting : .connected
            session.isRunning = state == "running"
            if state == "connecting" { session.connectionAttempt = Task {} }
            let attempt = session.connectionAttempt
            #expect(session.preferences.update { $0.maxSpendUSD = 0.25 })
            #expect(session.connectionState == (state == "idle" ? .disconnected : .stopped))
            #expect(!session.isRunning && session.authority == nil)
            #expect(attempt?.isCancelled != false && session.connectionAttempt == nil)
            #expect(abs(session.remainingAllowance - 0.15) < 0.00001)
            #expect(session.preferences.update { $0.maxSpendUSD = 3 })
            #expect(session.maxUSD == 0.25 && session.previousSpendUSD == 0.10)
            #expect(abs(session.remainingAllowance - 0.15) < 0.00001)
        }
    }

    @Test func synchronousRevocationPreventsConnectionInstallation() {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        let gate = LiveExecutionAuthority(mode: .dryRun)
        #expect(gate.admit(detector: nil))
        session.authority = gate
        session.connectionState = .connecting
        #expect(session.canInstallConnection(gate))
        #expect(session.preferences.update { $0.maxSpendUSD = 0.5 })
        #expect(!session.canInstallConnection(gate))
    }

    @Test func pairedAndPersonalRoutesShareOneConfirmation() throws {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        let store = session.preferences
        #expect(store.update {
            $0.preferredPlannerModel = "ollama:local"
            $0.providerChain = "openai:gpt"
        })
        session.external = true
        #expect(!session.canStart(.dryRun, target: nil))
        #expect(session.statusLine.contains("Confirm"))
        let shown = try #require(session.onlineConfirmation)
        #expect(shown.companies == ["OpenAI"])
        #expect(session.confirmOnline(shown))
        #expect(session.canStart(.dryRun, target: nil))
        #expect(session.plannerRoutes.route(pairedRequest: true) == ["openai:gpt"])
        #expect(session.plannerRoutes.route(pairedRequest: false) == ["ollama:local"])
        #expect(store.update { $0.preferredPlannerModel = "gemini:new" })
        #expect(session.plannerLocalOnly && !session.canStart(.dryRun, target: nil))
        let changed = try #require(session.onlineConfirmation)
        #expect(changed.companies == ["Google", "OpenAI"])
        #expect(session.confirmOnline(changed))
        #expect(store.update { $0.providerChain = "unknown:other" })
        let unknown = try #require(session.onlineConfirmation)
        #expect(unknown.companies == nil && !session.confirmOnline(unknown))
        #expect(!session.canStart(.dryRun, target: nil))
    }

    @Test func terminalWarningSurvivesStopAndHideAndTakeoverNeedsToken() {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.endTask(.completed, summary: "", unresolved: true)
        session.emergencyStop()
        session.setHUDVisible(false)
        session.emergencyStop(takeover: true)
        #expect(session.taskState == .ended(.mayHaveChanged))
        #expect(session.preferences.update { $0.driveConsent = true })
        session.activeMode = .drive
        for token in [nil, UUID()] {
            session.isRunning = true
            session.taskStarted = true
            session.progressConversation = session.conversations.selectedID
            session.progressPrivate = session.conversations.isPrivate
            session.progressID = token
            session.emergencyStop(takeover: true)
            #expect(session.pausedTask == token)
            #expect(session.taskState == .ended(token == nil ? .stopped : .takenOver))
        }
        session.emergencyStop()
        #expect(session.taskState == .ended(.stopped) && session.pausedTask == nil)
    }

    @Test func outstandingChargeSurvivesCancellationAndMissingReport() async throws {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        for boundary in ["inFlight", "result", "helperLost", "settled"] {
            defaults.removePersistentDomain(forName: domain)
            let session = LiveSessionController(defaults: defaults, foreground: { nil })
            session.isRunning = true
            session.spentUSD = 0.10
            let event = try #require(BrainServerEvent.parse(jsonString:
                #"{"type":"budget.reserve","data":{"request_id":"\#(UUID())","committed_usd":0.18}}"#))
            await session.handleServerEvent(event)
            if boundary == "result" {
                await session.handleServerEvent(.taskUpdated(status: "response", summary: "Answer"))
                session.emergencyStop()
                #expect(session.taskState == .ended(.reply("Answer")))
            } else if boundary == "helperLost" {
                await session.handleServerEvent(.disconnected)
            } else if boundary == "settled" {
                let report = try #require(BrainServerEvent.parse(jsonString:
                    #"{"type":"budget.update","data":{"calls":1,"input_tokens":1,"output_tokens":1,"spent_usd":0.12,"max_usd":2,"remaining_usd":1.88}}"#))
                await session.handleServerEvent(report)
            }
            #expect(session.preferences.update { $0.maxSpendUSD = 0.25 })
            let liability = boundary == "settled" ? 0.12 : 0.18
            #expect(abs(session.previousSpendUSD - liability) < 0.00001)
            #expect(abs(session.remainingAllowance - (0.25 - liability)) < 0.00001)
            #expect(session.preferences.update { $0.maxSpendUSD = 0.20 })
            #expect(abs(session.previousSpendUSD - liability) < 0.00001)
            #expect(abs(session.remainingAllowance - (0.20 - liability)) < 0.00001)
        }
    }

    @Test func missingReservationAmountStopsBeforeAcknowledgement() async {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.isRunning = true
        await session.handleServerEvent(.budgetReservation(UUID(), committedUSD: nil))
        #expect(!session.isRunning && session.blocker == .chargesUnclear(canAccept: false))
        #expect(session.statusLine.contains("cost"))
    }

    #if DEBUG
    @Test(arguments: [false, true, nil] as [Bool?])
    func observeTargetGatesVisualBindingOnLocalPair(noticeDuringSettling: Bool?) async throws {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        let pid = pid_t.max
        let target = try #require(DesktopTarget(pid: pid, bundle: "com.example.app",
                                                window: AXUIElementCreateApplication(pid)))
        let display = DisplayGeometry(id: 3, widthPt: 1440, heightPt: 900, scale: 2)
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let scope = WindowCaptureScope(pid: pid, bundle: target.bundle, windowID: 15, bounds: bounds, display: display)
        let scopeID = UUID()

        let session = LiveSessionController(defaults: defaults, foreground: { target })
        let authority = LiveExecutionAuthority(mode: .drive)
        let admitted = authority.admit(startMonitor: { { true } })
        try #require(admitted)
        let connection = BrainConnection(authority: authority)
        let executor = DesktopActionExecutor(ownerToken: "fixture", authority: authority)
        executor.syntheticWindow = .init(
            target: target, scope: scope,
            observation: DesktopObservation(bundleID: target.bundle, elements: [],
                                            scopeID: scopeID, scanStatus: AXScanStatus.complete.rawValue)
        )
        session.recordConnectedProviders(["anthropic:claude-sonnet-5-6"])
        for kind in SharingKind.allCases { session.setSharing(kind, company: "Anthropic", enabled: true) }
        session.activeMode = .drive
        try #require(session.preferences.update { $0.driveConsent = true })
        session.connection = connection
        session.authority = authority
        session.executor = executor
        session.beginSharingForTask()
        try #require(session.picturesAllowed)

        let stream = session.makeWindowStream(for: target, windows: WindowFacts(
            permitted: { true },
            focused: { _, _ in WindowCaptureScope(pid: pid, bundle: target.bundle, bounds: bounds, display: display) },
            listed: { [[kCGWindowIsOnscreen as String: true, kCGWindowOwnerPID as String: pid,
                        kCGWindowNumber as String: $0, kCGWindowName as String: "Editor"]] },
            find: { _ in nil }
        ))
        defer { stream.close() }
        session.windowStream = stream
        session.screenCaptureEnabled = true
        let pinned = try #require(stream.pin(scope))
        let output = stream.makeOutput(for: pinned)
        stream.deliver(from: output, scope: pinned)

        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &made)
        let buffer = try #require(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), 96, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let wall = Date().timeIntervalSince1970
        output.receive(status: .complete, pixels: buffer, age: 0, now: wall)
        let frame = try #require(await output.cache.awaitFreshFrame(since: wall, now: wall, timeout: .seconds(2)))

        if let noticeDuringSettling {
            let watch = PinnedWindowWatch(pinnedPID: pid, overlayPIDs: [], ownAction: { !noticeDuringSettling })
            if noticeDuringSettling { watch.rearm() } else { watch.endSettlingForTesting() }
            stream.localPinnedWatch = watch
            watch.note(.layout, sourcePID: pid)
        }

        var selected: [NativeObservationIdentity] = []
        session.onLocalFrameSelected = { selected.append($0) }
        session.isRunning = true

        if noticeDuringSettling == nil {
            await #expect(throws: BrainProtocolError.invalidEnvelope("Not connected")) {
                try await session.observeTarget(on: connection, target: target)
            }
            #expect(selected.map(\.frameSeq) == [frame.seq])
            #expect(executor.visualScopeID == scopeID)
        } else {
            await #expect(throws: CancellationError.self) {
                try await session.observeTarget(on: connection, target: target)
            }
            #expect(selected.isEmpty)
            #expect(session.selectedLocalFrameCount == 0)
            #expect(session.latestSelectedLocalFrame == nil)
            #expect(executor.visualScopeID == nil)
            if noticeDuringSettling == false {
                #expect(!session.isRunning)
                #expect(session.windowStream == nil)
                #expect(!stream.isStreaming)
            } else {
                // Notice inside settling window rejects pre-notice pair while keeping stream alive to recover.
                #expect(session.isRunning)
                #expect(session.windowStream === stream)
                #expect(stream.isStreaming)
                #expect(session.lastLocalObservationRejection != nil)
            }
        }
    }

    @Test func continuousControlsScanPairsAndRecoversThroughProductionConsumer() async throws {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        let pid = pid_t.max
        let target = try #require(DesktopTarget(pid: pid, bundle: "com.example.app",
                                                window: AXUIElementCreateApplication(pid)))
        let display = DisplayGeometry(id: 3, widthPt: 1440, heightPt: 900, scale: 2)
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let scope = WindowCaptureScope(pid: pid, bundle: target.bundle, windowID: 15, bounds: bounds, display: display)
        let scopeID = UUID()

        let session = LiveSessionController(defaults: defaults, foreground: { target })
        let authority = LiveExecutionAuthority(mode: .drive)
        let admitted = authority.admit(startMonitor: { { true } })
        try #require(admitted)
        let connection = BrainConnection(authority: authority)
        let executor = DesktopActionExecutor(ownerToken: "fixture", authority: authority)
        executor.syntheticWindow = .init(
            target: target, scope: scope,
            observation: DesktopObservation(bundleID: target.bundle, elements: [],
                                            scopeID: scopeID, scanStatus: AXScanStatus.complete.rawValue)
        )
        session.recordConnectedProviders(["anthropic:claude-sonnet-5-6"])
        for kind in SharingKind.allCases { session.setSharing(kind, company: "Anthropic", enabled: true) }
        session.activeMode = .drive
        try #require(session.preferences.update { $0.driveConsent = true })
        session.connection = connection
        session.authority = authority
        session.executor = executor
        session.beginSharingForTask()
        try #require(session.picturesAllowed)

        let stream = session.makeWindowStream(for: target, windows: WindowFacts(
            permitted: { true },
            focused: { _, _ in WindowCaptureScope(pid: pid, bundle: target.bundle, bounds: bounds, display: display) },
            listed: { [[kCGWindowIsOnscreen as String: true, kCGWindowOwnerPID as String: pid,
                        kCGWindowNumber as String: $0, kCGWindowName as String: "Editor"]] },
            find: { _ in nil }
        ))
        defer { stream.close() }
        session.windowStream = stream
        session.screenCaptureEnabled = true
        let pinned = try #require(stream.pin(scope))
        let output = stream.makeOutput(for: pinned)
        stream.deliver(from: output, scope: pinned)

        func makeImage(_ level: UInt8) throws -> CGImage {
            let grid = [UInt8](repeating: level, count: 256)
            let provider = try #require(CGDataProvider(data: Data(grid) as CFData))
            return try #require(CGImage(width: 16, height: 16, bitsPerComponent: 8,
                bitsPerPixel: 8, bytesPerRow: 16, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        }
        func enqueue(_ image: CGImage) throws -> Double {
            let sample = ScreenFramePipeline.lumaSample16x16(image)
            let host = LocalWindowObservation.now
            let wall = Date().timeIntervalSince1970
            try #require(output.cache.admit(timestamp: wall, sample: sample, now: wall))
            output.channel.continuation.yield(WindowSample(image: image, hostTimestamp: host,
                                                          timestamp: wall, sample: sample))
            return wall
        }

        // Baseline frame via observeTarget establishes pair and selects once.
        let t0 = try enqueue(try makeImage(40))
        let f1 = try #require(await output.cache.awaitFreshFrame(since: t0, now: t0, timeout: .seconds(2)))
        session.isRunning = true
        await #expect(throws: BrainProtocolError.invalidEnvelope("Not connected")) {
            try await session.observeTarget(on: connection, target: target)
        }
        #expect(session.selectedLocalFrameCount == 1)
        #expect(session.latestSelectedLocalFrame?.frameSeq == f1.seq)

        // Single changed frame during continuous vision (no observeTarget in between):
        // wait past visualSettleSeconds (0.35s) with no second publication.
        let changedImage = try makeImage(220)
        let t1 = try enqueue(changedImage)
        let f2 = try #require(await output.cache.awaitFreshFrame(since: t1, now: t1, timeout: .seconds(2)))
        try await Task.sleep(for: .milliseconds(420))

        // Existing continuous controls scan settles f2 and keeps it pre-cutoff (not selected).
        try #require(executor.canReplaceVisualFrame(with: f2, stream: stream))
        #expect(!stream.hasFreshLocalPair)
        #expect(stream.selectLocalFrame(f2, backpressured: false, privacyAllowed: true) == nil)
        #expect(session.selectedLocalFrameCount == 1)

        // Post-cutoff recovery frame pairs via existing continuous controls scan without extra capture.
        stream.syntheticStill = { changedImage }
        let f3 = try #require(try await stream.frame(since: f2.timestamp.nextUp))
        try #require(executor.canReplaceVisualFrame(with: f3, stream: stream))
        #expect(stream.hasFreshLocalPair)
        if let picked = stream.selectLocalFrame(f3, backpressured: false, privacyAllowed: true) {
            session.handleSelectedLocalFrame(picked)
        }
        #expect(session.selectedLocalFrameCount == 2)
        #expect(session.latestSelectedLocalFrame?.frameSeq == f3.seq)
        #expect(stream.selectLocalFrame(f3, backpressured: false, privacyAllowed: true) == nil)
        #expect(session.selectedLocalFrameCount == 2)

        // Ordinary settled change on observeTarget must reject without pausing stream or emergency stopping.
        let secondChange = try makeImage(40)
        let t2 = try enqueue(secondChange)
        _ = try #require(await output.cache.awaitFreshFrame(since: t2, now: t2, timeout: .seconds(2)))
        try await Task.sleep(for: .milliseconds(420))
        await #expect(throws: CancellationError.self) {
            try await session.observeTarget(on: connection, target: target)
        }
        #expect(session.isRunning && stream.isStreaming && session.windowStream === stream)
        #expect(session.selectedLocalFrameCount == 2)
        #expect(session.latestSelectedLocalFrame == nil)
        #expect(session.lastLocalObservationRejection != nil)
    }

    @Test func continuousSingleFrameDeliveryRespectsFreshnessSupersessionStopAndConsent() async throws {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        let pid = pid_t.max
        let target = try #require(DesktopTarget(pid: pid, bundle: "com.example.app",
                                                window: AXUIElementCreateApplication(pid)))
        let display = DisplayGeometry(id: 3, widthPt: 1440, heightPt: 900, scale: 2)
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let scope = WindowCaptureScope(pid: pid, bundle: target.bundle, windowID: 15, bounds: bounds, display: display)
        let scopeID = UUID()

        var permitted = true
        let session = LiveSessionController(defaults: defaults, foreground: { target })
        let authority = LiveExecutionAuthority(mode: .drive)
        let admitted = authority.admit(startMonitor: { { true } })
        try #require(admitted)
        let connection = BrainConnection(authority: authority)
        let executor = DesktopActionExecutor(ownerToken: "fixture", authority: authority)
        executor.syntheticWindow = .init(
            target: target, scope: scope,
            observation: DesktopObservation(bundleID: target.bundle, elements: [],
                                            scopeID: scopeID, scanStatus: AXScanStatus.complete.rawValue)
        )
        session.recordConnectedProviders(["anthropic:claude-sonnet-5-6"])
        for kind in SharingKind.allCases { session.setSharing(kind, company: "Anthropic", enabled: true) }
        session.activeMode = .drive
        try #require(session.preferences.update { $0.driveConsent = true })
        session.connection = connection
        session.authority = authority
        session.executor = executor
        session.continuousVision = true
        session.beginSharingForTask()
        try #require(session.picturesAllowed)

        let stream = session.makeWindowStream(for: target, windows: WindowFacts(
            permitted: { permitted },
            focused: { _, _ in WindowCaptureScope(pid: pid, bundle: target.bundle, bounds: bounds, display: display) },
            listed: { [[kCGWindowIsOnscreen as String: true, kCGWindowOwnerPID as String: pid,
                        kCGWindowNumber as String: $0, kCGWindowName as String: "Editor"]] },
            find: { _ in nil }
        ))
        defer { stream.close() }
        session.windowStream = stream
        session.screenCaptureEnabled = true
        let pinned = try #require(stream.pin(scope))
        let output = stream.makeOutput(for: pinned)
        stream.deliver(from: output, scope: pinned)

        func makeImage(_ level: UInt8) throws -> CGImage {
            let grid = [UInt8](repeating: level, count: 256)
            let provider = try #require(CGDataProvider(data: Data(grid) as CFData))
            return try #require(CGImage(width: 16, height: 16, bitsPerComponent: 8,
                bitsPerPixel: 8, bytesPerRow: 16, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        }
        func enqueue(_ image: CGImage) throws -> Double {
            let sample = ScreenFramePipeline.lumaSample16x16(image)
            let host = LocalWindowObservation.now
            let wall = Date().timeIntervalSince1970
            try #require(output.cache.admit(timestamp: wall, sample: sample, now: wall))
            output.channel.continuation.yield(WindowSample(image: image, hostTimestamp: host,
                                                          timestamp: wall, sample: sample))
            return wall
        }

        // Baseline observation f1 (luma 40).
        let t0 = try enqueue(try makeImage(40))
        _ = try #require(await output.cache.awaitFreshFrame(since: t0, now: t0, timeout: .seconds(2)))
        session.isRunning = true
        await #expect(throws: BrainProtocolError.invalidEnvelope("Not connected")) {
            try await session.observeTarget(on: connection, target: target)
        }
        #expect(session.selectedLocalFrameCount == 1)

        // 1. Fresh show(80) single-frame change (< 0.35s, no N+1):
        // permitted exactly once via allowsFreshUnsettledSingleFrame without faking a policy selection.
        let t1 = try enqueue(try makeImage(80))
        let f80 = try #require(await output.cache.awaitFreshFrame(since: t1, now: t1, timeout: .seconds(2)))
        try #require(executor.canReplaceVisualFrame(with: f80, stream: stream))
        #expect(stream.selectLocalFrame(f80, backpressured: false, privacyAllowed: true) == nil)
        #expect(session.selectedLocalFrameCount == 1)
        let allowedFirst = stream.allowsFreshUnsettledSingleFrame(f80)
        #expect(allowedFirst)
        // Pre-ACK retry while still fresh & unsettled stays permitted; post-ACK duplicate is blocked.
        #expect(stream.allowsFreshUnsettledSingleFrame(f80))
        stream.markFreshUnsettledDelivered(f80)
        #expect(!stream.allowsFreshUnsettledSingleFrame(f80)) // duplicate blocked post-ACK
        #expect(stream.isCurrent(f80))

        // 2. Real VisionFramePump invoked against live stream: starts on single-frame f80,
        // exits cleanly (disconnected transport throws CancellationError in sendLaterFrame).
        session.taskStarted = true
        session.startContinuousVision(on: connection)
        let pump = try #require(session.visionPump)
        try await Task.sleep(for: .milliseconds(80))
        pump.stop()
        #expect(pump.sentCount == 0 || pump.sentCount == 1)

        // 3. Settled single-frame change past 0.35s with NO N+1 must NEVER be promoted by elapsed time alone.
        let img160 = try makeImage(160)
        let t2 = try enqueue(img160)
        let f160 = try #require(await output.cache.awaitFreshFrame(since: t2, now: t2, timeout: .seconds(2)))
        try await Task.sleep(for: .milliseconds(420))
        try #require(executor.canReplaceVisualFrame(with: f160, stream: stream))
        #expect(stream.selectLocalFrame(f160, backpressured: false, privacyAllowed: true) == nil)
        #expect(!stream.allowsFreshUnsettledSingleFrame(f160))

        // 4. Post-cutoff recovery N+1 pairs and delivers once through policy consumer.
        stream.syntheticStill = { img160 }
        let recovery = try #require(try await stream.frame(since: f160.timestamp.nextUp))
        try #require(executor.canReplaceVisualFrame(with: recovery, stream: stream))
        let picked = try #require(stream.selectLocalFrame(recovery, backpressured: false, privacyAllowed: true))
        session.handleSelectedLocalFrame(picked)
        #expect(picked.frameSeq == recovery.seq)
        #expect(session.selectedLocalFrameCount == 2)
        #expect(stream.selectLocalFrame(recovery, backpressured: false, privacyAllowed: true) == nil)
        #expect(stream.isCurrent(recovery))

        // 5. Supersession before authorized recheck invalidates old frame (stream.isCurrent == false).
        let t3 = try enqueue(try makeImage(240))
        let newer = try #require(await output.cache.awaitFreshFrame(since: t3, now: t3, timeout: .seconds(2)))
        #expect(!stream.isCurrent(recovery))
        #expect(stream.isCurrent(newer))

        // 6. Consent loss and Stop block delivery terminally.
        permitted = false
        #expect(!stream.allowsFreshUnsettledSingleFrame(newer))
        #expect(stream.selectLocalFrame(newer, backpressured: false, privacyAllowed: true) == nil)
        #expect(!stream.isCurrent(newer))
        permitted = true
        stream.close()
        #expect(!stream.allowsFreshUnsettledSingleFrame(newer))
        #expect(!stream.isCurrent(newer))
    }

    @Test(arguments: ["rate_limited", "action_pending"])
    func visionPumpRetriesUnackedSelectionAndSuppressesPostAckDuplicate(reason: String) async throws {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        let pid = pid_t.max
        let target = try #require(DesktopTarget(pid: pid, bundle: "com.example.app",
                                                window: AXUIElementCreateApplication(pid)))
        let display = DisplayGeometry(id: 3, widthPt: 1440, heightPt: 900, scale: 2)
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let scope = WindowCaptureScope(pid: pid, bundle: target.bundle, windowID: 15, bounds: bounds, display: display)
        let scopeID = UUID()

        let session = LiveSessionController(defaults: defaults, foreground: { target })
        let authority = LiveExecutionAuthority(mode: .drive)
        let admitted = authority.admit(startMonitor: { { true } })
        try #require(admitted)
        let executor = DesktopActionExecutor(ownerToken: "fixture", authority: authority)
        executor.syntheticWindow = .init(
            target: target, scope: scope,
            observation: DesktopObservation(bundleID: target.bundle, elements: [],
                                            scopeID: scopeID, scanStatus: AXScanStatus.complete.rawValue)
        )
        session.authority = authority
        session.executor = executor
        session.activeMode = .drive
        session.isRunning = true
        session.taskStarted = true
        let stream = session.makeWindowStream(for: target, windows: WindowFacts(
            permitted: { true },
            focused: { _, _ in WindowCaptureScope(pid: pid, bundle: target.bundle, bounds: bounds, display: display) },
            listed: { [[kCGWindowIsOnscreen as String: true, kCGWindowOwnerPID as String: pid,
                        kCGWindowNumber as String: $0, kCGWindowName as String: "Editor"]] },
            find: { _ in nil }
        ))
        defer { stream.close() }
        session.windowStream = stream
        session.screenCaptureEnabled = true
        let pinned = try #require(stream.pin(scope))
        let output = stream.makeOutput(for: pinned)
        stream.deliver(from: output, scope: pinned)

        func publish(_ level: UInt8) async throws -> CapturedObservationFrame {
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &made)
            let buffer = try #require(made)
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), Int32(level), CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let wall = Date().timeIntervalSince1970
            output.receive(status: .complete, pixels: buffer, age: 0, now: wall)
            return try #require(await output.cache.awaitFreshFrame(since: wall, now: wall, timeout: .seconds(2)))
        }

        // Baseline pair f1.
        let f1 = try await publish(40)
        stream.finishLocalAXRead(executor.syntheticWindow!.observation, read: stream.beginLocalAXRead(), frame: f1)
        try #require(stream.hasFreshLocalPair)
        let baseSelection = try #require(stream.selectLocalFrame(f1))
        session.handleSelectedLocalFrame(baseSelection)
        executor.bindVisualFrame(f1, stream: stream)
        session.frameProbe = WindowPlanProbe(f1, layoutRevision: stream.currentLayoutRevision)

        // Fresh pair f2 to deliver via real VisionFramePump with one retryable refusal then ACK.
        let f2 = try await publish(180)
        var attempts = 0
        var binds = 0
        @MainActor final class PendingBox {
            var frame: CapturedObservationFrame?
            var selection: NativeObservationIdentity?
        }
        let pending = PendingBox()
        let updates = AsyncStream.makeStream(of: ObservationWakeup.self, bufferingPolicy: .bufferingNewest(4))
        var pump: VisionFramePump!
        pump = VisionFramePump(source: .init(candidate: { [weak session] in
            guard let session, let probe = session.frameProbe, stream.isCurrent(f2),
                  probe.isReplaced(by: f2) else { return .unchanged }
            if let held = pending.frame, held.seq == f2.seq, held.captureGeneration == f2.captureGeneration {
                return .frame(f2)
            }
            stream.finishLocalAXRead(executor.syntheticWindow!.observation, read: stream.beginLocalAXRead(), frame: f2)
            if let picked = stream.selectLocalFrame(f2, backpressured: false, privacyAllowed: true) {
                pending.frame = f2
                pending.selection = picked
                return .frame(f2)
            }
            if stream.allowsFreshUnsettledSingleFrame(f2, privacyAllowed: true) {
                pending.frame = f2
                pending.selection = nil
                return .frame(f2)
            }
            return .unchanged
        }, send: { frame in
            attempts += 1
            if attempts == 1 {
                pump.receive(seq: frame.seq, accepted: false, reason: reason)
            } else {
                pump.receive(seq: frame.seq, accepted: true, reason: nil)
            }
        }, bind: { [weak session] frame in
            guard let session, executor.replaceVisualFrame(with: frame, stream: stream) else { return false }
            binds += 1
            if let sel = pending.selection { session.handleSelectedLocalFrame(sel) }
            else { stream.markFreshUnsettledDelivered(frame) }
            pending.frame = nil
            pending.selection = nil
            session.frameProbe = WindowPlanProbe(frame, layoutRevision: stream.currentLayoutRevision)
            return true
        }, observeAgain: {}), cadence: .init(minInterval: .milliseconds(20), baseInterval: .milliseconds(20), maxInterval: .milliseconds(80)))

        pump.start(updates.stream)
        updates.continuation.yield(.freshSnapshot(f2, layoutChanged: false))
        for _ in 0..<200 where binds == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(attempts == 2)
        #expect(binds == 1)
        #expect(pump.acceptedCount == 1)
        #expect(pump.backpressureCount == 1)

        // Post-ACK duplicate wakeup must NOT resend or rebind.
        updates.continuation.yield(.freshSnapshot(f2, layoutChanged: false))
        try await Task.sleep(for: .milliseconds(60))
        #expect(attempts == 2)
        #expect(binds == 1)
        pump.stop()
    }

    @Test(arguments: ["truncated", "ambiguous", "skew", "settling", "ownNotice", "externalNotice", "newScope"])
    func observeTargetKeepsOrdinaryChangesAdvisory(mode: String) async throws {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        let pid = pid_t.max
        let target = try #require(DesktopTarget(pid: pid, bundle: "com.example.app",
                                                window: AXUIElementCreateApplication(pid)))
        let display = DisplayGeometry(id: 3, widthPt: 1440, heightPt: 900, scale: 2)
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let scope = WindowCaptureScope(pid: pid, bundle: target.bundle, windowID: 15, bounds: bounds, display: display)

        let session = LiveSessionController(defaults: defaults, foreground: { target })
        let authority = LiveExecutionAuthority(mode: .drive)
        let admitted = authority.admit(startMonitor: { { true } })
        try #require(admitted)
        let connection = BrainConnection(authority: authority)
        let executor = DesktopActionExecutor(ownerToken: "fixture", authority: authority)
        let status = ["truncated", "ambiguous"].contains(mode) ? mode : AXScanStatus.complete.rawValue
        executor.syntheticWindow = .init(
            target: target, scope: scope,
            observation: DesktopObservation(bundleID: target.bundle, elements: [],
                                            scopeID: UUID(), scanStatus: status)
        )
        session.recordConnectedProviders(["anthropic:claude-sonnet-5-6"])
        for kind in SharingKind.allCases { session.setSharing(kind, company: "Anthropic", enabled: true) }
        session.activeMode = .drive
        try #require(session.preferences.update { $0.driveConsent = true })
        session.connection = connection
        session.authority = authority
        session.executor = executor
        session.beginSharingForTask()
        let stream = session.makeWindowStream(for: target, windows: WindowFacts(
            permitted: { true },
            focused: { _, _ in WindowCaptureScope(pid: pid, bundle: target.bundle, bounds: bounds, display: display) },
            listed: { [[kCGWindowIsOnscreen as String: true, kCGWindowOwnerPID as String: pid,
                        kCGWindowNumber as String: $0, kCGWindowName as String: "Editor"]] },
            find: { _ in nil }
        ))
        defer { stream.close() }
        session.windowStream = stream
        session.screenCaptureEnabled = true
        let pinned = try #require(stream.pin(scope))
        let output = stream.makeOutput(for: pinned)
        stream.deliver(from: output, scope: pinned)

        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &made)
        let buffer = try #require(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), 96, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let wall = Date().timeIntervalSince1970
        let host = LocalWindowObservation.now
        output.receive(status: .complete, pixels: buffer, age: 0, now: wall, hostTimestamp: host)
        _ = try #require(await output.cache.awaitFreshFrame(since: wall, now: wall, timeout: .seconds(2)))
        if mode == "skew" {
            // Frame published after attach(), then ages 1.05s on a still window (within 1.5s cache maxAge, > 0.75s tracker skew).
            try await Task.sleep(for: .milliseconds(1050))
        }

        session.isRunning = true
        let afterAction = ["settling", "ownNotice", "externalNotice", "newScope"].contains(mode)
        let watch = PinnedWindowWatch(pinnedPID: pid, overlayPIDs: [], ownAction: { mode == "ownNotice" })
        defer { watch.stop() }
        var since = 0.0
        if afterAction {
            await #expect(throws: BrainProtocolError.invalidEnvelope("Not connected")) {
                try await session.observeTarget(on: connection, target: target)
            }
            try #require(executor.visualScopeID != nil)
            try #require(session.selectedLocalFrameCount == 1)
            if mode != "settling" {
                try await Task.sleep(for: .milliseconds(400))
                CVPixelBufferLockBaseAddress(buffer, [])
                memset(CVPixelBufferGetBaseAddress(buffer), 200, CVPixelBufferGetDataSize(buffer))
                CVPixelBufferUnlockBaseAddress(buffer, [])
                since = Date().timeIntervalSince1970
                output.receive(status: .complete, pixels: buffer, age: 0, now: since)
                _ = try #require(await output.cache.awaitFreshFrame(since: since, now: since, timeout: .seconds(2)))
            }
            if mode == "newScope" {
                executor.syntheticWindow?.observation = DesktopObservation(
                    bundleID: target.bundle, elements: [], scopeID: UUID(), scanStatus: status)
            } else {
                stream.localPinnedWatch = watch
                if mode == "settling" { watch.rearm() }
                watch.note(.layout, sourcePID: pid)
                if mode != "settling" { watch.rearm() }
            }
        }
        if mode == "externalNotice" {
            await #expect(throws: CancellationError.self) {
                try await session.observeTarget(on: connection, target: target, after: "a1", frameSince: since)
            }
            #expect(!session.isRunning && !stream.isStreaming)
            #expect(executor.visualScopeID == nil)
            return
        }
        await #expect(throws: BrainProtocolError.invalidEnvelope("Not connected")) {
            try await session.observeTarget(on: connection, target: target, after: afterAction ? "a1" : nil,
                                            frameSince: since)
        }
        #expect(session.isRunning && stream.isStreaming)
        if mode == "newScope" {
            #expect(executor.visualScopeID != nil && stream.hasFreshLocalPair)
            return
        }
        #expect(session.selectedLocalFrameCount == (afterAction ? 1 : 0))
        #expect(session.latestSelectedLocalFrame == nil)
        #expect(executor.visualScopeID == nil)
        #expect(session.frameProbe == nil)
    }

    @Test func delayedAckRejectsBindAfterPermissionLossOrNotice() async throws {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        let pid = pid_t.max
        let target = try #require(DesktopTarget(pid: pid, bundle: "com.example.app",
                                                window: AXUIElementCreateApplication(pid)))
        let display = DisplayGeometry(id: 3, widthPt: 1440, heightPt: 900, scale: 2)
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let scope = WindowCaptureScope(pid: pid, bundle: target.bundle, windowID: 15, bounds: bounds, display: display)

        var permitted = true
        let session = LiveSessionController(defaults: defaults, foreground: { target })
        let authority = LiveExecutionAuthority(mode: .drive)
        let admitted = authority.admit(startMonitor: { { true } })
        try #require(admitted)
        let executor = DesktopActionExecutor(ownerToken: "fixture", authority: authority)
        let obs = DesktopObservation(bundleID: target.bundle, elements: [], scopeID: UUID(),
                                     scanStatus: AXScanStatus.complete.rawValue)
        executor.syntheticWindow = .init(target: target, scope: scope, observation: obs)
        let stream = session.makeWindowStream(for: target, windows: WindowFacts(
            permitted: { permitted },
            focused: { _, _ in WindowCaptureScope(pid: pid, bundle: target.bundle, bounds: bounds, display: display) },
            listed: { [[kCGWindowIsOnscreen as String: true, kCGWindowOwnerPID as String: pid,
                        kCGWindowNumber as String: $0, kCGWindowName as String: "Editor"]] },
            find: { _ in nil }
        ))
        defer { stream.close() }
        session.authority = authority
        session.executor = executor
        session.windowStream = stream
        session.screenCaptureEnabled = true
        let pinned = try #require(stream.pin(scope))
        let output = stream.makeOutput(for: pinned)
        stream.deliver(from: output, scope: pinned)

        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &made)
        let buffer = try #require(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), 40, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let wall = Date().timeIntervalSince1970
        output.receive(status: .complete, pixels: buffer, age: 0, now: wall)
        let f1 = try #require(await output.cache.awaitFreshFrame(since: wall, now: wall, timeout: .seconds(2)))
        stream.finishLocalAXRead(obs, read: stream.beginLocalAXRead(), frame: f1)
        try #require(stream.isAuthorizedForDelivery(f1))

        // Permission loss after receiver acceptance blocks bind.
        permitted = false
        #expect(!stream.isAuthorizedForDelivery(f1))
        permitted = true
        #expect(!stream.isAuthorizedForDelivery(f1))

        // Pair retirement after receiver acceptance blocks bind on new frame.
        let wall2 = Date().timeIntervalSince1970
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), 200, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        output.receive(status: .complete, pixels: buffer, age: 0, now: wall2)
        let f2 = try #require(await output.cache.awaitFreshFrame(since: wall2, now: wall2, timeout: .seconds(2)))
        stream.finishLocalAXRead(obs, read: stream.beginLocalAXRead(), frame: f2)
        try #require(stream.isAuthorizedForDelivery(f2))
        stream.noteLocalWindowChange(at: LocalWindowObservation.now)
        #expect(!stream.isAuthorizedForDelivery(f2))
    }

    @Test(arguments: ["rate_limited", "action_pending"])
    func retryPastSkewLimitKeepsPumpAliveAndRecoversOnFreshFrame(reason: String) async throws {
        let defaults = settings
        defer { defaults.removePersistentDomain(forName: domain) }
        let pid = pid_t.max
        let target = try #require(DesktopTarget(pid: pid, bundle: "com.example.app",
                                                window: AXUIElementCreateApplication(pid)))
        let display = DisplayGeometry(id: 3, widthPt: 1440, heightPt: 900, scale: 2)
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let scope = WindowCaptureScope(pid: pid, bundle: target.bundle, windowID: 15, bounds: bounds, display: display)

        let session = LiveSessionController(defaults: defaults, foreground: { target })
        let authority = LiveExecutionAuthority(mode: .drive)
        let admitted = authority.admit(startMonitor: { { true } })
        try #require(admitted)
        let executor = DesktopActionExecutor(ownerToken: "fixture", authority: authority)
        let obs = DesktopObservation(bundleID: target.bundle, elements: [], scopeID: UUID(),
                                     scanStatus: AXScanStatus.complete.rawValue)
        executor.syntheticWindow = .init(target: target, scope: scope, observation: obs)
        let stream = session.makeWindowStream(for: target, windows: WindowFacts(
            permitted: { true },
            focused: { _, _ in WindowCaptureScope(pid: pid, bundle: target.bundle, bounds: bounds, display: display) },
            listed: { [[kCGWindowIsOnscreen as String: true, kCGWindowOwnerPID as String: pid,
                        kCGWindowNumber as String: $0, kCGWindowName as String: "Editor"]] },
            find: { _ in nil }
        ))
        defer { stream.close() }
        session.authority = authority
        session.executor = executor
        session.windowStream = stream
        session.screenCaptureEnabled = true
        session.isRunning = true
        session.taskStarted = true
        let pinned = try #require(stream.pin(scope))
        let output = stream.makeOutput(for: pinned)
        stream.deliver(from: output, scope: pinned)

        func publish(_ level: UInt8) async throws -> CapturedObservationFrame {
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &made)
            let buffer = try #require(made)
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), Int32(level), CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let wall = Date().timeIntervalSince1970
            output.receive(status: .complete, pixels: buffer, age: 0, now: wall)
            return try #require(await output.cache.awaitFreshFrame(since: wall, now: wall, timeout: .seconds(2)))
        }

        // Baseline pair f1.
        let f1 = try await publish(40)
        stream.finishLocalAXRead(obs, read: stream.beginLocalAXRead(), frame: f1)
        try #require(stream.hasFreshLocalPair)
        if let baseSel = stream.selectLocalFrame(f1) { session.handleSelectedLocalFrame(baseSel) }
        executor.bindVisualFrame(f1, stream: stream)
        session.frameProbe = WindowPlanProbe(f1, layoutRevision: stream.currentLayoutRevision)

        // Start the pump and wait for its initial offer window so f2 is offered immediately when published.
        var current = f1
        var sends = [UInt32]()
        var binds = 0
        @MainActor final class Pending {
            var seq: UInt32?
            var selection: NativeObservationIdentity?
            func clear() { seq = nil; selection = nil }
        }
        let pending = Pending()
        let updates = AsyncStream.makeStream(of: ObservationWakeup.self, bufferingPolicy: .bufferingNewest(4))
        var pump: VisionFramePump!
        var refusedSeq: UInt32?
        pump = VisionFramePump(source: .init(candidate: { [weak session] in
            guard let session, let probe = session.frameProbe, probe.isReplaced(by: current) else { return .unchanged }
            let frame = current
            if pending.seq == frame.seq {
                stream.finishLocalAXRead(obs, read: stream.beginLocalAXRead(), frame: frame)
                if stream.isAuthorizedForDelivery(frame) { return .frame(frame) }
                pending.clear()
                return .unchanged
            }
            stream.finishLocalAXRead(obs, read: stream.beginLocalAXRead(), frame: frame)
            if let picked = stream.selectLocalFrame(frame) {
                pending.seq = frame.seq
                pending.selection = picked
                return .frame(frame)
            }
            if stream.allowsFreshUnsettledSingleFrame(frame) {
                pending.seq = frame.seq
                pending.selection = nil
                return .frame(frame)
            }
            return .unchanged
        }, send: { frame in
            sends.append(frame.seq)
            if frame.seq == refusedSeq {
                pump.receive(seq: frame.seq, accepted: false, reason: reason)
            } else {
                pump.receive(seq: frame.seq, accepted: true, reason: nil)
            }
        }, bind: { [weak session] frame in
            guard let session, stream.isAuthorizedForDelivery(frame),
                  executor.replaceVisualFrame(with: frame, stream: stream) else {
                pending.clear()
                return false
            }
            binds += 1
            if let sel = pending.selection { session.handleSelectedLocalFrame(sel) }
            else { stream.markFreshUnsettledDelivered(frame) }
            pending.clear()
            session.frameProbe = WindowPlanProbe(frame, layoutRevision: stream.currentLayoutRevision)
            return true
        }, observeAgain: { pending.clear() }), cadence: .init(minInterval: .milliseconds(820), baseInterval: .milliseconds(820), maxInterval: .milliseconds(900)))

        pump.start(updates.stream)
        try await Task.sleep(for: .milliseconds(850))

        // Attempt 1 sends f2 immediately and receives a retryable refusal.
        let f2 = try await publish(140)
        refusedSeq = f2.seq
        current = f2
        updates.continuation.yield(.freshSnapshot(f2, layoutChanged: false))
        for _ in 0..<200 where sends.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(sends == [f2.seq])
        // Backoff can reach 900 ms. Wait for the retry to reject f2 before
        // publishing f3 so the two operations cannot race at that deadline.
        for _ in 0..<200 where pending.seq != nil { try await Task.sleep(for: .milliseconds(10)) }
        try #require(pending.seq == nil)
        #expect(sends == [f2.seq])
        #expect(binds == 0)
        #expect(pump.isActive)

        // Fresh recovery frame f3 wakes the live pump and produces exactly one accepted bind.
        let f3 = try await publish(230)
        current = f3
        updates.continuation.yield(.freshSnapshot(f3, layoutChanged: false))
        for _ in 0..<250 where binds == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(sends == [f2.seq, f3.seq])
        #expect(binds == 1)
        #expect(pump.acceptedCount == 1)
        #expect(pump.isActive)
        pump.stop()
    }
    #endif
}
