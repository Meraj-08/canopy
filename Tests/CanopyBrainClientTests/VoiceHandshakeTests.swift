import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Voice handshake")
struct VoiceHandshakeTests {
    @Test func listeningIsExplicitAndVoiceErrorsAreDistinct() {
        let started = #"{"type":"live.state","data":{"state":"listening","provider":"local"}}"#
        let failed = #"{"type":"error","data":{"code":"voice_unavailable","message":"No local model"}}"#
        #expect(BrainServerEvent.parse(jsonString: started) == .liveState("listening"))
        #expect(BrainServerEvent.parse(jsonString: failed) == .voiceUnavailable("No local model"))
        #expect(BrainServerEvent.parse(jsonString: #"{"type":"live.state","data":{}}"#) == nil)
        #expect(BrainServerEvent.parse(jsonString: #"{"type":"error","data":{"message":"Test"}}"#) == .error("Test"))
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
}
