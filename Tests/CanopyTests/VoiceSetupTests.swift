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
        let session = LiveSessionController(defaults: defaults, foreground: { nil }, voiceChoice: choice)
        session.activeMode = .guide
        session.microphoneAllowed = { false }
        choice.prepare(.base, download: false)
        session.setMicrophoneEnabled(true)
        #expect(session.voiceStartIssue == .preparing)
        for _ in 0..<200 where choice.busy { try await Task.sleep(for: .milliseconds(10)) }
        try #require(choice.liveRoute() != nil)
        #expect(session.voiceStartIssue == nil)
        #expect(!session.micEnabled)
        session.setMicrophoneEnabled(true)
        #expect(session.voiceStartIssue == .microphone)
        session.microphoneAllowed = { true }
        #expect(!session.micEnabled)
        session.accessibilityAllowed = { false }
        session.setMicrophoneEnabled(true)
        #expect(session.voiceStartIssue == .accessibility)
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

        let recovered = home.appendingPathComponent("recovered.bin")
        try bytes.write(to: recovered)
        choice.prepare(.base, download: false, importing: recovered)
        for _ in 0..<200 where choice.busy { try await Task.sleep(for: .milliseconds(10)) }
        #expect(choice.liveRoute()?.modelID == WhisperModel.base.id)
        #expect(choice.managedModelPath == url.path)
        #expect(try Data(contentsOf: recovered) == bytes)
        #expect(session.confirmedVoice == nil && !session.liveEnabled)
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
