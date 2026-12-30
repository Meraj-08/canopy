import Combine
import CanopySpeech
import Foundation
import Testing
@testable import Canopy

struct ModelManagementTests {
    @Test func registryRequiresConsentSpaceAndMissingModel() async throws {
        var library = OllamaLibrary(fetch: { _ in
            Data(#"{"models":[{"name":"qwen3:4b","size":2500000000}]}"#.utf8)
        }, stream: { _, _ in Issue.record("Unexpected registry request") }, available: { 0 })
        await #expect(throws: OllamaLibrary.Failure.disk) {
            try await library.pull("qwen3:4b", allowed: { true }) { _ in }
        }
        library.available = { Int64.max }
        for name in ["qwen3:4b", "unknown-cloud"] {
            await #expect(throws: OllamaLibrary.Failure.protectedModel) {
                try await library.pull(name, allowed: { true }) { _ in }
            }
        }
        await #expect(throws: OllamaLibrary.Failure.protectedModel) {
            try await library.pull("gemma3:4b", allowed: { false }) { _ in }
        }
    }

    @Test func deletionProtectsAliasesAndLoadedModels() async throws {
        #expect(OllamaLibrary.protected("chat:latest", by: ["ollama:registry.ollama.ai/library/Chat"]))
        #expect(!OllamaLibrary.protected("chat:2b", by: ["ollama:chat:4b"]))
        let library = OllamaLibrary(fetch: { request in
            #expect(request.httpMethod == "GET")
            return Data(#"{"models":[{"name":"chat:latest"}]}"#.utf8)
        })
        await #expect(throws: OllamaLibrary.Failure.protectedModel) {
            try await library.remove("chat:latest") { true }
        }
        await #expect(throws: OllamaLibrary.Failure.protectedModel) {
            try await library.remove("chat:latest") { false }
        }
    }

    @Test func transferMustPublishBeforeReportingCompletion() async throws {
        let library = OllamaLibrary(fetch: { _ in Data(#"{"models":[]}"#.utf8) }, stream: { request, _ in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.absoluteString == "http://127.0.0.1:11434/api/pull")
        }, available: { Int64.max })
        await #expect(throws: OllamaLibrary.Failure.interrupted) {
            try await library.pull("qwen3:4b", allowed: { true }) { _ in }
        }
    }

    @Test func handlesLayerProgressAndDaemonErrors() throws {
        func event(_ line: String) throws -> OllamaLibrary.Event {
            try JSONDecoder().decode(OllamaLibrary.Event.self, from: Data(line.utf8))
        }
        #expect(try event(#"{"status":"pulling","completed":38,"total":100}"#).progress() == 0.38)
        #expect(throws: OllamaLibrary.Failure.disk) {
            try event(#"{"error":"no space left on device"}"#).progress()
        }
        #expect(throws: OllamaLibrary.Failure.interrupted) {
            try event(#"{"status":"pulling","completed":101,"total":100}"#).progress()
        }
    }

    @Test func unloadOnlySendsAnEmptyLocalGenerationWithZeroLifetime() async throws {
        let library = OllamaLibrary(fetch: { request in
            #expect(request.url?.host == "127.0.0.1")
            switch request.url?.path {
            case "/api/tags", "/api/ps":
                return Data(#"{"models":[{"name":"chat:latest","size":2800000000}]}"#.utf8)
            case "/api/show":
                return Data(#"{"capabilities":["completion"]}"#.utf8)
            case "/api/generate":
                let body = try #require(request.httpBody)
                let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                #expect(json["keep_alive"] as? Int == 0)
                #expect(json["prompt"] == nil)
                #expect(json["model"] as? String == "chat:latest")
                return Data(#"{"done":true,"done_reason":"unload"}"#.utf8)
            default: throw URLError(.unsupportedURL)
            }
        })
        try await library.unload("chat:latest") { true }
    }

    @Test func cancellationCannotPublishACompletedPull() async {
        let library = OllamaLibrary(fetch: { _ in Data(#"{"models":[]}"#.utf8) }, stream: { _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
        }, available: { Int64.max })
        let task = Task { try await library.pull("qwen3:4b", allowed: { true }) { _ in } }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @MainActor @Test func speechSearchAndMeterUseNoDevice() {
        #expect(SpeechModelManagerView.matches("Hindi small", model: .small))
        #expect(SpeechModelManagerView.matches("Hinglish", model: .base))
        #expect(!SpeechModelManagerView.matches("Hinglish", model: nil))
        #expect(SpeechModelManagerView.matches("Apple", model: nil))
        let samples: [Float] = [.nan, -0.5, 0.1]
        #expect(samples.withUnsafeBufferPointer(MicrophoneTestView.amplitude) == 0.5)
    }
}

private actor LoadedOllamaFixture {
    var loaded = true
    var deleted = false

    func reply(_ request: URLRequest) throws -> Data {
        let model = Data(#"{"models":[{"name":"chat:latest","size":2800000000}]}"#.utf8)
        switch request.url?.path {
        case "/api/tags": return model
        case "/api/ps": return loaded ? model : Data(#"{"models":[]}"#.utf8)
        case "/api/show": return Data(#"{"capabilities":["completion"]}"#.utf8)
        case "/api/generate":
            loaded = false
            return Data(#"{"done":true,"done_reason":"unload"}"#.utf8)
        case "/api/delete":
            #expect(!loaded)
            #expect(request.httpMethod == "DELETE")
            deleted = true
            return Data()
        default: throw URLError(.unsupportedURL)
        }
    }
}

extension ModelManagementTests {
    @Test func pullStreamRejectsNonLoopbackBeforeOpeningSession() async {
        let request = URLRequest(url: URL(string: "http://example.invalid:11434/api/pull")!)
        await #expect(throws: URLError(.badURL)) {
            try await OllamaLibrary().stream(request) { _ in }
        }
    }

    @Test func confirmedRemovalUnloadsThenRechecksBeforeDeleting() async throws {
        let fixture = LoadedOllamaFixture()
        let library = OllamaLibrary(fetch: { try await fixture.reply($0) })
        try await library.remove("chat:latest", unloadIfNeeded: true) { true }
        #expect(await fixture.deleted)
    }

    @Test func missingRuntimeStatusCannotAuthorizeDeletion() async {
        let library = OllamaLibrary(fetch: { request in
            if request.url?.path == "/api/tags" {
                return Data(#"{"models":[{"name":"chat:latest"}]}"#.utf8)
            }
            #expect(request.url?.path == "/api/ps")
            throw OllamaLibrary.Failure.unavailable
        })
        await #expect(throws: OllamaLibrary.Failure.unavailable) {
            try await library.remove("chat:latest", unloadIfNeeded: true) { true }
        }
    }

    @MainActor private final class MeterFixture {
        @Published var live = false
        @Published var working = false
        @Published var handoff: Task<Void, Never>?
        let reviewing = ObservableObjectPublisher()
        var allowed = true
        var current = true
        var device = 42
        var releases = 0
        var starts = 0

        func makeLease() -> MicrophoneTestLease {
            MicrophoneTestLease(live: $live, working: $working, reviewing: reviewing, handoff: $handoff,
                                valid: { self.allowed && self.current && self.device == 42 }) {
                self.releases += 1
            }
        }
    }

    @MainActor @Test func micTestRejectsAndReleasesForCompetingActivity() throws {
        for mask in 0..<32 {
            let ready = MicrophoneTestLease.available(live: mask & 1 != 0, reviewing: mask & 2 != 0,
                                                      working: mask & 4 != 0, handoff: mask & 8 != 0,
                                                      allowed: mask & 16 == 0)
            #expect(ready == (mask == 0))
        }
        for event in 0..<4 {
            let activity = MeterFixture()
            let lease = activity.makeLease()
            let started = try lease.start { activity.starts += 1 }
            #expect(started && activity.releases == 0)
            switch event {
            case 0: activity.live = true
            case 1: activity.working = true
            case 2: activity.handoff = Task {}
            default: activity.reviewing.send()
            }
            #expect(activity.releases == 1)
            lease.stop()
            #expect(activity.releases == 1)
        }
    }

    @MainActor @Test func meterDismissalRevocationAndChangedInputPreventLateCapture() throws {
        for event in 0..<3 {
            for transition in 0..<3 {
                let fixture = MeterFixture()
                let lease = fixture.makeLease()
                let interrupt = {
                    switch event {
                    case 0: fixture.allowed = false
                    case 1: fixture.device = 100
                    default:
                        fixture.current = false
                        lease.stop()
                    }
                }
                if transition == 0 { interrupt() }
                let started = try lease.start {
                    fixture.starts += 1
                    if transition == 1 { interrupt() }
                }
                if transition == 2 { interrupt() }
                #expect(started == (transition == 2))
                #expect(fixture.starts == (transition == 0 ? 0 : 1))
                #expect(!lease.check())
                #expect(fixture.releases == 1)
            }
        }
    }
}
