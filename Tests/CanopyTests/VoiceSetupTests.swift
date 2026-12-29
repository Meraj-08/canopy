import ApplicationServices
import CanopyBrainClient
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

    @Test func verifiedWhisperStillNeedsPermissionDeviceAndTarget() async throws {
        let id = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        defer {
            try? FileManager.default.removeItem(at: home)
            defaults.removePersistentDomain(forName: id)
        }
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
        #expect(session.requestedSettingsPage == .general && !session.micEnabled)
        session.requestedSettingsPage = nil
        session.setMicrophoneEnabled(true)
        #expect(session.voiceStartIssue?.settings == .general)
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
        #expect(choice.status.contains("Start live voice in Pip"))
        #expect(choice.status.contains("Live microphone in the leaf menu"))
        #expect(choice.status.contains("draft"))
        #expect(try Data(contentsOf: recovered) == bytes)
        #expect(session.confirmedVoice == nil && !session.liveEnabled)

        // Start and revoke on the same actor turn, before a connection can run.
        inputs.target = try #require(DesktopTarget(pid: 12345, bundle: "com.apple.TextEdit", window: nil))
        session.draft.editorText.wrappedValue = "Preserve this typed draft"
        let revision = session.draft.revision
        session.setHUDVisible(true)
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

    @Test func startupDoesNotFollowADifferentWindowOrCanopy() throws {
        let id = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        let inputs = Inputs()
        let choice = VoiceChoice(defaults: defaults, environment: [:], helper: nil, listMicrophones: { [] })
        let session = LiveSessionController(defaults: defaults, foreground: { inputs.target }, voiceChoice: choice)
        session.activeMode = .guide
        let original = try #require(DesktopTarget(pid: 12345, bundle: "com.apple.TextEdit",
                                                 window: AXUIElementCreateApplication(12345)))
        let changed = try #require(DesktopTarget(pid: original.pid, bundle: original.bundle, window: nil))
        session.voiceStartupTarget = original
        session.boundTarget = original
        inputs.target = original
        #expect(session.voiceStartupTargetIsCurrent)
        inputs.target = changed
        #expect(!session.voiceStartupTargetIsCurrent)
        session.boundTarget = changed
        #expect(!session.voiceStartupTargetIsCurrent)
        inputs.target = DesktopTarget(pid: 12345, bundle: "dev.canopy.Canopy", window: nil)
        #expect(inputs.target == nil)
        #expect(DesktopTarget(pid: getpid(), bundle: original.bundle, window: nil) == nil)
        #expect(!session.voiceStartupTargetIsCurrent)
        session.stopVoiceStart(.target)
        #expect(session.voiceStartupTarget == nil && !session.liveEnabled)
        #expect(session.voiceStartFailure == .target)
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
        #expect(session.voiceAccessBlocker()?.settings == .safety)
        #expect(session.preferences.update { $0.driveConsent = true })
        #expect(session.voiceAccessBlocker() == .monitoring)
        #expect(session.voiceAccessBlocker()?.settings == .general)
        session.activeMode = .guide
        #expect(session.voiceAccessBlocker() == nil)
        #expect(!session.micEnabled)
    }
}
