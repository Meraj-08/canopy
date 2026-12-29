import Foundation
import Testing
@testable import CanopyBrainClient

struct VoiceRouteTests {
    @Test func differentArtifactAtSameRevisionCannotEnableAudio() throws {
        for id in VoiceRoute.allowedModels {
            let selected = VoiceRoute(selection: UUID(), language: "en", modelID: id)
            #expect(VoiceRoute(wire: selected.wire) == selected)
            for other in VoiceRoute.allowedModels where other != id {
                var wrong = selected.wire
                wrong["model_id"] = other
                let echo = try #require(VoiceRoute(wire: wrong))
                var gate = VoiceGate.pending(selected)
                _ = gate.receive(.voiceReady(echo))
                #expect(gate == .closed)
            }
            var unavailable = selected.wire
            unavailable["model_id"] = "not-allowed"
            #expect(VoiceRoute(wire: unavailable) == nil)
        }
    }

    @Test func onlyAuthenticatedListeningCanPreserveAudioOnSpokenStop() {
        let raw = #"{"type":"task.updated","session":"s","data":{"task":{"status":"stopped"},"control":"stop_task"}}"#
        #expect(BrainServerEvent.parse(jsonString: raw, expectedSession: "s") == .spokenTaskStop)
        #expect(BrainServerEvent.parse(jsonString: raw, expectedSession: "old") == nil)
        #expect(BrainServerEvent.parse(jsonString: raw) != .spokenTaskStop)
        let route = VoiceRoute(selection: UUID(), language: "en")
        var gate = VoiceGate.pending(route)
        #expect(gate.receive(.spokenTaskStop) != .spokenTaskStop)
        gate = .listening(route)
        #expect(gate.receive(.spokenTaskStop) == .spokenTaskStop)
        _ = gate.receive(.voiceStopped(message: "Stopped."))
        #expect(gate == .endingAtTaskStop)
    }

    @Test func oneRecordingPerSocket() {
        let route = VoiceRoute(selection: UUID(), language: "en")
        let newer = VoiceRoute(selection: route.selection, language: "en")
        var gate = VoiceGate.pending(route)
        #expect(gate.receive(.voiceReady(route)) == .voiceReady(route))
        #expect(gate == .listening(route))
        _ = gate.receive(.voiceReady(route))
        #expect(gate == .closed)
        for event in [BrainServerEvent.voiceReady(newer), .liveState("listening"), .voiceStopped(message: "Stop"),
                      .disconnected, .voiceUnavailable("Failed")] {
            gate = .pending(route)
            _ = gate.receive(event)
            #expect(gate == .closed)
            _ = gate.receive(.voiceReady(route))
            #expect(gate == .closed)
        }
    }

    @Test func clarificationPreservesTheAcknowledgedVoiceRoute() throws {
        let route = VoiceRoute(selection: UUID(), language: "en")
        func event(_ code: String, session: String = "s") throws -> BrainServerEvent? {
            let data = try JSONSerialization.data(withJSONObject: [
                "type": "error", "session": session, "data": ["code": code, "message": "Retry in writing"]
            ])
            return BrainServerEvent.parse(jsonString: String(decoding: data, as: UTF8.self), expectedSession: "s")
        }
        let parsed = try event("voice_feedback")
        let feedback = try #require(parsed)
        #expect(feedback.lifecycleEvent == .voiceFeedback("Retry in writing"))
        var gate = VoiceGate.listening(route)
        _ = gate.receive(feedback)
        #expect(gate == .listening(route))
        #expect(try event("voice_feedback", session: "stale") == nil)
        #expect(try event("voice_unavailable") == .voiceUnavailable("Retry in writing"))
        #expect(try event("voice_error") == .error("Retry in writing"))
        #expect(try event("task_failed") == .error("Retry in writing"))
    }

    @Test func draftOfferOnlyDecodesBoundedCommandOnTheMatchingSession() throws {
        let recording = UUID()
        func parse(_ offer: [String: String], session: String = "expected",
                   expected: String? = "expected") throws -> BrainServerEvent? {
            let encoded = try JSONSerialization.data(withJSONObject: [
                "type": "voice.draft.offer", "session": session, "data": offer
            ])
            return BrainServerEvent.parse(jsonString: String(decoding: encoded, as: UTF8.self), expectedSession: expected)
        }
        let data = ["recording_id": recording.uuidString, "command": "open_safari"]
        #expect(try parse(data) == .voiceDraftOffer(recording: recording, command: .safari))
        #expect(try parse(data, session: "old") == nil)
        #expect(try parse(data, expected: nil) == nil)
        #expect(try parse(data.merging(["transcript": "Never disclose this"]) { old, _ in old }) == nil)
        #expect(try parse(["recording_id": "invalid", "command": "open_safari"]) == nil)
        #expect(try parse(["recording_id": recording.uuidString, "command": "open_passwords"]) == nil)
    }

    @Test func onlyExactIdentityConfirmsCapture() throws {
        let route = VoiceRoute(selection: UUID(), language: "auto")
        func parse(_ fields: [String: Any], provider: String = "whisper.cpp") throws -> BrainServerEvent? {
            let data = try JSONSerialization.data(withJSONObject: [
                "type": "live.state", "session": "s", "data": ["state": "listening", "provider": provider, "voice_route": fields]
            ])
            return BrainServerEvent.parse(jsonString: String(decoding: data, as: UTF8.self), expectedSession: "s")
        }
        #expect(try parse(route.wire) == .voiceReady(route))
        #expect(try parse(route.wire, provider: "other") != .voiceReady(route))
        for key in route.wire.keys {
            var altered = route.wire
            altered[key] = "other"
            #expect(try parse(altered) != .voiceReady(route))
            altered[key] = nil
            #expect(try parse(altered) != .voiceReady(route))
        }
        var invalid = route.wire
        invalid["version"] = true
        #expect(try parse(invalid) != .voiceReady(route))
        let retry = VoiceRoute(selection: route.selection, language: route.language)
        #expect(try parse(route.wire) != .voiceReady(retry))
    }
}
