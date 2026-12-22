import CanopyBrainClient
import CanopySpeech
import Foundation
import Testing
@testable import Canopy

@Suite("Setup onboarding pages")
struct SetupOnboardingPageTests {
    @Test func permissionRowsFoldTheFirstGap() {
        #expect(SetupPermissionFocus.rows([true, false, false]) == [.done, .current, .waiting])
        #expect(SetupPermissionFocus.rows([false, true, false]) == [.current, .done, .waiting])
        #expect(SetupPermissionFocus.rows([true, true, true]) == [.done, .done, .done])
        let permissions = PermissionSnapshot(
            screenRecording: true,
            accessibility: false,
            microphone: false,
            inputMonitoring: true,
            camera: true
        )
        let everything = InputModalityPreferences(microphoneOptIn: true, screenImagesOptIn: true, cameraOptIn: true, inputAuthorityOptIn: true)
        #expect(SetupPermissionActions.needed(InputModalityPreferences()) == [.accessibility])
        #expect(SetupPermissionActions.needed(InputModalityPreferences(inputAuthorityOptIn: true)) == [.accessibility, .inputMonitoring])
        #expect(Set(SetupPermissionActions.needed(everything)) == Set(CanopyPermission.allCases))
        #expect(SetupPermissionActions.allowedCount(SetupPermissionActions.needed(everything), permissions) == 3)
    }

    @Test func permissionButtonsDoNotPromptWhenAlreadyDecided() {
        #expect(SetupPermissionActions.button(permission: .accessibility, granted: true, microphone: .notDetermined, canPromptMicrophone: true) == nil)
        for permission in [CanopyPermission.accessibility, .inputMonitoring, .screenRecording, .camera] {
            #expect(SetupPermissionActions.button(permission: permission, granted: false, microphone: .notDetermined, canPromptMicrophone: true) == .ask)
            #expect(SetupPermissionActions.button(permission: permission, granted: false, asked: true, microphone: .notDetermined, canPromptMicrophone: true) == .openSettings)
            #expect(SetupPermissionActions.nextStep(permission).contains(permission.settingsName))
        }
        #expect(SetupPermissionActions.button(permission: .microphone, granted: false, microphone: .notDetermined, canPromptMicrophone: true) == .allowMicrophone)
        #expect(SetupPermissionActions.button(permission: .microphone, granted: false, microphone: .notDetermined, canPromptMicrophone: false) == .openSettings)
        #expect(SetupPermissionActions.button(permission: .microphone, granted: false, microphone: .denied, canPromptMicrophone: true) == .openSettings)
        #expect(SetupPermissionActions.button(permission: .microphone, granted: false, microphone: .authorized, canPromptMicrophone: true) == .recheck)
        #expect(SetupPermissionActions.microphoneNote(granted: false, access: .restricted)?.contains("restricts") == true)
        #expect(SetupPermissionActions.microphoneNote(granted: true, access: .denied) == nil)
    }

    @Test func voiceLanguagesMatchAppleIdentifiers() {
        let supported = ["en_IN", "hi-IN"]
        #expect(SetupVoiceLanguages.listed("en-IN", in: supported))
        #expect(!SetupVoiceLanguages.listed("en-US", in: supported))
        #expect(SetupVoiceLanguages.listed("hi-IN", in: supported))
        #expect(SetupVoiceChoice.hindiNote(appleListed: true, whisperTool: false, whisperModel: false).contains("lists Hindi"))
        #expect(SetupVoiceChoice.hindiNote(appleListed: false, whisperTool: false, whisperModel: false).contains("does not list Hindi"))
        #expect(SetupVoiceChoice.hindiNote(appleListed: false, whisperTool: true, whisperModel: false).contains("Nothing is downloaded"))
    }

