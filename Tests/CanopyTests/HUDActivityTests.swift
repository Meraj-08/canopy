import ApplicationServices
import CanopyBrainClient
import CanopyCore
import CanopyOverlay
import CanopySpeech
import Foundation
import Testing
@testable import Canopy

struct HUDActivityTests {
    @Test func localCaptureReplacesOldReplyAndOnlyReactsToSoundDuringRecording() {
        var model = CompanionModel()
        model.displayReply("An earlier reply", listening: false)
        #expect(HUDActivity.resolve(companion: model) == .reply)
        #expect(HUDActivity.resolve(companion: model).look == .idle)
        #expect(HUDActivity.resolve(companion: model, voice: .preparing, hasSound: true) == .preparing)
        let quiet = HUDActivity.resolve(companion: model, voice: .listening)
        let active = HUDActivity.resolve(companion: model, voice: .listening, hasSound: true)
        #expect(quiet.expression == .listening && active.expression == .micActivity)
        #expect(quiet.label.title == "Listening" && active.label.title == quiet.label.title)
        #expect(quiet.hidesSessionDetails && active.hidesSessionDetails)
        #expect(HUDActivity.resolve(companion: model, voice: .listening, hasSound: true, reduceMotion: true) == quiet)
        #expect(HUDActivity.resolve(companion: model, voice: .transcribing, hasSound: true) == .transcribing)
        #expect(HUDActivity.resolve(companion: model, voice: .readyForReview, reviewing: true) == .reviewing)
        #expect(HUDActivity.resolve(companion: model, voice: .cancelled) == .stopped)
        #expect(HUDActivity.resolve(companion: model, voice: .blocked) == .blocked)
    }

    @Test func activeLiveMicGatesReactionAndReplyStaysSilent() {
        var model = CompanionModel()
        model.transition(to: .listening)
        model.updateAudioLevel(0.5)
        #expect(HUDActivity.resolve(companion: model, sharing: true) == .sharing)
        #expect(HUDActivity.resolve(companion: model, liveMic: true) == .microphone)
        #expect(HUDActivity.resolve(companion: model, liveMic: true, reduceMotion: true) == .listening)
        model.updateAudioLevel(0)
        model.displayReply("Done", listening: true)
        #expect(HUDActivity.resolve(companion: model, liveMic: true).expression == .reply)
        #expect(HUDActivity.resolve(companion: model, liveMic: true).look == .idle)
        #expect(model.state == .listening)
        model.updateAudioLevel(0.2)
        #expect(HUDActivity.resolve(companion: model, liveMic: true) == .microphone)
        model.updateAudioLevel(0)
        #expect(HUDActivity.resolve(companion: model, liveMic: true) == .listening)
    }

