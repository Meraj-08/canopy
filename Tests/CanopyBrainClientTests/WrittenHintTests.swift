import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("One-shot Google Gemini 3.5 Flash-Lite written hints")
struct WrittenHintTests {
    private let ready = #"{"session":"s","type":"realtime.state","data":{"state":"ready","reason":"ready","epoch":0,"generation":0,"provider":"gemini:gemini-3.5-flash-lite","target_app":null,"scope_id":null,"window_id":null,"display_id":null,"stats":{"ambient_capture":false,"actions_executed":0,"allow_screen_frames":false,"allow_audio_input":false}}}"#
    private let final = #"{"session":"s","type":"realtime.hint","data":{"hint_id":"hint_1","seq":1,"epoch":0,"generation":1,"is_partial":false,"turn_complete":true,"text":"Check File.","provider":"gemini:gemini-3.5-flash-lite","target_app":null,"scope_id":null,"window_id":null,"display_id":null,"executable":false,"playback_allowed":false,"modality":"text"}}"#

    @Test func onlyOneFinalAndNoCommandEvent() throws {
        var decoder = WrittenHint(session: "s")
        #expect(throws: (any Error).self) { try decoder.receive(final) }
        let state = try decoder.receive(ready)
        #expect(state == .ready)
        let reply = try decoder.receive(final)
        #expect(reply == .text("Check File.", final: true))
        #expect(throws: (any Error).self) { try decoder.receive(final) }
        #expect(BrainServerEvent.parse(jsonString: final) == nil)
    }

    @Test func rejectsOverridesAndStaleMessages() throws {
        for (from, to) in [
            (#""session":"s""#, #""session":"old""#), ("gemini:", "other:"),
            ("gemini-3.5-flash-lite", "gemini-2.5-flash"),
            (#""epoch":0"#, #""epoch":1"#), (#""generation":1"#, #""generation":0"#),
            (#""seq":1"#, #""seq":3"#), (#""scope_id":null"#, #""scope_id":"other""#),
            (#""executable":false"#, #""executable":true"#),
            (#""playback_allowed":false"#, #""playback_allowed":true"#),
            (#""text":"Check File.""#, #""action":"click","text":"Check File.""#),
            ("realtime.hint", "action.execute")
        ] {
            var decoder = WrittenHint(session: "s")
            _ = try decoder.receive(ready)
            let invalid = final.replacingOccurrences(of: from, with: to)
            #expect(throws: (any Error).self) { try decoder.receive(invalid) }
        }
    }

    @Test func noMediaOrUnboundedQuestion() {
        var decoder = WrittenHint(session: "s")
        #expect(throws: (any Error).self) {
            try decoder.receive(ready.replacingOccurrences(of: "false", with: "true"))
        }
        #expect(WrittenHint.validQuestion("Where is Export?"))
        #expect(WrittenHint.validQuestion(String(repeating: "a", count: 512)))
        #expect(!WrittenHint.validQuestion("first\u{2028}second"))
        #expect(!WrittenHint.validQuestion("hidden\u{200B}text"))
        #expect(!WrittenHint.validQuestion("  "))
        #expect(!WrittenHint.validQuestion("a\nb"))
        #expect(!WrittenHint.validQuestion(String(repeating: "📄", count: 129)))
    }
}