    @Test @MainActor func reopeningVoiceUsesSharedProviderOverOldSetupOptIn() throws {
        let (model, defaults, suite) = try makeModel()
        defer { defaults.removePersistentDomain(forName: suite) }
        SetupVoiceChoice.useTextOnly(model)
        let saved = VoiceSelection(.whisper, language: .hinglish, revision: VoiceRoute.revision)
        defaults.set(try JSONEncoder().encode(saved), forKey: VoiceChoice.key)
        let choice = VoiceChoice(defaults: defaults, environment: [:], helper: nil)
        let page = SetupVoicePage(model: model, choice: choice, supportedLocales: [])
        #expect(page.voiceInputEnabled)
        #expect(!model.inputPreferences.microphoneOptIn)
        SetupVoiceChoice.optInToMicrophone(model)
        choice.choose(.typing, language: .english)
        #expect(!page.voiceInputEnabled)
        #expect(!SetupVoicePage(model: model, choice: choice, supportedLocales: []).voiceInputEnabled)
    }

    @Test @MainActor func textOnlyKeepsTypedInputAndDropsTheMicrophoneOptIn() throws {
        let (model, defaults, suite) = try makeModel()
        defer { defaults.removePersistentDomain(forName: suite) }
        model.inputPreferences.microphoneOptIn = true
        model.inputPreferences.screenImagesOptIn = true
        SetupVoiceChoice.useTextOnly(model)
        #expect(model.inputPreferences.typedInputEnabled)
        #expect(!model.inputPreferences.microphoneOptIn)
        #expect(model.inputPreferences.screenImagesOptIn)
        SetupVoiceChoice.optInToMicrophone(model)
        #expect(model.inputPreferences.microphoneOptIn)
        #expect(model.inputPreferences.typedInputEnabled)
    }

    @Test @MainActor func practicePreviewAndMilestonesStayTruthful() throws {
        let (model, defaults, suite) = try makeModel()
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(model.preflightReport == nil)
        let preview = model.runLocalDryRun()
        #expect(preview.isSimulation)
        #expect(!preview.isLiveConnection)
        #expect(!preview.grantedLiveAuthority)
        #expect(!model.practiceState.practicedGuide)

        let original = model.practiceState.currentContent
        model.practiceGuideOnDisposableTarget()
        #expect(model.practiceState.currentContent == original)
        model.grantDriveSeparatelyForPractice()
        #expect(model.practiceState.driveGrantedSeparately)
        #expect(!model.practiceState.liveAuthorityActive)
        model.beginAndApplyDisposableChange()
        #expect(model.practiceState.currentContent == model.practiceState.proposedContent)
        model.triggerStopInterruptDuringPractice()
        #expect(model.practiceState.triggeredStopInterrupt)
        #expect(!model.practiceState.liveAuthorityActive)
        #expect(model.verifyDisposableChange())
        #expect(model.trySupportedUndoOnDisposableTarget())
        #expect(model.practiceState.currentContent == model.practiceState.initialContent)

        let lines = SetupPracticeFeedback.lines(
            model.practiceState,
            driveOptIn: model.inputPreferences.inputAuthorityOptIn
        )
        #expect(lines.contains { $0.contains("Practice control was allowed for this note.") })
        #expect(lines.contains { $0.contains("Live authority is inactive.") })
        #expect(lines.contains { $0.contains("separate setting") })
        #expect(lines.contains { $0.contains("Execution authority is revoked.") })
        #expect(lines.contains { $0.contains("Undo restored the original practice note.") })
        #expect(!SetupPracticeFeedback.mentionsApproval(lines))
        let summary = model.generateWrittenReadinessSummary()
        #expect(summary.contains("Simulation (Dry Run)"))
        #expect(!summary.localizedCaseInsensitiveContains("approved"))

        let report = model.runPreflightChecks()
        #expect(!report.isMutating)
        #expect(report.items.contains { $0.actionableFix != nil })
    }

    @Test @MainActor func practiceSequenceAndEarlyStop() throws {
        let (model, defaults, suite) = try makeModel()
        defer { defaults.removePersistentDomain(forName: suite) }
        for (index, step) in [PracticeStep.guide, .consent, .edit, .stop, .verify, .undo, .complete].enumerated() {
            #expect(step.heroStep == index)
            #expect(!model.practiceState.liveAuthorityActive)
            #expect(!model.practiceState.connectionKind.isLiveConnection)
            #expect(!model.inputPreferences.inputAuthorityOptIn)
            let note = model.practiceState
            #expect(note.currentContent == ((3...5).contains(index) ? note.proposedContent : note.initialContent))
            #expect(PracticeStep(model.practiceState) == step)
            step.perform(model)
        }
        #expect(PracticeStep(model.practiceState) == .guide)
        PracticeStep.guide.perform(model)
        PracticeStep.consent.perform(model)
        model.triggerStopInterruptDuringPractice()
        PracticeStep.edit.perform(model)
        #expect(PracticeStep(model.practiceState) == .interrupted)
        #expect(PracticeStep(model.practiceState).heroStep == 4)
        #expect(!model.practiceState.appliedChange)
        #expect(!model.inputPreferences.inputAuthorityOptIn)
        PracticeStep.interrupted.perform(model)
        #expect(PracticeStep(model.practiceState) == .guide)
    }

