import CanopyBrainClient
import CryptoKit
import Foundation
import Testing
@testable import CanopySpeech
@testable import Canopy

@MainActor
struct VoiceChoiceTests {
    private struct Offline: WhisperDownloadTransport, WhisperModelSelfTest {
        var failLoad = false
        func response(for request: URLRequest) async throws -> WhisperDownloadResponse {
            Issue.record("Unexpected download")
            throw WhisperBaseError.invalidResponse
        }
        func preflight() async throws {}
        func run(model: URL) async throws {
            if failLoad { throw WhisperBaseError.selfTest }
            #expect(try Data(contentsOf: model) == Data("fixture".utf8))
        }
    }

    private func finish(_ choice: VoiceChoice) async throws {
        for _ in 0..<200 where choice.busy { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!choice.busy)
    }

    @Test func activationRestartAndSupersededCompletion() async throws {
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
        let model = directory.appendingPathComponent("ggml-base.bin")
        let bytes = Data("fixture".utf8)
        try bytes.write(to: model)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: model.path)
        func make(revision: String = VoiceRoute.revision, environment: [String: String] = [:]) -> VoiceChoice {
            let pin = WhisperBasePin(revision: revision, byteCount: Int64(bytes.count),
                                     sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
            let store = WhisperBaseStore(home: home, pin: pin, transport: Offline(), selfTest: Offline())
            return VoiceChoice(defaults: defaults, stores: [.base: store], environment: environment, helper: home)
        }
        let choice = make()
        choice.prepare(download: false)
        choice.choose(.typing, language: .hinglish)
        let typing = choice.selection
        try await finish(choice)
        #expect(choice.selection == typing)
        #expect(choice.liveRoute() == nil)
        #expect(choice.reviewed == nil)
        let overridden = make(environment: ["CANOPY_STT": "openai"])
        overridden.prepare(download: true)
        #expect(!overridden.busy)
        #expect(!overridden.permitted(.apple))
        #expect(overridden.selection == typing)
        #expect(overridden.managedModelPath == nil)
        let mismatch = make(revision: "wrong")
        mismatch.prepare(download: false)
        try await finish(mismatch)
        #expect(mismatch.selection == typing)
        choice.prepare(download: false)
        try await finish(choice)
        let route = try #require(choice.liveRoute())
        #expect(route.language == "auto")
        #expect(choice.managedModelPath == model.path)
        #expect(choice.reviewed?.selection.id == route.selection)
        let restarted = make()
        #expect(restarted.liveRoute() == nil)
        try await finish(restarted)
        #expect(restarted.liveRoute()?.selection == route.selection)
        #expect(restarted.liveRoute()?.recording != route.recording)
        restarted.choose(.whisper, language: .usEnglish)
        #expect(restarted.liveRoute()?.language == "en")
        #expect(restarted.reviewed?.selection.provider == .whisper)
        try FileManager.default.removeItem(at: model)
        #expect(restarted.liveRoute() == nil)
        #expect(restarted.reviewed == nil)
        let missing = make()
        try await finish(missing)
        #expect(missing.liveRoute() == nil)
    }

    @Test func modelSwitchUsesOneIdentityAndRollsBackOnFailure() async throws {
        #expect(Set(WhisperModel.allCases.map(\.id)) == VoiceRoute.allowedModels)
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        defer {
            try? FileManager.default.removeItem(at: home)
            defaults.removePersistentDomain(forName: domain)
        }
        let directory = home.appendingPathComponent("Library/Application Support/Canopy/SpeechModels")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var stores: [WhisperModel: WhisperBaseStore] = [:]
        let bytes = Data("fixture".utf8)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        for model in WhisperModel.allCases {
            let url = directory.appendingPathComponent(model.filename)
            try (model == .small ? Data("corrupt".utf8) : bytes).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            let pin = WhisperBasePin(revision: model.revision, byteCount: Int64(bytes.count),
                                     sha256: digest, model: model)
            stores[model] = WhisperBaseStore(home: home, pin: pin, transport: Offline(),
                                              selfTest: Offline(failLoad: model == .small))
        }
        let choice = VoiceChoice(defaults: defaults, stores: stores, environment: [:], helper: home)
        choice.prepare(.base, download: false)
        try await finish(choice)
        let initial = choice.selection
        #expect(initial.model == .base)
        choice.prepare(.small, download: false)
        try await finish(choice)
        #expect(choice.selection == initial && choice.liveRoute()?.modelID == initial.modelID)
        try bytes.write(to: directory.appendingPathComponent(WhisperModel.small.filename))
        choice.prepare(.small, download: false)
        try await finish(choice)
        #expect(choice.status.contains("offline speech test"))
        #expect(choice.selection == initial && choice.reviewed?.selection == initial)
        let afterFailure = VoiceChoice(defaults: defaults, stores: stores, environment: [:],
                                       helper: home, listMicrophones: { [] })
        try await finish(afterFailure)
        #expect(afterFailure.selection == initial)
        #expect(afterFailure.liveRoute()?.modelID == initial.modelID)
        await afterFailure.remove(.base)
        #expect(afterFailure.liveRoute()?.modelID == initial.modelID)
        choice.prepare(.turbo, download: false)
        try await finish(choice)
        choice.choose(.whisper, language: .usEnglish)
        let route = try #require(choice.liveRoute())
        #expect(route.modelID == WhisperModel.turbo.id && route.language == "en")
        #expect(choice.reviewed?.model?.lastPathComponent == WhisperModel.turbo.filename)
        #expect(choice.reviewed?.selection.id == route.selection)
        let restored = VoiceChoice(defaults: defaults, stores: stores, environment: [:], helper: home)
        try await finish(restored)
        #expect(restored.liveRoute()?.modelID == route.modelID)
        #expect(restored.reviewed?.model == choice.reviewed?.model)
        try FileManager.default.removeItem(at: directory.appendingPathComponent(WhisperModel.turbo.filename))
        #expect(restored.reviewed == nil && restored.liveRoute() == nil)
    }

