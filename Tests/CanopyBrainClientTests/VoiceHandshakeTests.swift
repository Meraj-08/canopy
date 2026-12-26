import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Voice handshake")
struct VoiceHandshakeTests {
    @Test func voiceObservationRequiresSessionPurposeAndFreshRequestID() {
        let id = "0123456789abcdef0123456789abcdef"
        let query = #"{"type":"ax.query","session":"s","data":{"purpose":"voice","request_id":"\#(id)"}}"#
        #expect(BrainServerEvent.parse(jsonString: query, expectedSession: "s") ==
            .voiceObservation(requestID: id, admittedText: nil))
        let admitted = #"{"type":"ax.query","session":"s","data":{"purpose":"voice","request_id":"\#(id)","admitted_request":"Canopy inspect Token123"}}"#
        #expect(BrainServerEvent.parse(jsonString: admitted, expectedSession: "s") ==
            .voiceObservation(requestID: id, admittedText: "Canopy inspect Token123"))
        let hindi = String(repeating: "न", count: 2_048)
        let longAdmitted = #"{"type":"ax.query","session":"s","data":{"purpose":"voice","request_id":"\#(id)","admitted_request":"\#(hindi)"}}"#
        #expect(BrainServerEvent.parse(jsonString: longAdmitted, expectedSession: "s") ==
            .voiceObservation(requestID: id, admittedText: hindi))
        let oversized = longAdmitted.replacingOccurrences(of: hindi, with: hindi + "न")
        #expect(BrainServerEvent.parse(jsonString: oversized, expectedSession: "s") ==
            .voiceObservation(requestID: id, admittedText: nil))
        let malformed = longAdmitted.replacingOccurrences(of: #""\#(hindi)""#, with: "42")
        #expect(BrainServerEvent.parse(jsonString: malformed, expectedSession: "s") ==
            .voiceObservation(requestID: id, admittedText: nil))
        #expect(BrainServerEvent.parse(jsonString: query, expectedSession: "old") == nil)
        for invalid in [query.replacingOccurrences(of: "voice", with: "other"),
                        query.replacingOccurrences(of: id, with: "a"),
                        query.replacingOccurrences(of: id, with: String(repeating: "g", count: 32))] {
            #expect(BrainServerEvent.parse(jsonString: invalid) == .error("Invalid voice observation request"))
        }
    }

    @Test func taskStartsCarryTheCurrentModeAndBackgroundScope() {
        let started = #"{"type":"task.started","data":{"mode":"background","target_app":"com.apple.TextEdit"}}"#
        #expect(BrainServerEvent.parse(jsonString: started) == .taskStarted(mode: .background, target: "com.apple.TextEdit"))
        let preview = #"{"type":"task.started","data":{"mode":"dry-run","target_app":null}}"#
        #expect(BrainServerEvent.parse(jsonString: preview) == .taskStarted(mode: .dryRun, target: nil))
        let malformed = #"{"type":"task.started","data":{"mode":"unsupported"}}"#
        #expect(BrainServerEvent.parse(jsonString: malformed) == .error("Invalid task mode"))
        let stopped = #"{"type":"task.updated","data":{"task":{"status":"stopped","summary":"Interrupted"}}}"#
        #expect(BrainServerEvent.parse(jsonString: stopped) == .taskUpdated(status: "stopped", summary: "Interrupted"))
        #expect(BrainServerEvent.parse(jsonString: stopped, expectedSession: "active") == nil)
        let scoped = #"{"type":"task.started","session":"active","data":{"mode":"guide"}}"#
        #expect(BrainServerEvent.parse(jsonString: scoped, expectedSession: "old") == nil)
        #expect(BrainServerEvent.parse(jsonString: scoped, expectedSession: "active") == .taskStarted(mode: .guide, target: nil))
    }

    @Test func listeningIsExplicitAndVoiceErrorsAreDistinct() {
        let started = #"{"type":"live.state","data":{"state":"listening","provider":"local"}}"#
        let failed = #"{"type":"error","data":{"code":"voice_unavailable","message":"No local model"}}"#
        #expect(BrainServerEvent.parse(jsonString: started) == .liveState("listening"))
        #expect(BrainServerEvent.parse(jsonString: failed) == .voiceUnavailable("No local model"))
        #expect(BrainServerEvent.parse(jsonString: #"{"type":"live.state","data":{}}"#) == nil)
        #expect(BrainServerEvent.parse(jsonString: #"{"type":"error","data":{"message":"Test"}}"#) == .error("Test"))
    }

    @Test func stoppedVoicePreservesWrittenFeedbackAndRevokesBeforeUIHandling() throws {
        let wire = #"{"type":"live.state","session":"active","data":{"state":"stopped","message":" रोक दिया गया है। "}}"#
        let parsed = BrainServerEvent.parse(jsonString: wire, expectedSession: "active")
        let event = try #require(parsed)
        #expect(event.lifecycleEvent == .voiceStopped(message: "रोक दिया गया है।"))
        #expect(BrainServerEvent.parse(jsonString: wire, expectedSession: "old") == nil)

        let authority = LiveExecutionAuthority(mode: .background)
        #expect(authority.admit(detector: nil))
        #expect(authority.isActive)
        authority.received(event)
        #expect(!authority.isActive)
        #expect(!authority.commitWrite())
        authority.finishInterruption()
        #expect(!authority.isActive)
    }

    @Test func missingStopMessageRetainsLegacyShutdownAndListeningNeverBecomesStop() {
        for message in ["null", "123", #"" ""#] {
            let wire = #"{"type":"live.state","data":{"state":"stopped","message":\#(message)}}"#
            #expect(BrainServerEvent.parse(jsonString: wire) == .liveState("stopped"))
        }
        let legacy = #"{"type":"live.state","data":{"state":"stopped"}}"#
        let listening = #"{"type":"live.state","data":{"state":"listening","message":"Listening"}}"#
        #expect(BrainServerEvent.parse(jsonString: legacy) == .liveState("stopped"))
        #expect(BrainServerEvent.parse(jsonString: listening) == .liveState("listening"))
    }

    @Test func bundledLocalRecognizerRequiresMatchedPairAndPreservesExplicitConfiguration() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let model = root.appendingPathComponent("Contents/Resources/ggml-base.bin")
        let binary = root.appendingPathComponent("Contents/MacOS/whisper-cli")
        for file in [model, binary] {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        var env: [String: String] = [:]
        try Data().write(to: model)
        BrainProcessManager.configureBundledSpeech(in: &env, bundle: root)
        #expect(env.isEmpty)
        try Data().write(to: binary)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        BrainProcessManager.configureBundledSpeech(in: &env, bundle: root)
        #expect(env["CANOPY_WHISPER_BIN"] == binary.path)
        #expect(env["CANOPY_WHISPER_MODEL"] == model.path)
        for custom in [["CANOPY_STT": "openai"], ["CANOPY_WHISPER_BIN": "custom"], ["CANOPY_WHISPER_MODEL": "custom"]] {
            env = custom
            BrainProcessManager.configureBundledSpeech(in: &env, bundle: root)
            #expect(env == custom)
        }
    }

    @Test func helperOnlyBundlePairsWithVerifiedExternalModelAndRejectsUnverifiedPaths() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let binary = root.appendingPathComponent("Contents/MacOS/whisper-cli")
        let license = root.appendingPathComponent("Contents/Resources/whisper-license.txt")
        let manifest = root.appendingPathComponent("Contents/Resources/whisper-helper-manifest.json")
        let externalModel = root.appendingPathComponent("external/ggml-base.bin")
        let emptyModel = root.appendingPathComponent("external/empty.bin")
        let symlinkModel = root.appendingPathComponent("external/link.bin")
        for file in [binary, license, manifest, externalModel] {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Data("stub".utf8).write(to: binary)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        try Data("MIT".utf8).write(to: license)
        try Data("{}".utf8).write(to: manifest)
        try Data("verified-bytes".utf8).write(to: externalModel)
        try Data().write(to: emptyModel)
        try fm.createSymbolicLink(at: symlinkModel, withDestinationURL: externalModel)

        let discovery = BrainProcessManager.discoverBundledSpeech(in: root)
        #expect(discovery.mode == .helperOnly)
        #expect(discovery.helperBinaryPath == binary.path)
        #expect(discovery.bundledModelPath == nil)
        #expect(discovery.hasLicense)
        #expect(discovery.hasHelperManifest)
        #expect(!discovery.hasSelfTestFixture)
        #expect(BrainProcessManager.whisperHelper(in: root) == binary)
        #expect(BrainProcessManager.whisperSelfTestFixture(in: root) == nil)
        let fixture = root.appendingPathComponent("Contents/Resources/whisper-self-test.wav")
        try Data("RIFF".utf8).write(to: fixture)
        #expect(BrainProcessManager.whisperSelfTestFixture(in: root) == fixture)
        #expect(BrainProcessManager.discoverBundledSpeech(in: root).hasSelfTestFixture)

        // No external model on helper-only bundle -> expose helper binary for Brain
        // dynamic model discovery while keeping CANOPY_WHISPER_MODEL unset.
        var env: [String: String] = [:]
        BrainProcessManager.configureBundledSpeech(in: &env, bundle: root)
        #expect(env["CANOPY_WHISPER_BIN"] == binary.path)
        #expect(env["CANOPY_WHISPER_MODEL"] == nil)

        // Invalid external paths (empty, relative, missing, zero-byte, symlink) -> env stays unset.
        for bad in ["", "relative/ggml-base.bin", root.appendingPathComponent("missing.bin").path, emptyModel.path, symlinkModel.path] {
            env = [:]
            BrainProcessManager.configureBundledSpeech(in: &env, bundle: root, verifiedExternalModelPath: bad)
            #expect(env.isEmpty)
        }

        // Valid verified external model -> paired with bundled helper.
        env = [:]
        BrainProcessManager.configureBundledSpeech(in: &env, bundle: root, verifiedExternalModelPath: externalModel.path)
        #expect(env["CANOPY_WHISPER_BIN"] == binary.path)
        #expect(env["CANOPY_WHISPER_MODEL"] == externalModel.path)

        // Explicit env overrides are never overwritten.
        let explicit = ["CANOPY_WHISPER_BIN": "/custom/whisper-cli"]
        env = explicit
        BrainProcessManager.configureBundledSpeech(in: &env, bundle: root, verifiedExternalModelPath: externalModel.path)
        #expect(env == explicit)
    }

    @Test func legacyPairHonorsValidExternalModelWithoutSilentFallbackOnInvalidPath() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let binary = root.appendingPathComponent("Contents/MacOS/whisper-cli")
        let bundledModel = root.appendingPathComponent("Contents/Resources/ggml-base.bin")
        let externalModel = root.appendingPathComponent("external/ggml-base.bin")
        for file in [binary, bundledModel, externalModel] {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Data("stub".utf8).write(to: binary)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        try Data("bundled-bytes".utf8).write(to: bundledModel)
        try Data("external-bytes".utf8).write(to: externalModel)

        let discovery = BrainProcessManager.discoverBundledSpeech(in: root)
        #expect(discovery.mode == .legacyPair)
        var managed: [String: String] = [:]
        BrainProcessManager.configureBundledSpeech(in: &managed, bundle: root, managedVoiceRoutes: true)
        #expect(managed["CANOPY_WHISPER_BIN"] == discovery.helperBinaryPath)
        #expect(managed["CANOPY_WHISPER_MODEL"] == nil)
        #expect(discovery.bundledModelPath == bundledModel.path)

        // Invalid external model must NOT silently fall back to bundled model.
        var env: [String: String] = [:]
        BrainProcessManager.configureBundledSpeech(in: &env, bundle: root, verifiedExternalModelPath: "/nonexistent/model.bin")
        #expect(env.isEmpty)

        // Valid external model overrides bundled model when explicitly supplied.
        env = [:]
        BrainProcessManager.configureBundledSpeech(in: &env, bundle: root, verifiedExternalModelPath: externalModel.path)
        #expect(env["CANOPY_WHISPER_BIN"] == binary.path)
        #expect(env["CANOPY_WHISPER_MODEL"] == externalModel.path)

        // No external model retains legacy bundled pair.
        env = [:]
        BrainProcessManager.configureBundledSpeech(in: &env, bundle: root)
        #expect(env["CANOPY_WHISPER_BIN"] == binary.path)
        #expect(env["CANOPY_WHISPER_MODEL"] == bundledModel.path)
    }
}
