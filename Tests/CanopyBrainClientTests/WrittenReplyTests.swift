import Foundation
import Testing
@testable import CanopyBrainClient

struct WrittenReplyTests {
    @Test func legacyPlaybackFramesNeverReachTheController() throws {
        for audio in [Data(), Data([255]), Data([0, 1, 2, 3]), Data(repeating: 1, count: 48_000)] {
            // Simulate a legacy peer without using a microphone or audio device.
            let packet = Data([3]) + Data(repeating: 0, count: 12) + audio
            #expect(throws: BrainProtocolError.unknownMediaKind(3)) {
                try BinaryMediaFrame.decode(packet)
            }
        }
    }

    @Test func inputAudioAndScreenStillRoundTrip() throws {
        let (pcm, level) = PCM16Resampler.encodeFloat32ToPCM16([0, 0.5, -0.5])
        #expect(level > 0 && pcm.count == 6)
        for kind in [MediaFrameKind.audioIn, .screenFrame] {
            let frame = BinaryMediaFrame(kind: kind, timestamp: 1, seq: 4, payload: pcm)
            #expect(try BinaryMediaFrame.decode(frame.encode()) == frame)
        }
    }

    @Test func writtenRepliesStayBoundToTheSession() {
        let hindi = #"{"session":"s","type":"assistant.text","data":{"text":"यहाँ क्लिक करें।"}}"#
        let done = #"{"session":"s","type":"task.updated","data":{"task":{"status":"handoff","summary":"Check the app."}}}"#
        #expect(BrainServerEvent.parse(jsonString: hindi, expectedSession: "s") == .statusUpdate("यहाँ क्लिक करें।"))
        #expect(BrainServerEvent.parse(jsonString: done, expectedSession: "s") ==
                .taskUpdated(status: "handoff", summary: "Check the app."))
        let legacy = #"{"session":"s","type":"say","data":{"text":"ठीक है"}}"#
        #expect(BrainServerEvent.parse(jsonString: legacy, expectedSession: "s") == .statusUpdate("ठीक है"))
        #expect(BrainServerEvent.parse(jsonString: #"{"type":"say","data":{"audio":"AA=="}}"#) == nil)
        for message in [hindi, done, legacy] {
            #expect(BrainServerEvent.parse(jsonString: message, expectedSession: "old") == nil)
        }
        #expect(BrainServerEvent.parse(jsonString: #"{"type":"voice.out","data":{"audio":"AA=="}}"#) == nil)
    }
}
