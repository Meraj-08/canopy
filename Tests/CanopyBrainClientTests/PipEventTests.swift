import Testing
@testable import CanopyBrainClient

struct PipEventTests {
    @Test func assistantMessagesAreDistinctFromProgress() {
        let reply = #"{"type":"assistant.text","session":"s","data":{"text":"Hello"}}"#
        #expect(BrainServerEvent.parse(jsonString: reply, expectedSession: "s") == .assistantText("Hello"))
        #expect(BrainServerEvent.parse(jsonString: reply, expectedSession: "old") == nil)
        for type in ["status", "task.status"] {
            let progress = #"{"type":"\#(type)","data":{"text":"Hello"}}"#
            #expect(BrainServerEvent.parse(jsonString: progress) == .statusUpdate("Hello"))
        }
    }

    @Test func onlySuccessfulInstantTextIsAReply() {
        for (route, status, summary, expected) in [
            ("instant", "completed", "Minimized Notes.", true),
            ("instant", "completed", " ", false), ("instant", "blocked", "Blocked", false),
            ("instant", "preview", "Preview", false), ("instant", "stopped", "Interrupted", false),
            ("planner", "completed", "Verified", false), ("routine", "completed", "Verified", false)
        ] {
            let json = #"{"type":"task.updated","data":{"route":"\#(route)","task":{"status":"\#(status)","summary":"\#(summary)"}}}"#
            let event = BrainServerEvent.parse(jsonString: json)
            #expect(event == .taskUpdated(status: status, summary: summary, isReply: expected))
        }
    }
}
