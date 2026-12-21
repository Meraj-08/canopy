import Foundation
import Testing
@testable import CanopyBrainClient

struct VoiceRouteTests {
    @Test func onlyExactIdentityConfirmsCapture() throws {
        let route = VoiceRoute(selection: UUID(), language: "auto")
        func parse(_ fields: [String: Any]) throws -> BrainServerEvent? {
            let data = try JSONSerialization.data(withJSONObject: [
                "type": "live.state", "session": "s", "data": ["state": "listening", "provider": "whisper.cpp", "voice_route": fields]
            ])
            return BrainServerEvent.parse(jsonString: String(decoding: data, as: UTF8.self), expectedSession: "s")
        }
        #expect(try parse(route.wire) == .voiceReady(route))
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