    @Test func localVoicePhasesSuppressCompletedBubbleButAllowCurrentStreamingText() {
        var model = CompanionModel()
        model.displayReply("An earlier reply", listening: false)
        for voice: VoiceControlActivity in [.preparing, .listening, .transcribing, .readyForReview] {
            let phase = HUDActivity.resolve(companion: model, voice: voice, hasSound: true,
                                            reviewing: voice == .readyForReview)
            #expect(phase.hidesConversationBubble(isStreaming: false, voice: voice, localVoiceAvailable: true))
            #expect(!phase.hidesConversationBubble(isStreaming: true, voice: voice, localVoiceAvailable: true))
        }
        #expect(!HUDActivity.resolve(companion: model)
            .hidesConversationBubble(isStreaming: false, voice: .idle, localVoiceAvailable: true))
    }

    @Test(arguments: [VoiceControlActivity.cancelled, .blocked])
    func stoppedOrBlockedLocalVoiceKeepsCompletedBubbleHidden(voice: VoiceControlActivity) {
        var model = CompanionModel()
        model.displayReply("An earlier reply", listening: false)
        let phase = HUDActivity.resolve(companion: model, voice: voice)
        #expect(phase == (voice == .cancelled ? .stopped : .blocked))
        #expect(voice.hidesHUDSessionDetails(localVoiceAvailable: true))
        #expect(phase.hidesConversationBubble(isStreaming: false, voice: voice, localVoiceAvailable: true))
        #expect(!phase.hidesConversationBubble(isStreaming: false, voice: voice, localVoiceAvailable: false))
        #expect(!phase.hidesConversationBubble(isStreaming: true, voice: voice, localVoiceAvailable: true))
    }

    @Test func newMicrophoneSamplesDoNotHideWrittenVoiceFeedback() {
        var model = CompanionModel()
        model.finishTask(status: "completed", text: "Previous task", listening: true)
        let clarification = "Repeat after Canopy or type your request."
        model.displayVoiceFeedback(clarification)
        #expect(model.outcome == .finished)
        model.updateAudioLevel(0.5)
        let resolved = HUDActivity.resolve(companion: model, liveMic: true)
        #expect(resolved == .reply)
        #expect(resolved.look == .idle)
        #expect(model.statusText == clarification && model.state == .listening)
        model.transition(to: .thinking, text: "Working…")
        #expect(HUDActivity.resolve(companion: model, running: true, liveMic: true) == .thinking)
    }

    @Test func taskPhasesAndReceiptsUseStructuredStateOnly() {
        var model = CompanionModel()
        model.statusText = "Listening… Written reply. Finished."
        #expect(HUDActivity.resolve(companion: model) == .idle)
        for (state, phase): (CompanionState, HUDActivity) in [
            (.thinking, .thinking), (.acting, .working), (.confirming, .waiting), (.guiding, .guiding)
        ] {
            model.transition(to: state, text: "Stopped")
            #expect(HUDActivity.resolve(companion: model, running: true) == phase)
        }
        #expect(HUDActivity.thinking.expression == .working && HUDActivity.working.expression == .working)
        for (status, phase): (String, HUDActivity) in [
            ("completed", .finished), ("stopped", .stopped), ("denied", .blocked),
            ("failed", .blocked), ("stale", .blocked), ("blocked", .blocked),
            ("unverified", .unverified), ("preview", .idle), ("response", .idle), ("unknown", .idle)
        ] {
            model.finishTask(status: status, text: "Successful reply", listening: false)
            #expect(HUDActivity.resolve(companion: model) == phase)
            #expect(model.expression == .neutral)
        }
        model.transition(to: .stopped)
        #expect(HUDActivity.resolve(companion: model) == .stopped)
        model.transition(to: .idle)
        #expect(HUDActivity.resolve(companion: model) == .idle)
    }

    @Test func typedRepliesAndUnverifiedCompletionsNeverLookDone() {
        var model = CompanionModel()
        model.displayReply("Here is the answer.", listening: false)
        let replyActivity = HUDActivity.resolve(companion: model, task: TaskView(state: .ended(.reply("Here is the answer."))))
        #expect(replyActivity == .reply)
        #expect(replyActivity.look == .idle)
        #expect(replyActivity.look != .done)

        // Brain "completed" without verified actions produces TaskEnd.reply or .sentNotChecked.
        model.finishTask(status: "completed", text: "Done.", listening: false)
        let unverifiedReply = HUDActivity.resolve(companion: model, task: TaskView(state: .ended(.reply("Done."))))
        #expect(unverifiedReply == .idle && unverifiedReply.look == .idle)

        let sentNotChecked = HUDActivity.resolve(companion: model, task: TaskView(state: .ended(.sentNotChecked)))
        #expect(sentNotChecked == .unverified && sentNotChecked.look == .unverified)

        let partly = HUDActivity.resolve(companion: model, task: TaskView(state: .ended(.partly)))
        #expect(partly == .unverified && partly.look == .unverified)

        let mayHaveChanged = HUDActivity.resolve(companion: model, task: TaskView(state: .ended(.mayHaveChanged)))
        #expect(mayHaveChanged == .unverified && mayHaveChanged.look == .unverified)

        // Only verified TaskEnd.checked looks Done, including status "verified" where companion.outcome is nil.
        model.finishTask(status: "verified", text: "Verified.", listening: false)
        #expect(model.outcome == nil)
        let verified = HUDActivity.resolve(companion: model, task: TaskView(state: .ended(.checked("Verified."))))
        #expect(verified == .finished && verified.look == .done)
    }

    @Test func unverifiedIsDistinctFromBlockedAndSurvivesUnresolvedStop() {
        var model = CompanionModel()
        model.transition(to: .stopped, text: "Stopped. A desktop change may have occurred.")
        for end in [TaskEnd.mayHaveChanged, .sentNotChecked, .partly] {
            let task = TaskView(state: .ended(end))
            let uncertainStop = HUDActivity.resolve(companion: model, task: task)
            #expect(uncertainStop == .stoppedUnverified)
            #expect(uncertainStop.look == .unverified)
            #expect(uncertainStop.look != .blocked)
            #expect(uncertainStop.look != .stopped)
            #expect(uncertainStop.look != .done)
            #expect(uncertainStop.label.title == "Stopped · Check window")
            #expect(PanelState(task: task).look(in: .act) == .unverified)

            // Also matches canopy-331 (011d630e9): companion finished as unverified while session stopped.
            var unverifiedCompanion = CompanionModel()
            unverifiedCompanion.finishTask(status: "unverified", text: "Stopped. Check the window.", listening: false)
            let presentation = HUDPresentation.resolve(companion: unverifiedCompanion, task: task, wasStopped: true)
            #expect(presentation.activity == .stoppedUnverified)
            #expect(presentation.stoppedNeedsCheck)
            #expect(presentation.title == "Stopped · Check window")
            #expect(presentation.accessibilityValue == "Stopped · Check window")
            #expect(presentation.look == .unverified)
        }

        let cleanStop = HUDActivity.resolve(companion: model, task: TaskView(state: .ended(.stopped)))
        #expect(cleanStop == .stopped && cleanStop.look == .stopped)

        let takenOver = HUDActivity.resolve(companion: model, task: TaskView(state: .ended(.takenOver)))
        #expect(takenOver == .stopped && takenOver.look == .stopped)

        let failed = HUDActivity.resolve(companion: model, task: TaskView(state: .ended(.notPossible("Failed"))))
        #expect(failed == .blocked && failed.look == .blocked)
    }

    private func listeningPanel(task: TaskView = TaskView()) -> PanelState {
        var state = PanelState(task: task)
        state.liveCapture = true
        return state
    }

    @Test func waitingStopMicAndCapturePrecedenceStayConsistentAcrossHUDAndPanel() {
        var model = CompanionModel()
        model.transition(to: .listening)
        model.updateAudioLevel(0.6)

        // 1. Pending stop beats running, waiting and mic on both HUD and PanelState.
        let askingTask = TaskView(state: .asking)
        #expect(HUDActivity.resolve(companion: model, running: true, liveMic: true,
                                    task: askingTask, pendingReview: true, stopPending: true) == .thinking)
        var panelStopping = listeningPanel(task: askingTask)
        panelStopping.stopPending = true
        #expect(panelStopping.look(in: .act) == .thinking)

        // 2. Pending review beats live task, mic, and stale statusUpdate (.thinking).
        model.transition(to: .thinking, text: "Working…")
        #expect(HUDActivity.resolve(companion: model, running: true, liveMic: true,
                                    task: askingTask, pendingReview: true) == .waiting)
        let panelAsking = listeningPanel(task: askingTask)
        #expect(panelAsking.look(in: .act) == .waitingApproval)

        // 3. Clearing pending review while task resumes .working clears stale companion .confirming.
        model.transition(to: .confirming, text: "Review this step")
        let resumedWorking = TaskView(state: .working)
        #expect(HUDActivity.resolve(companion: model, running: true, liveMic: true,
                                    task: resumedWorking, pendingReview: false) == .working)

        // 4. Live task beats stale reply and live mic on both HUD and PanelState.
        model.displayReply("Old reply", listening: true)
        #expect(HUDActivity.resolve(companion: model, running: true, liveMic: true, task: resumedWorking) == .working)
        let panelRunning = listeningPanel(task: resumedWorking)
        #expect(panelRunning.look(in: .act) == .working)
        #expect(panelRunning.look(in: .guide) == .guiding)
        #expect(panelRunning.look(in: .watch) == .watching)

        // 5. Awaiting capture beats stale reply and prior outcomes, and never looks like listening.
        let requesting = HUDActivity.resolve(companion: model, requesting: true)
        #expect(requesting == .requesting && requesting.look == .thinking)

        // 6. Idle listening still shows listening when nothing higher is active.
        let panelIdleListening = listeningPanel()
        #expect(panelIdleListening.look(in: .act) == .listening)
    }

    @Test func guideWatchAndPausedStatesStayAligned() {
        var model = CompanionModel()
        model.transition(to: .acting, text: "Guiding step")
        #expect(HUDActivity.resolve(companion: model, running: true,
                                    task: TaskView(state: .working), mode: .guide) == .guiding)

        // Paused lesson must wait for user instead of looking actively guiding.
        model.transition(to: .guiding, text: "Lesson paused.")
        let paused = TaskView(state: .ended(.paused(until: Date().addingTimeInterval(90))))
        #expect(HUDActivity.resolve(companion: model, task: paused, mode: .guide) == .waiting)
        #expect(PanelState(task: paused).look(in: .guide) == .waitingApproval)

        // Active Watch uses Watching (not Sharing screen).
        let window = WatchWindowCandidate(appName: "Xcode")
        let idleModel = CompanionModel()
        let checking = HUDActivity.resolve(companion: idleModel,
                                           watch: .checking(kind: .build, window: window, failureOnly: false))
        let watching = HUDActivity.resolve(companion: idleModel,
                                           watch: .watching(.init(kind: .build, window: window)))
        #expect(checking == .watching && checking.look == .watching && checking.label.title == "Watching")
        #expect(watching == .watching && watching.look == .watching && watching.label.title == "Watching")
        #expect(HUDActivity.resolve(companion: idleModel,
                                    watch: .finished(.init(kind: .build, window: window))) == .finished)
        #expect(HUDActivity.resolve(companion: idleModel,
                                    watch: .failed(.init(kind: .build, window: window))) == .blocked)
        #expect(HUDActivity.resolve(companion: idleModel,
                                    watch: .timedOut(kind: .build, window: window, elapsedSeconds: 600)) == .stopped)
    }

    @Test func privacyFactsStayOrthogonalToPipFace() {
        let model = ModelRow(id: "openai:gpt", name: "GPT", company: "OpenAI", state: .working)
        let states: [TaskView] = [
            TaskView(state: .idle),
            TaskView(state: .looking),
            TaskView(state: .working),
            TaskView(state: .asking),
            TaskView(state: .ended(.reply("Answer"))),
            TaskView(state: .ended(.checked("Verified"))),
            TaskView(state: .ended(.sentNotChecked)),
            TaskView(state: .ended(.partly)),
            TaskView(state: .ended(.mayHaveChanged)),
            TaskView(state: .ended(.notPossible("Blocked"))),
            TaskView(state: .ended(.stopped)),
            TaskView(state: .ended(.takenOver)),
            TaskView(state: .ended(.paused(until: Date().addingTimeInterval(60)))),
            TaskView(state: .ended(.question("Which file?")))
        ]
        for task in states {
            var standard = PanelState(task: task, model: model)
            standard.isPrivate = false
            standard.savedRecipients = SavedRecipients(main: .company("OpenAI"))
            standard.plannerCompanies = ["OpenAI"]
            standard.checkerCompany = "Anthropic"

            var privateLocal = PanelState(task: task, model: model)
            privateLocal.isPrivate = true
            privateLocal.savedRecipients = SavedRecipients(main: .onThisMac)
            privateLocal.plannerCompanies = []
            privateLocal.checkerCompany = nil

            for mode in PipMode.allCases {
                #expect(standard.look(in: mode) == privateLocal.look(in: mode),
                        "Privacy facts altered face for \(task.state) in \(mode)")
            }
        }
    }

    @Test @MainActor func liveSessionHUDActivityHonorsRealRuntimeProducersAndPrivacyOrthogonality() async throws {
        let domain = "HUDMapping." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        defer { session.emergencyStop() }

        // 1. Local memory reply -> .reply with .idle look (never .done).
        session.showLocalMemoryReply("You edited Notes yesterday.")
        #expect(session.hudActivity() == .reply)
        #expect(session.hudActivity().look == .idle)
        #expect(PanelState(task: session.taskView, model: .init(id: "ollama:local", name: "Local", state: .working))
            .look(in: .act) == .idle)

        // 2. Private mode does not alter the face.
        session.conversations.setPrivate(true)
        session.showLocalMemoryReply("Saved history is unavailable in Private mode.")
        #expect(session.hudActivity() == .reply && session.hudActivity().look == .idle)
        session.conversations.setPrivate(false)

        // 3. Pending review beats statusUpdate clobbering companion to .thinking, and clears when approved.
        session.isRunning = true
        session.taskView = TaskView(state: .working)
        session.pendingApproval = "Review this step"
        session.companion.transition(to: .thinking, text: "Working…")
        #expect(session.hudActivity() == .waiting && session.hudActivity().look == .waitingApproval)
        session.pendingApproval = nil
        session.companion.transition(to: .confirming, text: "Stale confirming")
        #expect(session.hudActivity() == .working && session.hudActivity().look == .working)

        // 4. Pause draining (correctionPhase == .draining) shows .thinking (never .stopped).
        session.correctionPhase = .draining
        #expect(session.hudActivity() == .thinking && session.hudActivity().look == .thinking)
        session.correctionPhase = .idle

        // 5. Unverified completed task (sent step, no verified action) -> .unverified, never .done.
        session.isRunning = true
        try #require(session.beginTurn(goal: "Type hello", target: nil, mode: .drive))
        session.taskView.steps = [TaskStepItem(id: 0, text: "Type hello", mark: .sent)]
        await session.handleServerEvent(.taskUpdated(status: "completed", summary: "Done"))
        #expect(session.taskView.state == .ended(.sentNotChecked))
        #expect(session.hudActivity() == .unverified)
        #expect(session.hudActivity().look == .unverified)

        // 6. Verified task -> .finished (.done).
        session.isRunning = true
        try #require(session.beginTurn(goal: "Click Save", target: nil, mode: .drive))
        session.taskView.steps = [TaskStepItem(id: 0, text: "Click Save", mark: .checked)]
        await session.handleServerEvent(.taskUpdated(status: "verified", summary: "Saved"))
        #expect(session.taskView.state == .ended(.checked("Saved")))
        #expect(session.hudActivity() == .finished)
        #expect(session.hudActivity().look == .done)

        // 7. No-model blocker -> .noModel on HUD and PanelState.
        session.isRunning = true
        try #require(session.beginTurn(goal: "Summarize", target: nil, mode: .dryRun))
        await session.handleServerEvent(.taskUpdated(status: "no_model", summary: "No model"))
        #expect(session.taskView.blocker == .noModel)
        #expect(session.hudActivity() == .noModel)
        #expect(session.hudActivity().look == .noModel)

        // 8. Secret-in-request admission refusal -> .blocked on HUD even without companion change.
        session.taskView = TaskView()
        session.companion = CompanionModel()
        #expect(!session.admitRequest("Use password super-secret-pass-123"))
        #expect(session.hudActivity() == .blocked && session.hudActivity().look == .blocked)
    }

    @Test func collapsedHUDAndExpandedPanelAgreeOnEverySharedTaskEndAndBlocker() {
        let model = ModelRow(id: "ollama:local", name: "Local", state: .working)
        let ends: [TaskEnd] = [
            .reply("Answer"),
            .checked("Verified"),
            .sentNotChecked,
            .partly,
            .mayHaveChanged,
            .notPossible("Blocked"),
            .needsWholeRequest(pending: "send it"),
            .question("Which window?"),
            .stopped,
            .takenOver,
            .paused(until: Date().addingTimeInterval(60))
        ]
        for end in ends {
            let task = TaskView(state: .ended(end))
            let panelLook = PanelState(task: task, model: model).look(in: .act)
            let hudLook = HUDActivity.resolve(companion: CompanionModel(), task: task).look
            #expect(hudLook == panelLook, "HUD (\(hudLook)) and Panel (\(panelLook)) disagreed on \(end)")
        }

        let blockers: [Blocker] = [
            .noModel, .signedOut, .planUsedUp(resets: nil), .badKey, .chargesUnclear(canAccept: true),
            .chargesUnclear(canAccept: false), .modelRetired("Old"), .priceUnknown, .offline, .slow,
            .localServerOff, .spendingLimit(2), .noAccessibility, .permissionLost, .noScreenRecording,
            .needsNamesAndText, .noWindow, .unreadableWindow, .windowTooBig, .needsPointer,
            .noInputMonitoring, .passwordOnScreen, .secretOnScreen, .secretInRequest, .humanCheck,
            .helperRestarted(changed: nil), .busy
        ]
        for blocker in blockers {
            let task = TaskView(blocker: blocker)
            let panelLook = PanelState(task: task, model: model).look(in: .act)
            let hudLook = HUDActivity.resolve(companion: CompanionModel(), task: task).look
            #expect(hudLook == panelLook, "HUD (\(hudLook)) and Panel (\(panelLook)) disagreed on \(blocker)")
        }
    }

    @Test @MainActor func baselineProbesCoverUnconfirmedSharingPendingMicAndConfirmedSharingOverOldOutcome() throws {
        let domain = "HUDProbes." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        defer { session.emergencyStop() }

        // Probe 1: configureScreenCapture before stream publication must NOT show active capture or phantom mic.
        let pid: pid_t = 42_420
        let window = AXUIElementCreateApplication(pid)
        let target = try #require(DesktopTarget(pid: pid, bundle: "test.probe.window", window: window))
        session.configureScreenCapture(target)
        #expect(session.screenCaptureEnabled)
        #expect(!session.hudSharingConfirmed)
        #expect(session.hudSharingRequested)
        let pendingShare = session.hudPresentation()
        #expect(pendingShare.activity == .requestingScreen)
        #expect(pendingShare.look == .thinking)
        #expect(pendingShare.microphone == .off)
        #expect(pendingShare.screen == .requested)
        #expect(pendingShare.title == "Window capture requested")
        #expect(pendingShare.captureDisclosure == nil)
        #expect(pendingShare.accessibilityValue == "Window capture requested")
        #expect(pendingShare.canStop)

        // Probe 2: pending live microphone uses mic-only label with zero phantom screen capture.
        session.endSharing()
        session.micEnabled = true
        session.isLiveStreaming = false
        session.requestedVoice = nil
        #expect(!session.hudLiveMic)
        #expect(session.hudMicRequested)
        let pendingMic = session.hudPresentation()
        #expect(pendingMic.activity == .requesting)
        #expect(pendingMic.look == .thinking)
        #expect(pendingMic.microphone == .requested)
        #expect(pendingMic.screen == .off)
        #expect(pendingMic.title == "Mic requested")
        #expect(pendingMic.captureDisclosure == nil)
        #expect(pendingMic.accessibilityValue == "Mic requested")
        #expect(pendingMic.canStop)

        // Confirmed live mic requires confirmedVoice != nil (matching canopy-203).
        session.isLiveStreaming = true
        #expect(!session.hudLiveMic) // Still unconfirmed without requestedVoice!
        session.requestedVoice = VoiceRoute(selection: UUID(), language: "en")
        #expect(session.hudLiveMic)
        #expect(!session.hudMicRequested)
        let liveMic = session.hudPresentation()
        #expect(liveMic.activity == .listening)
        #expect(liveMic.microphone == .live)
        #expect(liveMic.screen == .off)
        #expect(liveMic.accessibilityValue == "Listening")

        // Probe 3: current confirmed screen sharing remains visible over an older unverified/reply/finished outcome.
        var oldOutcome = CompanionModel()
        oldOutcome.finishTask(status: "unverified", text: "Older unverified task", listening: false)
        let oldTask = TaskView(state: .ended(.sentNotChecked))
        let confirmedShare = HUDPresentation.resolve(companion: oldOutcome, sharing: true, task: oldTask)
        #expect(confirmedShare.activity == .sharing)
        #expect(confirmedShare.look == .watching)
        #expect(confirmedShare.microphone == .off)
        #expect(confirmedShare.screen == .live)
        #expect(confirmedShare.title == "Window capture active")
        #expect(confirmedShare.accessibilityValue == "Window capture active")

        // Capture matrix: both requested, mic live + screen requested, neither.
        let bothPending = HUDPresentation.resolve(companion: CompanionModel(), requesting: true, sharingRequested: true)
        #expect(bothPending.activity == .requesting && bothPending.look == .thinking)
        #expect(bothPending.microphone == .requested && bothPending.screen == .requested)
        #expect(bothPending.compactLabel?.title == "Mic requested · Window capture requested")
        #expect(bothPending.startupAwareTitle == "Connecting… · Mic off · Window capture requested")
        #expect(bothPending.canStop)

        let micLiveScreenPending = HUDPresentation.resolve(companion: CompanionModel(), liveMic: true, sharingRequested: true)
        #expect(micLiveScreenPending.activity == .listening)
        #expect(micLiveScreenPending.compactLabel?.title == "Listening · Window capture requested")
        #expect(micLiveScreenPending.canStop)

        let neither = HUDPresentation.resolve(companion: CompanionModel())
        #expect(neither.activity == .idle && neither.compactLabel == nil && neither.accessibilityValue == "Ready" && !neither.canStop)
    }

    @Test func takeoverGuidanceOverridesPinnedFeedbackOnlyAfterConfirmation() {
        var companion = CompanionModel()
        companion.displayVoiceFeedback("Still paused")
        let task = TaskView(state: .ended(.takenOver))
        let pending = HUDPresentation.resolve(companion: companion, liveMic: true, reconnectingMic: true,
                                              controlsOnly: true, task: task)
        #expect(pending.accessibilityValue.contains("Mic on · Reconnecting"))
        #expect(!pending.accessibilityValue.contains("Say Stop"))
        let confirmed = HUDPresentation.resolve(companion: companion, liveMic: true, controlsOnly: true,
                                                task: task)
        #expect(confirmed.activity == .waiting)
        #expect(confirmed.accessibilityValue == "Paused · Mic on · Say Stop or Mic off. Type Resume to continue.")
        #expect(confirmed.startupAwareTitle == confirmed.accessibilityValue)
        #expect(confirmed.compactLabel?.title == confirmed.accessibilityValue)
        let spoken = HUDPresentation.resolve(companion: companion, liveMic: true, controlsOnly: true,
                                             spokenContinue: true, task: task)
        #expect(spoken.accessibilityValue.contains("Finish editing, then say Continue"))
        #expect(!spoken.accessibilityValue.contains("Type Resume"))
        let off = HUDPresentation.resolve(companion: companion, controlsOnly: true, spokenContinue: true, task: task)
        #expect(!off.accessibilityValue.contains("say Continue"))
        #expect(off.microphone == .off)
        #expect(!off.accessibilityValue.contains("Say Stop"))
    }

    @Test func handoffDisclosesRetainedCaptureWhileForwardingIsPaused() {
        let status = HUDPresentation.resolve(companion: CompanionModel(), liveMic: true,
                                             reconnectingMic: true, sharingRequested: true)
        #expect(status.microphone == .live)
        #expect(status.screen == .requested)
        #expect(status.accessibilityValue.contains("Mic on · Reconnecting"))
        #expect(status.accessibilityValue.contains("Window capture requested"))
        #expect(status.startupAwareTitle == status.accessibilityValue)
        for (end, title) in [(TaskEnd.stopped, "Stopped"), (.paused(until: .distantFuture), "Paused")] {
            let stopped = HUDPresentation.resolve(companion: CompanionModel(), liveMic: true,
                                                  reconnectingMic: true, task: TaskView(state: .ended(end)))
            #expect(stopped.accessibilityValue == title + " · Mic on · Reconnecting")
            #expect(stopped.startupAwareTitle == stopped.accessibilityValue)
        }
        let ready = HUDPresentation.resolve(companion: CompanionModel(), liveMic: true)
        #expect(ready.accessibilityValue == "Listening")
    }

    @Test func projectedHUDStatusKeepsMicAndScreenPersistentAlongsideTaskApprovalAndStop() {
        var model = CompanionModel()
        model.transition(to: .acting, text: "Acting")
        let running = HUDPresentation.resolve(
            companion: model, running: true, liveMic: true, sharing: true,
            task: TaskView(state: .working), mode: .act
        )
        #expect(running.activity == .working && running.look == .working)
        #expect(running.microphone == .live && running.screen == .live)
        #expect(running.captureDisclosure == "Mic on · Window capture active")
        #expect(running.compactLabel?.title == "Working · Mic on · Window capture active")
        #expect(running.accessibilityValue == "Working · Mic on · Window capture active")
        #expect(running.canStop)

        // Guide -> waiting for decision -> acting continuity preserves verified capture disclosure.
        let waiting = HUDPresentation.resolve(
            companion: model, running: true, liveMic: true, sharingRequested: true,
            task: TaskView(state: .asking), mode: .guide, pendingReview: true
        )
        #expect(waiting.activity == .waiting && waiting.look == .waitingApproval)
        #expect(waiting.compactLabel?.title == "Waiting for review · Mic on · Window capture requested")
        #expect(waiting.accessibilityValue == "Waiting for review · Mic on · Window capture requested")
        #expect(waiting.canStop)

        // Mid-task pause drain distinguishes Pausing from Stopping and uncertainty.
        let pausing = HUDPresentation.resolve(
            companion: model, running: true, liveMic: true, task: TaskView(state: .working), pausing: true
        )
        #expect(pausing.activity == .thinking && pausing.title == "Pausing")
        #expect(pausing.compactLabel?.title == "Pausing · Mic on")
        #expect(!pausing.stoppedNeedsCheck && pausing.canStop)

        // Paused checkpoint distinguishes Paused from approval card and uncertainty.
        let paused = HUDPresentation.resolve(
            companion: CompanionModel(), liveMic: true,
            task: TaskView(state: .ended(.paused(until: Date().addingTimeInterval(60))))
        )
        #expect(paused.activity == .waiting && paused.look == .waitingApproval)
        #expect(paused.title == "Paused")
        #expect(paused.compactLabel?.title == "Paused · Mic on")
        #expect(!paused.stoppedNeedsCheck)

        // Permission/pointer blockers never show Ready, including canopy-330 companion.finishTask(blocked) + clear to idle.
        var blockedCompanion = CompanionModel()
        blockedCompanion.finishTask(status: "blocked", text: "Pip needs your OK.", listening: false)
        for blocker in [Blocker.needsPointer, .needsNamesAndText, .noWindow] {
            let waitingBlocker = HUDPresentation.resolve(companion: blockedCompanion, task: TaskView(blocker: blocker))
            #expect(waitingBlocker.activity == .waiting && waitingBlocker.look == .waitingApproval)
            #expect(waitingBlocker.accessibilityValue != "Ready")
        }
        blockedCompanion.transition(to: .idle, text: "Ready")
        let clearedPointer = HUDPresentation.resolve(companion: blockedCompanion, task: TaskView())
        #expect(clearedPointer.activity == .idle && clearedPointer.accessibilityValue == "Ready")
        for blocker in [Blocker.noAccessibility, .permissionLost, .noScreenRecording, .noInputMonitoring] {
            let permBlocker = HUDPresentation.resolve(companion: CompanionModel(), task: TaskView(blocker: blocker))
            #expect(permBlocker.activity == .blocked && permBlocker.look == .blocked)
            #expect(permBlocker.accessibilityValue != "Ready")
        }

        // PanelState dictation compatibility helper (for canopy-203 integration).
        let idle = PanelState(model: .init(id: "ollama:local", name: "Local", state: .working))
        #expect(PipPresentation.panelLook(state: idle, mode: .act, dictation: .preparing) == .thinking)
        #expect(PipPresentation.panelLook(state: idle, mode: .act, dictation: .listening) == .listening)
        #expect(PipPresentation.panelLook(state: idle, mode: .act, dictation: .transcribing) == .working)
        #expect(PipPresentation.panelLook(state: idle, mode: .act, dictation: .idle, hasPendingTranscript: true) == .waitingApproval)
    }
}
