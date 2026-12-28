import CanopyBrainClient
import Foundation
import Testing

extension PerceptionReplayTests {
    private func frame(_ seq: UInt32, _ time: Double, generation: UInt64 = 1) -> LocalFrameSample {
        LocalFrameSample(
            scopeID: id, sequence: seq, captureGeneration: generation, layoutRevision: 1,
            timestamp: time, scope: scope, luma: Array(repeating: 40, count: 256)
        )
    }

    private func ax(_ time: Double, generation: UInt64 = 1) -> LocalAXObservationSnapshot {
        LocalAXObservationSnapshot(
            scopeID: id, captureGeneration: generation, layoutRevision: 1,
            timestamp: time, scope: scope, elements: []
        )
    }

    private func event(_ kind: ObservationWindowEvent.Kind, _ time: Double) -> ObservationWindowEvent {
        ObservationWindowEvent(kind: kind, timestamp: time, sourcePID: scope.pid, sourceWindowID: scope.windowID)
    }

    @Test(arguments: [15, 30, 60])
    func delayedReadsAndResume(fps: Int) {
        var tracker = boundTracker()
        let dt = 1 / Double(fps)
        _ = tracker.ingestFrame(frame(3, 1), now: 1 + dt)
        _ = tracker.ingestAXSnapshot(ax(1), now: 1 + dt)
        #expect(tracker.freshness(now: 1 + dt).freshForRereadOnly)
        #expect(!tracker.freshness(now: 1 + dt, afterWriteTimestamp: 1).freshForRereadOnly)

        var staleAccepted = 0
        func rejectPair(_ seq: UInt32, _ timestamp: Double, now: Double, generation: UInt64 = 1) {
            let before = tracker.freshness(now: now)
            let f = tracker.ingestFrame(frame(seq, timestamp, generation: generation), now: now)
            if f.freshness.frameIdentity != before.frameIdentity { staleAccepted += 1 }
            let a = tracker.ingestAXSnapshot(ax(timestamp, generation: generation), now: now)
            if a.freshness.axIdentity != before.axIdentity { staleAccepted += 1 }
            #expect(!f.route.authorizesWrite && !a.route.authorizesWrite)
            #expect(tracker.freshness(now: now) == before)
        }
        rejectPair(2, 1 - dt, now: 1 + 2 * dt)
        rejectPair(5, 1 + 4 * dt, now: 1 + 3 * dt)
        rejectPair(4, 1 + dt, now: 3)
        #expect(!tracker.freshness(now: 3).freshForRereadOnly)

        _ = tracker.ingestWindowEvent(event(.captureHeld(reason: .captureHeld), 4), now: 4)
        rejectPair(6, 4 + dt, now: 4 + dt)
        let resume = tracker.ingestWindowEvent(event(.captureResumed(captureGeneration: 2), 5), now: 5)
        #expect(resume.route == .recheckAXLocal)
        #expect(resume.freshness.frameIdentity == nil && resume.freshness.axIdentity == nil)
        rejectPair(7, 5 + dt, now: 5 + dt)
        rejectPair(1, 5, now: 5 + 2 * dt, generation: 2)
        let fresh = frame(2, 5 + 3 * dt, generation: 2)
        let first = tracker.ingestFrame(fresh, now: fresh.timestamp)
        #expect(first.freshness.pairing == .unknown)
        #expect(first.freshness.axIdentity == nil)
        let read = ax(5 + 4 * dt, generation: 2)
        let paired = tracker.ingestAXSnapshot(read, now: read.timestamp)
        #expect(paired.freshness.frameIdentity == fresh.identity)
        #expect(paired.freshness.axIdentity == read.identity)
        #expect(paired.freshness.freshForRereadOnly && paired.freshness.requiresNativePrecommitCheck)
        rejectPair(8, 5 + 5 * dt, now: 5 + 5 * dt)
        print("synthetic offline \(fps)fps staleAccepted=\(staleAccepted)/14")
        #expect(staleAccepted == 0)
        #expect(tracker.metrics.staleFramesDropped == 7)
        #expect(tracker.metrics.staleAXDropped == 7)
    }

    @Test func invalidationBlocksLateEvidenceAndKeepsNoticesIDOnly() throws {
        let scaled = DisplayGeometry(id: 1, widthPt: 1512, heightPt: 982, scale: 1)
        let external = DisplayGeometry(id: 2, widthPt: 1920, heightPt: 1080, scale: 1, originX: -1920)
        let cases: [(ObservationWindowEvent.Kind, CaptureInvalidationReason)] = [
            (.stopRequested, .scopeRevoked), (.consentRevoked, .scopeRevoked),
            (.displayChanged(display: scaled), .displayScaleChanged),
            (.displayChanged(display: external), .displayScaleChanged),
            (.secureContentDetected(detail: "PRIVATE_SENTINEL"), .secureControlDetected)
        ]
        for (kind, reason) in cases {
            var tracker = boundTracker()
            _ = tracker.ingestFrame(frame(1, 1), now: 1)
            _ = tracker.ingestAXSnapshot(ax(1), now: 1)
            #expect(tracker.freshness(now: 1).freshForRereadOnly)
            let blocked = tracker.ingestWindowEvent(event(kind, 1.1), now: 1.1)
            let resume = tracker.ingestWindowEvent(event(.captureResumed(captureGeneration: 2), 1.2), now: 1.2)
            let lateFrame = tracker.ingestFrame(frame(2, 1.05), now: 1.3)
            let lateAX = tracker.ingestAXSnapshot(ax(1.05), now: 1.4)
            for result in [blocked, resume, lateFrame, lateAX] {
                #expect(result.route == .invalidateAndBlock(reason))
                #expect(!result.route.authorizesWrite)
                #expect(result.freshness.frameIdentity == nil && result.freshness.axIdentity == nil)
                #expect(!result.freshness.freshForRereadOnly)
                let notice = try #require(result.sceneNotice)
                #expect(notice.kind == .scopeLost)
                let data = try JSONEncoder().encode(notice)
                let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                #expect(Set(fields.keys).isSubset(of: [
                    "kind", "scope_id", "window_id", "capture_generation", "layout_revision",
                    "frame_seq", "timestamp", "reason"
                ]))
                #expect(!String(decoding: data, as: UTF8.self).contains("PRIVATE_SENTINEL"))
            }
        }
    }
}
