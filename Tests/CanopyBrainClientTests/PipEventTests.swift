import Foundation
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

    @Test func elementMarkersRequireExplicitSpaceAndRevision() {
        let id = UUID()
        let draw = #"{"type":"overlay.draw","data":{"coordinate_space":"ax_element","guidance_revision":"\#(id.uuidString)","element":7,"kind":"box"}}"#
        #expect(BrainServerEvent.parse(jsonString: draw) == .drawElement(revision: id, ref: 7, kind: "box"))
        for bad in [draw.replacingOccurrences(of: id.uuidString, with: "bad"),
                    draw.replacingOccurrences(of: "ax_element", with: "window"),
                    draw.replacingOccurrences(of: "box", with: "unknown")] {
            #expect(BrainServerEvent.parse(jsonString: bad) == nil)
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
            let wanted: BrainServerEvent = expected ? .instantReply(summary) : .taskUpdated(status: status, summary: summary)
            #expect(event == wanted)
            #expect(event?.lifecycleEvent == .taskUpdated(status: status, summary: summary))
        }
    }
}
