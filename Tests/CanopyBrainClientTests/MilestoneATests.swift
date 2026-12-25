import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("MilestoneATests")
struct MilestoneATests {
    @Test func serverEventParsesDrawBudgetPrivacyAndActionEnvelopes() {
        let revision = UUID()
        let drawJSON = #"{"type":"overlay.draw","data":{"guidance_revision":"\#(revision.uuidString)","coordinate_space":"display","id":"d1","kind":"arrow","x":0.2,"y":0.3,"width":0.1,"height":0.05,"label":"Click Save"}}"#
        let drawEvent = BrainServerEvent.parse(jsonString: drawJSON)
        #expect(drawEvent == .drawAnnotation(revision: revision, id: "d1", kind: "arrow", x: 0.2, y: 0.3, width: 0.1, height: 0.05, label: "Click Save"))

        #expect(BrainServerEvent.parse(jsonString: drawJSON.replacingOccurrences(of: "display", with: "window")) == nil)
        #expect(BrainServerEvent.parse(jsonString: drawJSON.replacingOccurrences(of: "guidance_revision", with: "other")) == nil)
        #expect(BrainServerEvent.parse(jsonString: #"{"type":"overlay.draw","data":{}}"#) == nil)

        let budgetJSON = #"{"type":"budget.update","data":{"calls":3,"input_tokens":1200,"output_tokens":400,"spent_usd":0.012,"max_usd":2.0,"remaining_usd":1.988}}"#
        if case .budgetUpdate(let report) = BrainServerEvent.parse(jsonString: budgetJSON) {
            #expect(report.calls == 3)
            #expect(report.spentUSD == 0.012)
        } else {
            Issue.record("Expected budgetUpdate event")
        }

        let privacyJSON = #"{"type":"privacy.redacted","data":{"count":2}}"#
        #expect(BrainServerEvent.parse(jsonString: privacyJSON) == .privacyRedacted(count: 2))

        let clearJSON = #"{"type":"overlay.clear","data":{}}"#
        #expect(BrainServerEvent.parse(jsonString: clearJSON) == .clearOverlay(revision: nil))
        let scoped = #"{"type":"overlay.clear","data":{"guidance_revision":"\#(revision.uuidString)"}}"#
        #expect(BrainServerEvent.parse(jsonString: scoped) == .clearOverlay(revision: revision))
        #expect(BrainServerEvent.parse(jsonString: scoped.replacingOccurrences(of: revision.uuidString, with: "bad")) == nil)
    }

    @Test func pcm16ResamplerDownsamplesAndComputesRMS() {
        let input48k = [Float](repeating: 0.5, count: 480)
        let resampled = PCM16Resampler.resampleMono(input48k, from: 48_000, to: 24_000)
        #expect(resampled.count == 240)

        let (pcm, rms) = PCM16Resampler.encodeFloat32ToPCM16(resampled)
        #expect(pcm.count == 480) // 240 Int16 samples * 2 bytes
        #expect(rms > 0.5 && rms <= 1.0)
    }

    @Test @MainActor func cgEventDriverInterpolatesSmoothCursorTrajectory() {
        let start = CGPoint(x: 100, y: 100)
        let end = CGPoint(x: 700, y: 400)
        let slowPts = LiveCGEventDriver.interpolatePoints(from: start, to: end, speed: .calm)
        let fastPts = LiveCGEventDriver.interpolatePoints(from: start, to: end, speed: .quick)
        #expect(slowPts.count > fastPts.count)
        #expect(slowPts.last == end)
        #expect(fastPts.last == end)
    }
}