    @Test @MainActor func practiceCannotGrantControlAfterLiveHandshake() throws {
        let (model, defaults, suite) = try makeModel()
        defer { defaults.removePersistentDomain(forName: suite) }
        model.applyPreset(.localOllama)
        PracticeStep.guide.perform(model)
        let before = model.practiceState
        let echo: [String: Any] = [
            "max_spend_usd": model.maxSpendUSD, "local_only": model.noRemoteSharing,
            "integration_mode": model.integrationMode.rawValue, "route_digest": model.currentRouteDigest(),
            "providers": ["ollama:qwen2.5-vl"],
        ]
        let handshake = model.confirmRunningBrainHandshake(echoData: echo, sessionID: "offline-fixture")
        try #require(handshake.isVerified)
        #expect(!PracticeStep.consent.canPerform(model))
        PracticeStep.consent.perform(model)
        #expect(model.practiceState == before)
        #expect(!model.practiceState.driveGrantedSeparately)
    }

    @Test func pagesDoNotScrollOrActOnAppear() throws {
        let permissions = try source("SetupPermissionsPage.swift")
        let voice = try source("SetupVoicePage.swift")
        let practice = try source("SetupPracticePage.swift")
        for page in [permissions, voice, practice] {
            #expect(!page.contains("ScrollView"))
            #expect(!page.contains("onAppear"))
            #expect(!page.contains("CGRequest"))
            #expect(!page.contains("AXIsProcessTrustedWithOptions"))
            #expect(!page.contains("requestAccess"))
            #expect(page.contains("set: {"))
        }
        #expect(permissions.contains("didBecomeActiveNotification"))
        #expect(permissions.contains("refreshPermissions()"))
        #expect(permissions.components(separatedBy: "PermissionManager.ask").count == 2)
        #expect(permissions.contains("await ask(permission)"))
        #expect(!voice.contains("VoiceControls("))
        #expect(voice.contains("useTextOnly"))
        #expect(voice.contains("hi-IN"))
        #expect(practice.contains("runLocalDryRun()"))
        #expect(practice.contains("triggerStopInterruptDuringPractice()"))
        #expect(practice.contains("trySupportedUndoOnDisposableTarget()"))
        #expect(practice.contains("generateWrittenReadinessSummary()"))
        #expect(practice.contains("runPreflightChecks()"))
        #expect(practice.components(separatedBy: "runPreflightChecks()").count == 2)
        #expect(practice.contains("Preflight and troubleshooting"))
        #expect(practice.contains("Allow practice control"))
        #expect(!practice.contains("inputAuthorityOptIn ="))
        #expect(permissions.contains("inputAuthorityOptIn"))
        #expect(permissions.contains("Practice does not change this switch."))
    }

    @MainActor
    private func makeModel() throws -> (FirstRunSetupModel, UserDefaults, String) {
        let suite = "canopy.setup-pages.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let dependencies = FirstRunDependencies(
            permissionProvider: {
                PermissionSnapshot(
                    screenRecording: false,
                    accessibility: false,
                    microphone: false,
                    inputMonitoring: false,
                    camera: false
                )
            },
            desktopPreflightProvider: {
                [NonmutatingDesktopProbeFinding(targetName: "Practice note", message: "Readable.", blocked: false)]
            },
            now: { Date(timeIntervalSince1970: 1_766_200_000) }
        )
        return (
            FirstRunSetupModel(
                defaults: defaults,
                secretStore: InMemorySecretStore(),
                dependencies: dependencies
            ),
            defaults,
            suite
        )
    }

    private func source(_ name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appending(path: "Sources/Canopy/\(name)"), encoding: .utf8)
    }
}
