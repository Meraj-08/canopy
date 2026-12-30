import ApplicationServices
@testable import CanopyBrainClient
import CryptoKit
import Foundation
import Testing
@testable import Canopy
@testable import CanopySpeech

@MainActor
struct VoiceSetupTests {
    @MainActor
    private final class Inputs {
        var devices: [VoiceInputDevice] = []
        var target: DesktopTarget?
    }

    private struct Offline: WhisperDownloadTransport, WhisperModelSelfTest {
        func response(for request: URLRequest) async throws -> WhisperDownloadResponse {
            Issue.record("Voice setup must not download a managed copy")
            throw WhisperBaseError.invalidResponse
        }

        func preflight() async throws {}
        func run(model: URL) async throws {
            #expect(try Data(contentsOf: model) == Data("fixture".utf8))
        }
    }

    @Test func hiddenAndPendingDraftKeepTheirWarningsAndRequireAnotherClick() throws {
        let id = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        let choice = VoiceChoice(defaults: defaults, environment: [:], helper: URL(fileURLWithPath: "/fixture"), listMicrophones: { [] })
        let session = LiveSessionController(defaults: defaults, foreground: {
            Issue.record("Must stay off before setup")
            return nil
        }, voiceChoice: choice)
        session.setHUDVisible(false)
        session.statusLine = "Check the window before continuing."
        session.setMicrophoneEnabled(true)
        #expect(session.voiceStartIssue == .hidden)
        #expect(!session.micEnabled)
        session.setHUDVisible(true)
        #expect(session.voiceStartIssue == nil)
        #expect(!session.liveEnabled)
        session.draft.pendingTranscript = "Keep this draft"
        session.setMicrophoneEnabled(true)
        #expect(session.voiceStartIssue == .pendingTranscript)
        #expect(session.draft.pendingTranscript == "Keep this draft")
        session.draft.pendingTranscript = nil
        #expect(session.voiceStartIssue == nil)
        session.setMicrophoneEnabled(true)
        #expect(session.voiceStartIssue == .whisper)
        #expect(session.voiceStartIssue?.settings == .voice)
        session.requestVoiceSettings()
        #expect(session.requestedSettingsPage == .voice)
        #expect(session.voiceStartIssue == nil)
        #expect(session.statusLine == "Check the window before continuing.")
        #expect(session.needsVoicePlanner)
        #expect(!session.liveEnabled && session.requestedVoice == nil)
    }

    private func whisperFixture(defaults: UserDefaults, home: URL) throws -> (VoiceChoice, Inputs, URL, Data) {
        let directory = home.appendingPathComponent("Library/Application Support/Canopy/SpeechModels")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent(WhisperModel.base.filename)
        let bytes = Data("fixture".utf8)
        try bytes.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let pin = WhisperBasePin(revision: VoiceRoute.revision, byteCount: Int64(bytes.count),
                                 sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        let store = WhisperBaseStore(home: home, pin: pin, transport: Offline(), selfTest: Offline())
        let inputs = Inputs()
        let choice = VoiceChoice(defaults: defaults, stores: [.base: store], environment: [:], helper: home,
                                 listMicrophones: { inputs.devices })
        return (choice, inputs, url, bytes)
    }

    @Test func voiceSettingsSaveLaunchOptInWithoutStartingCapture() async throws {
        let mac = TestMac()
        defer { mac.erase() }
        mac.granted = [.microphone]
        let (choice, _, _, _) = try whisperFixture(defaults: mac.defaults, home: mac.folder)
        choice.prepare(.base, download: false)
        for _ in 0..<200 where choice.busy { try await Task.sleep(for: .milliseconds(10)) }
        try #require(choice.liveRoute() != nil)
        let run = mac.launch(voiceChoice: choice)
        #expect(!run.choices.listenOnOpen && !run.settings.content.listenOnOpen)
        var content = run.settings.content
        content.listenOnOpen = true
        run.settings.apply(content)
        #expect(run.choices.listenOnOpen && !run.session.liveEnabled)
        #expect(mac.launch().settings.content.listenOnOpen)
    }

    @Test(arguments: ["nextRequest", "escapeDuring", "escapeAcross", "escapeAfter", "guideEscape",
                      "takeover", "takeoverResume", "takeoverLost", "takeoverFailure", "takeoverLegacy", "failedReconnect"])
    func stopReconfirmsExistingCaptureOffline(_ ending: String) async throws {
        let id = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        defer {
            try? FileManager.default.removeItem(at: home)
            defaults.removePersistentDomain(forName: id)
        }
        let (choice, inputs, _, _) = try whisperFixture(defaults: defaults, home: home)
        choice.prepare(.base, download: false)
        for _ in 0..<200 where choice.busy { try await Task.sleep(for: .milliseconds(10)) }
        let original = try #require(choice.liveRoute())
        inputs.target = try #require(DesktopTarget(pid: 100001, bundle: "test.editor", window: nil))
        let takeover = ending.hasPrefix("takeover")
        let session = LiveSessionController(defaults: defaults, foreground: { inputs.target }, voiceChoice: choice,
                                            isolatedWriter: try ExecutionBroker(directory: home))
        if takeover {
            try #require(session.preferences.update {
                $0.driveConsent = true
                $0.confirmations = true
                $0.localOnly = true
            })
        }
        defer { session.emergencyStop() }
        session.setHUDVisible(true)
        session.activeMode = takeover ? .drive : .guide
        session.microphoneAllowed = { true }
        session.accessibilityAllowed = { true }
        session.captureDeviceCurrent = { true }
        let device = UUID()
        session.captureID = device
        session.micEnabled = true
        session.isLiveStreaming = true
        session.requestedVoice = original
        session.lastAudio = .now
        session.boundTarget = inputs.target