    @Test func editedDraftInvalidatesEvenIfRestored() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.draft.text = "keep"
        let valid = session.reviewedVoice.contextGuard()
        #expect(valid())
        session.draft.text = "changed"
        session.draft.text = "keep"
        #expect(!valid())
        session.setMicrophoneEnabled(true)
        #expect(!session.micEnabled)
        #expect(session.draft.text == "keep")
    }

    @Test func microphoneChoiceGateDefaultsOnAndCanStillHide() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        let devices = [
            VoiceInputDevice(id: "built-in-uid", name: "MacBook Pro Microphone"),
            VoiceInputDevice(id: "usb-uid", name: "USB Desk Mic"),
        ]
        let hidden = VoiceChoice(
            defaults: defaults,
            helper: nil,
            listMicrophones: { devices },
            captureUsesSelectedMicrophone: false
        )
        #expect(!hidden.captureUsesSelectedMicrophone)
        #expect(!hidden.showsMicrophoneChoice)
        hidden.selectMicrophone("usb-uid")
        #expect(hidden.selectedMicrophoneUID == nil)

        let enabled = VoiceChoice(defaults: defaults, helper: nil, listMicrophones: { devices })
        #expect(enabled.captureUsesSelectedMicrophone)
        #expect(enabled.showsMicrophoneChoice)
        enabled.selectMicrophone("usb-uid")
        #expect(enabled.selectedMicrophoneUID == "usb-uid")
    }

    @Test func duplicateMicrophoneNamesKeepDistinctUIDs() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        let devices = [
            VoiceInputDevice(id: "uid-usb-1", name: "USB Mic"),
            VoiceInputDevice(id: "uid-usb-2", name: "USB Mic"),
            VoiceInputDevice(id: "uid-usb-literal", name: "USB Mic (1)"),
        ]
        let options = devices.map { SettingsContent.MicrophoneOption(id: $0.id, name: $0.name) }
        #expect(Set(options.map(\.id)).count == 3)
        #expect(options[0].id == "uid-usb-1")
        #expect(options[1].id == "uid-usb-2")
        #expect(options[2].id == "uid-usb-literal")
        #expect(options[2].name == "USB Mic (1)")

        let choice = VoiceChoice(defaults: defaults, helper: nil, listMicrophones: { devices })
        choice.selectMicrophone("uid-usb-literal")
        #expect(choice.selectedMicrophoneUID == "uid-usb-literal")
        #expect(choice.activeMicrophoneTitle == "USB Mic (1)")
        choice.selectMicrophone("uid-usb-2")
        #expect(choice.selectedMicrophoneUID == "uid-usb-2")
        #expect(choice.activeMicrophoneTitle == "USB Mic")
    }

    @Test func emergencyStopClearsLivePartialTranscript() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.livePartialTranscript = "Canopy, open Safari"
        session.emergencyStop(reason: "Stopped")
        #expect(session.livePartialTranscript.isEmpty)
    }

    @Test func microphoneSelectionPersistsAndReportsMissingDevice() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        var devices = [
            VoiceInputDevice(id: "built-in-uid", name: "MacBook Pro Microphone"),
            VoiceInputDevice(id: "usb-uid", name: "USB Desk Mic"),
        ]
        let choice = VoiceChoice(defaults: defaults, helper: nil, listMicrophones: { devices })
        #expect(choice.availableMicrophones == devices)
        #expect(choice.selectedMicrophoneUID == nil)
        #expect(choice.activeMicrophoneTitle == "System default")
        #expect(!choice.selectedMicrophoneMissing)
        #expect(choice.microphoneStatusMessage.isEmpty)

        choice.selectMicrophone("usb-uid")
        #expect(choice.selectedMicrophoneUID == "usb-uid")
        #expect(choice.activeMicrophoneTitle == "USB Desk Mic")
        #expect(!choice.selectedMicrophoneMissing)
        #expect(choice.microphoneStatusMessage.isEmpty)

        // Simulate unplugged saved microphone and restart.
        devices = [VoiceInputDevice(id: "built-in-uid", name: "MacBook Pro Microphone")]
        let restored = VoiceChoice(defaults: defaults, helper: nil, listMicrophones: { devices })
        #expect(restored.selectedMicrophoneUID == "usb-uid")
        #expect(restored.selectedMicrophoneMissing)
        #expect(restored.activeMicrophoneTitle == "USB Desk Mic (Unavailable)")
        #expect(restored.microphoneStatusMessage.contains("USB Desk Mic"))
        #expect(restored.microphoneStatusMessage.contains("unavailable"))

        // Reconnecting clears the warning.
        devices = [
            VoiceInputDevice(id: "built-in-uid", name: "MacBook Pro Microphone"),
            VoiceInputDevice(id: "usb-uid", name: "USB Desk Mic"),
        ]
        restored.refreshMicrophones()
        #expect(!restored.selectedMicrophoneMissing)
        #expect(restored.microphoneStatusMessage.isEmpty)

        // Resetting to system default clears saved UID.
        restored.selectMicrophone(nil)
        #expect(restored.selectedMicrophoneUID == nil)
        #expect(restored.activeMicrophoneTitle == "System default")
    }
}
