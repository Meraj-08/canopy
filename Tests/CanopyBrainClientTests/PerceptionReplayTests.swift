import CanopyBrainClient
import Foundation
import Testing

struct PerceptionReplayTests {
    let id = UUID(uuidString: "00000000-0000-0000-0000-000000000313")!
    let scope = WindowCaptureScope(
        pid: 501, bundle: "example.replay", windowID: 7,
        bounds: CGRect(x: 100, y: 80, width: 800, height: 640),
        display: DisplayGeometry(id: 1, widthPt: 1512, heightPt: 982, scale: 2)
    )

    func boundTracker() -> LocalObservationTracker {
        var tracker = LocalObservationTracker()
        tracker.bind(scopeID: id, scope: scope, captureGeneration: 1, layoutRevision: 1, now: 0)
        return tracker
    }

    enum Scene: CaseIterable {
        case still, jitter, smallControl, motion

        var changes: Int {
            switch self {
            case .still, .jitter: 0
            case .smallControl, .motion: 24
            }
        }

        func grid(epoch: Int, tick: Int) -> [UInt8] {
            var cells = Array(repeating: UInt8(40), count: 256)
            switch self {
            case .still: break
            case .jitter:
                for i in cells.indices { cells[i] += UInt8((i + tick) % 4) }
            case .smallControl:
                // Four cells cross the localized threshold but stay below global mean diff.
                if !epoch.isMultiple(of: 2) {
                    for i in [68, 69, 84, 85] { cells[i] = 80 }
                }
            case .motion:
                // Translate a 3x3 panel every half second, then hold its new position.
                let x = 2 + (epoch % 5) * 2
                for row in 5...7 {
                    for col in x..<(x + 3) { cells[row * 16 + col] = 200 }
                }
            }
            return cells
        }
    }

    private struct Score {
        var firstMs: [Int: Double] = [:]
        var redundant = 0

        mutating func record(epoch: Int, time: Double, changes: Int) {
            guard epoch > 0, epoch <= changes, firstMs[epoch] == nil else {
                redundant += 1
                return
            }
            firstMs[epoch] = (time - Double(epoch) / 2) * 1_000
        }

        func verify(_ name: String, expected: Int, expectedMisses: Int = 0, maxDelayMs: Double) {
            let missed = expected - firstMs.count
            let p95 = TelemetrySpanMath.nearestRankPercentile(firstMs.values.map { $0 }, percentile: 95)
            print("synthetic offline \(name) changes=\(expected) missed=\(missed) redundant=\(redundant) firstFeedbackP95Ms=\(p95.map { String($0) } ?? "n/a")")
            #expect(missed == expectedMisses)
            #expect(redundant == 0)
            if expected == expectedMisses {
                #expect(p95 == nil)
            } else {
                #expect(firstMs.values.allSatisfy { $0 >= 0 })
                #expect((p95 ?? .infinity) <= maxDelayMs)
            }
        }
    }

    @Test(arguments: [15, 30, 60], Scene.allCases)
    func replay(fps: Int, scene: Scene) throws {
        var tracker = boundTracker()
        var standard = FrameGate()
        var control = Score()
        var gate = FrameGate.photoshopUI
        var local = Score()
        var gated = Score()
        var frames: [LocalFrameSample] = []
        // 0.5 s warmup, 24 disjoint event windows. Jitter stays below one frame.
        for tick in 0..<((25 * fps + 1) / 2) {
            let time = Double(tick) / Double(fps) + Double((tick * 7) % 5) / 1_000
            let epoch = Int(time * 2)
            let cells = scene.grid(epoch: epoch, tick: tick)
            let sample = LocalFrameSample(
                scopeID: id, sequence: UInt32(tick + 1), captureGeneration: 1, layoutRevision: 1,
                timestamp: 1 + time, scope: scope, luma: cells
            )
            frames.append(sample)
            let defaultAccepted = standard.evaluateDetailed(sample: cells, timestamp: sample.timestamp).accepted
            if tick == 0 {
                #expect(defaultAccepted)
            } else if defaultAccepted {
                control.record(epoch: epoch, time: time, changes: scene.changes)
            }
            let accepted = gate.evaluateDetailed(sample: cells, timestamp: sample.timestamp).accepted
            if tick == 0 {
                #expect(accepted)
            } else if accepted {
                gated.record(epoch: epoch, time: time, changes: scene.changes)
            }

            // Independent streams. Gate deduplication would hide the tracker's confirmation frame.
            let decision = tracker.ingestFrame(sample, now: sample.timestamp)
            #expect(!decision.route.authorizesWrite)
            switch decision.route {
            case .recheckAXLocal, .escalateSemantic:
                #expect(decision.sceneNotice?.frameSeq == sample.sequence)
                local.record(epoch: epoch, time: time, changes: scene.changes)
            case .ignoreLocal, .observeUpdated: break
            case .invalidateAndBlock: Issue.record("Unexpected invalidation in valid trace")
            }
        }
        let name = "\(scene) \(fps)fps"
        let period = 1_000 / Double(fps)
        // Negative control: the default gate uses only the global mean threshold.
        control.verify(
            "\(name) default gate", expected: scene.changes,
            expectedMisses: scene == .smallControl ? scene.changes : 0, maxDelayMs: period + 4
        )
        gated.verify("\(name) localized gate", expected: scene.changes, maxDelayMs: period + 4)
        local.verify("\(name) tracker", expected: scene.changes, maxDelayMs: 2 * period + 4)
        #expect(gate.acceptedCount + gate.rateLimitedCount + gate.deduplicatedCount == frames.count)
        #expect(tracker.metrics.staleFramesDropped == 0)

        // Time only ingestion on a fresh tracker. No wall-clock performance assertions.
        var measured = boundTracker()
        var index = 0
        let report = SyntheticLatencyReport.measure(operation: "ingestFrame", iterations: frames.count) {
            let sample = frames[index]
            _ = measured.ingestFrame(sample, now: sample.timestamp)
            index += 1
        }
        #expect(measured.metrics == tracker.metrics)
        #expect(report.provenance == .syntheticOfflineNotDeviceClaim)
        let p95 = try #require(report.p95Ms)
        print("synthetic offline \(name) ingestFrame n=\(index) processingP95Ms=\(p95)")
    }
}