        // The only transport is an unopened connection. The controller still
        // performs route selection, target checks, confirmation and turn admission.
        @MainActor func install(_ owner: LiveSessionController) throws -> BrainConnection {
            let gate = LiveExecutionAuthority(mode: owner.activeMode, controlsOnly: owner.listeningWhileTakenOver)
            try #require(gate.admit { { true } })
            let conn = BrainConnection(authority: gate)
            owner.connection = conn
            owner.authority = gate
            owner.connectedMode = owner.activeMode
            return conn
        }
        var registrations = 0
        var guideKey: LiveSessionController.EscapeHandler?
        session.registerEscapeMonitor = { trigger in
            registrations += 1
            var first: Double?
            guideKey = { now in
                if let first, let now, now - first <= 600 { trigger(now) }
                else { first = now }
            }
        }
        session.configureSessionEscape(mode: session.activeMode)
        let checkpoint = UUID()
        let retired = try install(session)
        try #require(session.beginLiveVoiceTurn(requestID: "prior", on: retired))
        session.taskStarted = true
        session.pendingApproval = "Old edit"
        session.screenCaptureEnabled = true
        session.livePartialTranscript = "Discard me"
        let sampleBeforeStop = ContinuousClock.now
        let oldMedia = session.mediaGeneration
        var connections = 0
        var starts = 0
        session.handoffConnect = { owner in
            connections += 1
            if ending == "takeoverFailure" { throw CancellationError() }
            _ = try install(owner)
            owner.configureSessionEscape(mode: owner.activeMode)
        }
        session.handoffStart = { [weak session] conn, route, drive, controlsOnly in
            let owner = try #require(session)
            starts += 1
            #expect(controlsOnly == takeover)
            #expect(drive == takeover)
            #expect(conn !== retired)
            #expect(owner.captureID == device)
            #expect(route.recording != original.recording && route.selection == original.selection)
            #expect(owner.audioDestination(captured: .now) == nil)
            #expect(!owner.beginLiveVoiceTurn(requestID: "too-early", on: conn))
            #expect(!owner.hudControlsOnly)
            #expect(!owner.hudPresentation().accessibilityValue.contains("Say Stop"))
            if !takeover { owner.stopTask() }
            #expect(owner.connection === conn && owner.micEnabled)
            await owner.handleServerEvent(.voiceReady(original))
            #expect(owner.voiceHandoff != nil && owner.audioDestination(captured: .now) == nil)
            let reconnecting = owner.hudPresentation()
            #expect(reconnecting.microphone == .live)
            #expect(reconnecting.accessibilityValue.contains("Mic on · Reconnecting"))
            #expect(reconnecting.startupAwareTitle == reconnecting.accessibilityValue)
            if ending == "failedReconnect" { throw URLError(.cannotConnectToHost) }
            // Model the idle Drive detector without installing any event taps.
            let authority = try #require(owner.authority)
            if controlsOnly { #expect(!authority.commitWrite()) }
            let detector = HumanTakeoverDetector(revoking: authority)
            detector.arm()
            owner.configureHandoffInput(detector, mode: .drive)
            @MainActor func escape(_ time: UInt64) {
                if let event = detector.observeKeyDown(keyCode: 53, nowMs: time) {
                    #expect(event.kind == .doubleEscape)
                    owner.handleTakeover(event, gate: authority)
                }
            }
            if ending == "escapeDuring" || ending == "escapeAcross" { escape(1000) }
            if ending == "escapeDuring" { escape(1100) }
            let payload: [String: Any] = ["type": "live.state", "session": "new", "data": [
                "state": "listening", "provider": "whisper.cpp", "voice_route": route.wire,
                "controls_only": controlsOnly && ending != "takeoverLegacy",
            ]]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let event = try #require(BrainServerEvent.parse(jsonString: String(decoding: data, as: UTF8.self),
                                                           expectedSession: "new"))
            var gate = controlsOnly ? VoiceGate.pendingControls(route) : VoiceGate.pending(route)
            await owner.handleServerEvent(gate.receive(event))
            if controlsOnly && ending != "takeoverLegacy" {
                // Click and scroll share observePointerAction under the idle scope.
                #expect(detector.observeMouseClick(at: .zero, nowMs: 1200) == nil)
                #expect(detector.observeMouseClick(at: .zero, nowMs: 1300) == nil)
                #expect(detector.isArmed && authority.allowsLiveAudio)
            }
            if ending == "escapeAfter" || ending == "escapeAcross" {
                #expect(owner.voiceHandoff == nil && owner.isLiveStreaming && owner.captureID == device)
                if ending == "escapeAfter" { escape(1000) }
                escape(1100)
            }
        }

        if ending == "guideEscape" { guideKey?(1000) }
        if takeover {
            session.progressID = checkpoint
            let priorGate = try #require(session.authority)
            session.handleTakeover(.init(kind: .keyPress, timestampMs: 1000), gate: priorGate)
            if ending == "takeoverLost" { inputs.target = nil }
        } else {
            session.stopTask()
        }
        let pending = try #require(session.voiceHandoff)
        if !takeover { session.stopTask() }
        await pending.value
        #expect(registrations == 1)
        if ending == "guideEscape" { guideKey?(1100) }
        #expect(session.voiceHandoff == nil)
        if takeover {
            #expect(session.pausedTask == checkpoint && session.taskState == .ended(.takenOver))
            #expect(!session.isRunning && !session.taskStarted && !session.screenCaptureEnabled)
            if ending == "takeover" || ending == "takeoverResume" {
                let conn = try #require(session.connection)
                let authority = try #require(session.authority)
                #expect(session.captureID == device && session.isLiveStreaming && authority.allowsLiveAudio)
                #expect(!authority.isActive && !authority.commitWrite())
                #expect(session.statusLine.contains("Listening for Stop or Mic off"))
                #expect(session.companion.expression == .reply)
                #expect(session.hudControlsOnly)
                let status = session.hudPresentation()
                let pip = PipLiveVoiceControl(session: session, openSettings: {})
                #expect(status.microphone == .live && status.canStop)
                #expect(status.accessibilityValue == "Paused · Mic on · Say Stop or Mic off. Type Resume to continue.")
                #expect(status.startupAwareTitle == status.accessibilityValue)
                #expect(pip.detail == "Mic on · Say Stop or Mic off. Type Resume to continue.")
                await session.handleServerEvent(.voiceFeedback("Ignored"))
                #expect(session.hudPresentation().accessibilityValue == status.accessibilityValue)
                #expect(!pip.detail.contains("Canopy"))
                #expect(session.statusLine.contains("Type Resume"))
                #expect(!session.beginLiveVoiceTurn(requestID: "resume", on: conn))
                #expect(session.currentTurn == nil && session.pausedTask == checkpoint)
                if ending == "takeoverResume" {
                    session.draft.editorText.wrappedValue = "Resume"
                    defer { session.emergencyStop() }
                    #expect(session.submitDraft())
                    #expect(session.isRunning && session.drivePause.isResuming)
                    #expect(!session.micEnabled && !session.isLiveStreaming && session.connection == nil)
                    #expect(!session.screenCaptureEnabled && !session.resumeLiveMicrophone)
                    #expect(!session.hudControlsOnly && session.hudPresentation().microphone == .off)
                    #expect(!authority.allowsLiveAudio && !authority.commitWrite())
                    return
                }
                await session.handleServerEvent(.spokenMicOff)
            }
            #expect(!session.micEnabled && !session.isLiveStreaming && session.connection == nil)
            #expect(session.pausedTask == checkpoint && session.statusLine.contains("Type Resume"))
            #expect(!session.hudControlsOnly && session.hudPresentation().microphone == .off)
            #expect(!session.hudPresentation().accessibilityValue.contains("Say Stop"))
            session.stopTask()
            #expect(session.pausedTask == nil)
            return
        }
        #expect(starts == 1 && connections == 1)
        #expect(!session.screenCaptureEnabled && session.windowStream == nil && session.pendingApproval == nil)
        #expect(session.currentTurn == nil && !session.isRunning && !session.taskStarted)
        #expect(session.livePartialTranscript.isEmpty && session.mediaGeneration != oldMedia)
        await session.forwardCapturedAudio(Data([0, 0]), seq: 1, generation: oldMedia, on: retired)
        if ending != "nextRequest" {
            #expect(!session.micEnabled && !session.isLiveStreaming && session.captureID == nil)
            #expect(session.hudPresentation().microphone == .off)
            #expect(!session.hudPresentation().accessibilityValue.contains("Reconnecting"))
            #expect(session.connection == nil && session.audioDestination(captured: .now) == nil)
            return
        }
        let replacement = try #require(session.connection)
        #expect(!session.hudControlsOnly)
        #expect(PipLiveVoiceControl(session: session, openSettings: {}).detail.contains("Canopy"))
        #expect(session.captureID == device && session.micEnabled && session.isLiveStreaming)
        #expect(session.hudPresentation().microphone == .live)
        #expect(!session.hudPresentation().accessibilityValue.contains("Reconnecting"))
        #expect(session.audioDestination(captured: sampleBeforeStop) == nil)
        let cutoff = try #require(session.acceptAudioAfter)
        #expect(session.audioDestination(captured: cutoff) == nil)
        var sent: [UInt32] = []
        session.sendVoicePCM = { conn, _, seq in
            #expect(conn === replacement)
            sent.append(seq)
        }
        for (index, captured) in [sampleBeforeStop, cutoff, cutoff + .milliseconds(1)].enumerated() {
            if let conn = session.audioDestination(captured: captured) {
                await session.forwardCapturedAudio(Data([0, 0]), seq: UInt32(index),
                                                   generation: session.mediaGeneration, on: conn)
            }
        }
        #expect(sent == [2])
        #expect(!session.beginLiveVoiceTurn(requestID: "late", on: retired))
        #expect(!session.beginLiveVoiceTurn(requestID: "prior", on: replacement))
        #expect(session.beginLiveVoiceTurn(requestID: "fresh", on: replacement))
        #expect(!session.beginLiveVoiceTurn(requestID: "fresh", on: replacement))
        #expect(!session.screenCaptureEnabled && session.pendingApproval == nil)
    }

    @Test func launchListeningRechecksAccessAndModelAndAlwaysAllowsOff() async throws {
        let mac = TestMac()
        defer { mac.erase() }
        let (choice, _, url, _) = try whisperFixture(defaults: mac.defaults, home: mac.folder)
        choice.prepare(.base, download: false)
        for _ in 0..<200 where choice.busy { try await Task.sleep(for: .milliseconds(10)) }
        try #require(choice.liveRoute() != nil)
        mac.granted = [.microphone]
        let run = mac.launch(voiceChoice: choice)
        var requested = run.settings.content
        #expect(requested.canChangeLaunchListening)
        requested.listenOnOpen = true
        mac.granted = []
        run.settings.apply(requested)
        #expect(!run.choices.listenOnOpen && !run.settings.content.canChangeLaunchListening)
        mac.granted = [.microphone]
        run.settings.refreshSystemAccess()
        run.settings.apply(requested)
        #expect(run.choices.listenOnOpen && !run.session.liveEnabled)
        mac.granted = []
        run.settings.refreshSystemAccess()
        #expect(run.settings.content.permissions[.microphone] == .revoked)
        #expect(run.settings.content.listenOnOpen && run.settings.content.canChangeLaunchListening)
        run.session.microphoneAllowed = { false }
        run.session.setHUDVisible(true)
        run.session.listenOnDeliberateOpen(optedIn: run.choices.listenOnOpen)
        #expect(run.session.voiceStartIssue == .microphone)
        #expect(!run.session.liveEnabled && run.session.requestedVoice == nil && run.session.connection == nil)
        #expect(run.choices.listenOnOpen && mac.defaults.bool(forKey: AppChoices.listenOnOpenKey))
        #expect(mac.asked.isEmpty)
        var off = run.settings.content
        off.listenOnOpen = false
        run.settings.apply(off)
        #expect(!run.choices.listenOnOpen && !mac.defaults.bool(forKey: AppChoices.listenOnOpenKey))
        mac.granted = [.microphone]
        run.settings.refreshSystemAccess()
        try FileManager.default.removeItem(at: url)
        run.settings.apply(requested)
        #expect(!run.choices.listenOnOpen && mac.asked.isEmpty)
    }

    @Test func verifiedWhisperStillNeedsPermissionDeviceAndTarget() async throws {
        let id = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        defer {
            try? FileManager.default.removeItem(at: home)
            defaults.removePersistentDomain(forName: id)
        }
        let (choice, inputs, url, bytes) = try whisperFixture(defaults: defaults, home: home)
        let session = LiveSessionController(defaults: defaults, foreground: { inputs.target }, voiceChoice: choice)
        let pip = PipLiveVoiceControl(session: session, openSettings: {})
        session.activeMode = .guide
        session.microphoneAllowed = { false }
        choice.prepare(.base, download: false)
        session.setMicrophoneEnabled(true)
        #expect(session.voiceStartIssue == .preparing)
        for _ in 0..<200 where choice.busy { try await Task.sleep(for: .milliseconds(10)) }
        try #require(choice.liveRoute() != nil)
        #expect(session.voiceStartIssue == nil)
        #expect(!session.micEnabled)
        #expect(pip.issue == nil && pip.label == "Start live voice")
        #expect(pip.detail.contains("Canopy"))
        pip.microphoneAction()
        #expect(pip.issue == .microphone)
        #expect(session.voiceStartIssue == .microphone)
        pip.recover(try #require(pip.issue?.settings))
        #expect(session.requestedSettingsPage == .voice)
        session.requestedSettingsPage = nil
        session.microphoneAllowed = { true }
        #expect(pip.issue == nil && pip.label == LiveVoiceCopy.start)
        #expect(!session.micEnabled && session.requestedVoice == nil)
        session.accessibilityAllowed = { false }
        session.setMicrophoneEnabled(true)
        #expect(session.voiceStartIssue == .accessibility)
        pip.recover(try #require(pip.issue?.settings))
        #expect(session.requestedSettingsPage == .privacy && !session.micEnabled)
        session.requestedSettingsPage = nil
        session.setMicrophoneEnabled(true)
        #expect(session.voiceStartIssue?.settings == .privacy)
        session.accessibilityAllowed = { true }
        session.setMicrophoneEnabled(true)
        #expect(session.voiceStartIssue == .device)
        inputs.devices = [VoiceInputDevice(id: "fixture", name: "Test input")]
        choice.selectMicrophone("unplugged")
        session.setMicrophoneEnabled(true)
        #expect(session.voiceStartIssue == .device)
        choice.selectMicrophone(nil)
        session.setMicrophoneEnabled(true)
        #expect(session.voiceStartIssue == .target)
        #expect(session.connection == nil && session.requestedVoice == nil)
        #expect(!session.micEnabled && session.confirmedVoice == nil)

        try FileManager.default.removeItem(at: url)
        choice.prepare(.base, download: false)
        for _ in 0..<200 where choice.busy { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!choice.installed.contains(.base))
        #expect(choice.status.contains("Download and use"))
        #expect(choice.liveRoute() == nil && !session.liveEnabled)

        session.setMicrophoneEnabled(true)
        #expect(session.voiceStartIssue == .whisper && !session.micEnabled)
        let recovered = home.appendingPathComponent("recovered.bin")
        try bytes.write(to: recovered)
        choice.prepare(.base, download: false, importing: recovered)
        for _ in 0..<200 where choice.busy { try await Task.sleep(for: .milliseconds(10)) }
        #expect(choice.liveRoute()?.modelID == WhisperModel.base.id)
        #expect(choice.managedModelPath == url.path)
        #expect(pip.issue == nil && pip.label == "Start live voice")
        #expect(choice.status.contains("Start live voice"))
        #expect(choice.status.contains("Live microphone in the leaf menu"))
        #expect(choice.status.contains("draft"))
        #expect(try Data(contentsOf: recovered) == bytes)
        #expect(session.confirmedVoice == nil && !session.liveEnabled)

        // Start and revoke on the same actor turn, before a connection can run.
        inputs.target = try #require(DesktopTarget(pid: 12345, bundle: "com.apple.TextEdit", window: nil))
        session.listenOnDeliberateOpen(optedIn: false)
        #expect(!session.launchVoiceAttempted && !session.liveEnabled)
        session.draft.editorText.wrappedValue = "Preserve this typed draft"
        let revision = session.draft.revision
        session.setHUDVisible(true)
        session.listenOnDeliberateOpen(optedIn: true)
        #expect(!session.launchVoiceAttempted && !session.liveEnabled && session.draft.revision == revision)
        for hide in [false, true] {
            let start = pip.microphoneAction
            start()
            let route = try #require(session.requestedVoice)
            let watchdog = try #require(session.voiceWatch)
            #expect(session.voiceStartupTarget == inputs.target)
            start()
            #expect(session.requestedVoice == route && session.micEnabled)
            #expect(session.confirmedVoice == nil && pip.label == "Cancel voice startup")
            #expect(pip.detail.contains("Microphone off"))
            let cancel = pip.microphoneAction
            if hide {
                session.setHUDVisible(false)
                session.setHUDVisible(true)
            } else {
                cancel()
            }
            cancel()
            start()
            #expect(watchdog.isCancelled)
            #expect(session.voiceStartupTarget == nil)
            #expect(!session.micEnabled)
            #expect(session.requestedVoice == nil)
            #expect(session.connection == nil && session.authority == nil && !session.isRunning)
            #expect(session.draft.revision == revision && session.draft.isTypedSubmission("Preserve this typed draft"))
            #expect(session.foreground() == inputs.target && session.activeMode == .guide)
        }
        await Task.yield()
        #expect(session.connection == nil && !session.liveEnabled && !session.isRunning)
    }

    @Test(arguments: [false, true])
    func disablingLaunchListeningCancelsOnlyPendingAutomaticStarts(automatic: Bool) async throws {
        let mac = TestMac()
        defer { mac.erase() }
        mac.granted = [.microphone]
        let (choice, inputs, _, _) = try whisperFixture(defaults: mac.defaults, home: mac.folder)
        choice.prepare(.base, download: false)
        for _ in 0..<200 where choice.busy { try await Task.sleep(for: .milliseconds(10)) }
        try #require(choice.liveRoute() != nil)
        inputs.devices = [VoiceInputDevice(id: "fixture", name: "Test input")]
        let target = try #require(DesktopTarget(pid: 100001, bundle: "test.editor", window: nil))
        let run = mac.launch(voiceChoice: choice, foreground: { target })
        run.choices.setListenOnOpen(true)
        run.settings.refresh()
        let session = run.session
        defer { session.emergencyStop() }
        session.activeMode = .guide
        session.setHUDVisible(true)
        session.microphoneAllowed = { true }
        session.accessibilityAllowed = { true }
        if automatic { session.listenOnDeliberateOpen(optedIn: run.choices.listenOnOpen) }
        else { session.setMicrophoneEnabled(true) }
        let route = try #require(session.requestedVoice)
        let startup = try #require(session.voiceStartupTask)
        var settings = run.settings.content
        settings.listenOnOpen = false
        run.settings.apply(settings)
        #expect(!run.choices.listenOnOpen)
        #expect(startup.isCancelled == automatic)
        #expect(session.micEnabled != automatic)
        session.setMicrophoneEnabled(false)
        await startup.value
        await session.handleServerEvent(.voiceReady(route))
        #expect(session.confirmedVoice == nil && session.connection == nil && !session.liveEnabled)
        #expect(session.preparePreviewTyping())
    }

    @Test func launchOptInKeepsWrittenAnswersVisibleDuringTheSameRecording() async throws {
        let mac = TestMac()
        defer { mac.erase() }
        mac.granted = [.microphone]
        let (choice, inputs, _, _) = try whisperFixture(defaults: mac.defaults, home: mac.folder)
        choice.prepare(.base, download: false)
        for _ in 0..<200 where choice.busy { try await Task.sleep(for: .milliseconds(10)) }
        try #require(choice.liveRoute() != nil)
        inputs.devices = [VoiceInputDevice(id: "fixture", name: "Test input")]
        let target = try #require(DesktopTarget(pid: 100001, bundle: "test.editor", window: nil))
        let setup = mac.launch(voiceChoice: choice)
        var settings = setup.settings.content
        settings.listenOnOpen = true
        setup.settings.apply(settings)
        #expect(!setup.session.liveEnabled && mac.asked.isEmpty)

        let run = mac.launch(voiceChoice: choice, foreground: { target })
        let session = run.session
        defer { session.emergencyStop() }
        session.activeMode = .guide
        session.setHUDVisible(true)
        session.microphoneAllowed = { true }
        session.accessibilityAllowed = { true }
        session.listenOnDeliberateOpen(optedIn: run.choices.listenOnOpen)
        #expect(!session.showsLiveRequestHint)
        // Intercept the queued transport before yielding. No helper, AX or device.
        session.voiceStartupTask?.cancel()
        let route = try #require(session.requestedVoice)
        #expect(session.hudPresentation().microphone == .requested)
        #expect(session.confirmedVoice == nil && !session.screenCaptureEnabled)
        let gate = LiveExecutionAuthority(mode: .guide)
        try #require(gate.admit(detector: nil))
        let conn = BrainConnection(authority: gate)
        session.authority = gate
        session.connection = conn
        session.connectedMode = .guide
        session.boundTarget = target
        #expect(!session.beginLiveVoiceTurn(requestID: "early", on: conn))
        try #require(session.connectionForVoiceConfirmation(route) === conn)
        // Supply the same post-engine state as the offline LiveConversation tests.
        session.voiceWatch?.cancel()
        session.voiceStartupTarget = nil
        session.captureID = UUID()
        session.lastAudio = .now
        session.isLiveStreaming = true
        #expect(session.hudPresentation().microphone == .live)
        #expect(session.showsLiveRequestHint)
        var off = run.settings.content
        off.listenOnOpen = false
        run.settings.apply(off)
        #expect(!run.choices.listenOnOpen && session.confirmedVoice == route)
        var previous: UUID?
        for answer in ["About an hour.", "The return route takes forty minutes."] {
            let request = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            try #require(session.beginLiveVoiceTurn(requestID: request, on: conn))
            session.taskStarted = true
            await session.handleServerEvent(.plannerResult(status: "preview", summary: answer))
            let bubble = try #require(session.compactConversationBubble(dismissed: previous))
            #expect(bubble.text == answer && session.confirmedVoice == route)
            #expect(!session.showsLiveRequestHint)
            #expect(session.compactConversationBubble(dismissed: bubble.id) == nil)
            #expect(session.conversations.selectedConversation?.entries.last?.reply == "Live voice request · Preview")
            previous = bubble.id
        }
        session.setMicrophoneEnabled(false)
        #expect(session.liveVoiceEntryID == nil && session.confirmedVoice == nil)
    }

    @Test func deliberateOpenUsesVerifiedVoicePathAndDoesNotRearmAfterStop() async throws {
        let id = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        defer {
            try? FileManager.default.removeItem(at: home)
            defaults.removePersistentDomain(forName: id)
        }
        let (choice, inputs, _, _) = try whisperFixture(defaults: defaults, home: home)
        choice.prepare(.base, download: false)
        for _ in 0..<200 where choice.busy { try await Task.sleep(for: .milliseconds(10)) }
        let session = LiveSessionController(defaults: defaults, foreground: { inputs.target }, voiceChoice: choice)
        session.activeMode = .guide
        session.setHUDVisible(true)
        session.accessibilityAllowed = { true }
        inputs.devices = [VoiceInputDevice(id: "fixture", name: "Test input")]
        inputs.target = try #require(DesktopTarget(pid: 12345, bundle: "com.apple.TextEdit", window: nil))

        session.listenOnDeliberateOpen(optedIn: true)
        #expect(session.voiceStartIssue == .microphone && !session.liveEnabled)
        session.microphoneAllowed = { true }
        #expect(!session.liveEnabled)
        session.listenOnDeliberateOpen(optedIn: true)
        #expect(session.hudPresentation().microphone == .requested && session.requestedVoice != nil)
        #expect(session.confirmedVoice == nil && !session.screenCaptureEnabled)
        // Cancel on the same actor turn, before the queued connection can run.
        session.setMicrophoneEnabled(false)
        session.listenOnDeliberateOpen(optedIn: true)
        await Task.yield()
        #expect(!session.liveEnabled && session.connection == nil && session.requestedVoice == nil)
    }

    @Test(arguments: [false, true])
    func confirmationStaysWithItsOriginalRecordingAndWindow(joining: Bool) async throws {
        let id = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        defer {
            try? FileManager.default.removeItem(at: home)
            defaults.removePersistentDomain(forName: id)
        }
        let (choice, inputs, _, _) = try whisperFixture(defaults: defaults, home: home)
        choice.prepare(.base, download: false)
        for _ in 0..<200 where choice.busy { try await Task.sleep(for: .milliseconds(10)) }
        let session = LiveSessionController(defaults: defaults, foreground: { inputs.target }, voiceChoice: choice)
        session.activeMode = .guide
        session.draft.editorText.wrappedValue = "Keep this typed draft"
        session.microphoneAllowed = {
            Issue.record("Rejected confirmation reached microphone setup")
            return false
        }
        // Opaque AX identities only. No queries or windows are opened.
        let original = try #require(DesktopTarget(pid: 100001, bundle: "test.editor",
                                                 window: AXUIElementCreateApplication(100001)))
        let second = try #require(DesktopTarget(pid: original.pid, bundle: original.bundle,
                                               window: AXUIElementCreateApplication(100002)))
        let other = try #require(DesktopTarget(pid: 100003, bundle: "test.other", window: nil))
        #expect(original != second && original.pid == second.pid)
        #expect(DesktopTarget(pid: 100004, bundle: "dev.canopy.Canopy", window: nil) == nil)
        #expect(DesktopTarget(pid: getpid(), bundle: original.bundle, window: nil) == nil)

        // Start at the confirmation boundary with an unconnected socket. This
        // exercises real event dispatch without launching a helper or reading AX.
        func pending() throws -> (VoiceRoute, BrainConnection) {
            let route = try #require(choice.liveRoute())
            let gate = LiveExecutionAuthority(mode: .guide)
            try #require(gate.admit(detector: nil))
            let conn = BrainConnection(authority: gate)
            inputs.target = original
            session.connection = conn
            session.authority = gate
            session.isRunning = joining
            session.taskStarted = joining
            session.boundTarget = original
            session.voiceStartupTarget = original
            session.voiceStartFailure = nil
            session.requestedVoice = route
            session.micEnabled = true
            return (route, conn)
        }

        for replacement: DesktopTarget? in [second, other, nil] {
            let (route, conn) = try pending()
            let generation = session.mediaGeneration
            #expect(session.connectionForVoiceConfirmation(route) === conn)
            inputs.target = replacement
            await session.handleServerEvent(.voiceReady(route))
            #expect(session.voiceStartIssue == .target && session.statusLine == VoiceStartIssue.target.message)
            #expect(!session.micEnabled && !session.isLiveStreaming && session.requestedVoice == nil)
            #expect(session.voiceStartupTarget == nil && session.connection == nil)
            #expect(session.draft.isTypedSubmission("Keep this typed draft"))
            await LiveSessionController.sendCapturedAudio(generation: generation, activeGeneration: {
                session.activeVoiceGeneration(on: conn)
            }, send: { Issue.record("Forwarded audio after target change") },
               onFailure: { Issue.record("Retired recording affected another start") })
        }
        let (changed, _) = try pending()
        inputs.target = second
        session.boundTarget = second
        await session.handleServerEvent(.voiceReady(changed))
        #expect(session.voiceStartIssue == .target && !session.liveEnabled)

        let (old, _) = try pending()
        session.setMicrophoneEnabled(false)
        let (current, conn) = try pending()
        let generation = session.mediaGeneration
        await session.handleServerEvent(.voiceReady(old))
        #expect(session.connection === conn && session.mediaGeneration == generation)
        #expect(session.micEnabled && session.requestedVoice == current && session.voiceStartIssue == nil)
        #expect(session.connectionForVoiceConfirmation(current) === conn)
        #expect(session.activeVoiceGeneration(on: conn) == nil && !session.isLiveStreaming)

        let wrong = VoiceRoute(selection: UUID(), recording: current.recording, language: current.language)
        await session.handleServerEvent(.voiceReady(wrong))
        #expect(session.voiceStartIssue == .confirmation && session.statusLine == VoiceStartIssue.confirmation.message)
        #expect(session.activeVoiceGeneration(on: conn) == nil && !session.liveEnabled)
        #expect(session.draft.isTypedSubmission("Keep this typed draft"))
    }

    @Test func liveSetupNamesTheAvailableControlsAndWakePhrase() {
        #expect(LiveVoiceCopy.setup == "Set up live voice…")
        #expect(LiveVoiceCopy.start == "Start live voice")
        for phrase in [LiveVoiceCopy.start, "Live microphone in the leaf menu", "draft"] {
            #expect(LiveVoiceCopy.instructions.contains(phrase))
            #expect(LiveVoiceCopy.verified.contains(phrase))
        }
        #expect(LiveVoiceCopy.instructions.contains("“Canopy”"))
        #expect(LiveVoiceCopy.instructions.contains("“Stop”"))
        #expect(LiveVoiceCopy.requests.contains("follow-ups"))
        #expect(LiveVoiceCopy.requests.contains("“Mic off”"))
    }

    @Test func failedStartDiscardsThePendingRequestAndShowsRecovery() throws {
        let id = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        let choice = VoiceChoice(defaults: defaults, environment: [:], helper: URL(fileURLWithPath: "/fixture"),
                                 listMicrophones: { [] })
        let session = LiveSessionController(defaults: defaults, foreground: { nil }, voiceChoice: choice)
        session.requestedVoice = VoiceRoute(selection: UUID(), recording: UUID(), language: "en", modelID: WhisperModel.base.id)
        session.micEnabled = true
        #expect(session.confirmedVoice == nil)
        session.stopVoiceStart(.capture)
        #expect(session.requestedVoice == nil && !session.micEnabled)
        #expect(session.voiceStartIssue == .capture)
        #expect(session.voiceStartIssue?.settings == .voice)
        session.requestVoiceSettings()
        #expect(!session.micEnabled && session.confirmedVoice == nil)
    }

    @Test func actOffersGuideAndPointsToTheCorrectAccessControls() throws {
        let id = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        let choice = VoiceChoice(defaults: defaults, environment: [:], helper: nil, listMicrophones: { [] })
        let session = LiveSessionController(defaults: defaults, foreground: { nil }, voiceChoice: choice)
        session.setMicrophoneEnabled(true)
        #expect(session.voiceStartIssue == .helper)
        #expect(!session.micEnabled)
        session.activeMode = .drive
        session.microphoneAllowed = { true }
        session.inputMonitoringAllowed = { false }
        #expect(session.voiceAccessBlocker() == .pointer)
        #expect(session.voiceAccessBlocker()?.settings == .advanced)
        #expect(session.preferences.update { $0.driveConsent = true })
        #expect(session.voiceAccessBlocker() == .monitoring)
        #expect(session.voiceAccessBlocker()?.settings == .privacy)
        session.activeMode = .guide
        #expect(session.voiceAccessBlocker() == nil)
        #expect(!session.micEnabled)
    }
}
