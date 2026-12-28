import CanopyBrainClient
import Foundation
import Testing

struct AdaptiveFrameSelectionPolicyTests {
    private let scope = UUID()

    private func frame(_ seq: UInt32?, _ time: Double, scopeID: UUID? = nil,
                       window: UInt32 = 5, generation: UInt64 = 2, layout: UInt64 = 1) -> NativeObservationIdentity {
        NativeObservationIdentity(scopeID: scopeID ?? scope, windowID: window, captureGeneration: generation,
                                  layoutRevision: layout, frameSeq: seq, timestamp: time)
    }

    private func policy() -> AdaptiveFrameSelectionPolicy {
        AdaptiveFrameSelectionPolicy(binding: frame(nil, 0), consentRevision: 3)
    }

    private func select(_ policy: AdaptiveFrameSelectionPolicy, _ input: NativeObservationIdentity,
                        _ change: VisualChangeKind = .unchanged, target: Bool = false, busy: Bool = false,
                        revision: UInt64 = 3, consent: Bool = true, privacy: Bool = true,
                        status: ObservationFreshnessState.Status = .fresh, now: Double? = nil) -> NativeObservationIdentity? {
        policy.evaluate(frame: input, freshness: status, change: change, targetChanged: target,
                        backpressured: busy, consentRevision: revision, consentIsCurrent: consent,
                        privacyAllowed: privacy, now: now ?? input.timestamp)
    }

    @Test func stableAnimationAndSettledPromotion() {
        let p = policy()
        #expect(select(p, frame(1, 0)) != nil)
        #expect(select(p, frame(2, 4)) == nil)
        #expect(select(p, frame(3, 5), .transientAnimation) != nil)
        #expect(select(p, frame(4, 5.1), .transientAnimation) == nil)
        #expect(select(p, frame(4, 5.1), .localControlChange, now: 5.5) != nil)
        #expect(select(p, frame(4, 5.1), .localControlChange, now: 5.6) == nil)
        #expect(select(p, frame(5, 5.7), target: true) != nil)
    }

    private func pressured() -> AdaptiveFrameSelectionPolicy {
        let p = policy()
        #expect(select(p, frame(1, 0)) != nil)
        #expect(select(p, frame(2, 1), .targetVisualShift, busy: true) == nil)
        return p
    }

    @Test func pressureCoalescesAndExpires() {
        let p = pressured()
        #expect(select(p, frame(3, 1.1), busy: true) == nil)
        #expect(select(p, frame(4, 1.2)) == frame(4, 1.2))
        #expect(select(p, frame(5, 1.3)) == nil)
        #expect(select(pressured(), frame(2, 1), now: 1.2) == frame(2, 1))
        #expect(select(pressured(), frame(3, 3)) == frame(3, 3))
    }

    @Test(arguments: [15, 30, 60])
    func recoveryAfterStaticChange(fps: Int) {
        func replay(seconds: Double, status: ObservationFreshnessState.Status) {
            let p = policy()
            #expect(select(p, frame(1, 0)) != nil)
            let release = Int((seconds * Double(fps)).rounded(.up))
            var selections = [Int]()
            for tick in 0..<(release + 5 * fps) {
                let blocked = tick < release
                let input = frame(UInt32(tick + 2), 1 + Double(tick) / Double(fps))
                let result = select(p, input, tick == 0 ? .localControlChange : .unchanged,
                                    busy: blocked && status == .fresh, status: blocked ? status : .fresh)
                if let result {
                    #expect(!blocked && result == input)
                    selections.append(tick - release)
                }
            }
            #expect(selections == [0], "fps=\(fps) status=\(status) duration=\(seconds)")
        }
        for seconds in [1.5, 3, 6] { replay(seconds: seconds, status: .fresh) }
        for status: ObservationFreshnessState.Status in [.uninitialized, .unknownOwnActionInFlight,
            .staleFrame, .staleAX, .crossModalSkewExceeded, .preWriteEvidence, .unpairedEvidence, .invalidated] {
            replay(seconds: 3, status: status)
        }
    }

    @Test func overAgeChangeRequiresNewEvidence() {
        let p = policy()
        #expect(select(p, frame(1, 0)) != nil)
        #expect(select(p, frame(2, 1), .largeSceneChange, now: 3) == nil)
        #expect(select(p, frame(3, 3.1)) == frame(3, 3.1))
        #expect(select(p, frame(4, 3.2)) == nil)
    }

    @Test func tiedTimestampsRequireForwardSequence() {
        let p = policy()
        #expect(select(p, frame(.max, 1)) != nil)
        #expect(select(p, frame(1, 1), .largeSceneChange) == frame(1, 1))
        #expect(select(p, frame(1, 1), .largeSceneChange) == nil)
        #expect(select(p, frame(.max, 1), .largeSceneChange) == nil)
        #expect(select(p, frame(2, 0.9), .largeSceneChange, now: 1) == nil)
        #expect(select(p, frame(2, 1), .localControlChange) == frame(2, 1))
    }

    @Test func invalidationAloneDoesNotReselectStaticScene() {
        let p = policy()
        #expect(select(p, frame(1, 0)) != nil)
        for tick in 2..<200 {
            let input = frame(UInt32(tick), Double(tick) / 30)
            #expect(select(p, input, status: tick.isMultiple(of: 2) ? .invalidated : .fresh) == nil)
        }
    }

    @Test(arguments: [15, 30, 60])
    func timestampTieOnConfirmedChange(fps: Int) {
        let window = WindowCaptureScope(
            pid: 501, bundle: "com.example.Editor", windowID: 5,
            bounds: CGRect(x: 0, y: 0, width: 800, height: 640),
            display: DisplayGeometry(id: 1, widthPt: 1200, heightPt: 900, scale: 2)
        )
        let p = policy()
        var tracker = LocalObservationTracker()
        tracker.bind(scopeID: scope, scope: window, captureGeneration: 2, layoutRevision: 1, now: 0)
        var picks = [Int]()
        let onset = fps / 2
        for tick in 0..<(onset + 5 * fps) {
            let time = 1 + Double(tick == onset + 1 ? onset : tick) / Double(fps)
            tracker.ingestAXSnapshot(LocalAXObservationSnapshot(
                scopeID: scope, captureGeneration: 2, layoutRevision: 1, timestamp: time,
                scope: window, elements: []
            ), now: time)
            let sample = LocalFrameSample(scopeID: scope, sequence: UInt32(tick + 1), captureGeneration: 2,
                                          layoutRevision: 1, timestamp: time, scope: window,
                                          luma: [UInt8](repeating: tick < onset ? 40 : 180, count: 256))
            let decision = tracker.ingestFrame(sample, now: time)
            let kind = decision.visualChange?.kind ?? .unchanged
            if tick == onset + 1 { #expect(kind == .largeSceneChange) }
            if select(p, sample.identity, kind, status: decision.freshness.status) != nil {
                picks.append(tick)
            }
        }
        #expect(picks == [0, onset + 2])
    }

    @Test func oldGenerationDoesNotRetireCurrentBinding() {
        let p = pressured()
        let late = frame(99, 0.5, generation: 1, layout: 0)
        #expect(select(p, late, now: 1.1) == nil)
        #expect(select(p, frame(3, 1.2)) == frame(3, 1.2))
        #expect(select(p, late, consent: false, now: 1.3) == nil)
        #expect(select(p, frame(4, 1.4), .largeSceneChange) == nil)
    }

    @Test func terminalBoundariesRetirePendingAndRejectReplay() {
        let next = frame(3, 1.1)
        let events: [(AdaptiveFrameSelectionPolicy) -> NativeObservationIdentity?] = [
            { $0.stop(); return nil },
            { select($0, next, consent: false) },
            { select($0, next, privacy: false) },
            { select($0, next, revision: 4) },
            { select($0, frame(3, 1.1, scopeID: UUID())) },
            { select($0, frame(3, 1.1, window: 6)) },
            { select($0, frame(3, 1.1, generation: 3)) },
            { select($0, frame(3, 1.1, layout: 2)) }
        ]
        for event in events {
            let p = pressured()
            #expect(event(p) == nil)
            #expect(select(p, frame(4, 1.2), .largeSceneChange) == nil)
        }
    }

    @Test func trackerInvalidationRequiresNewFreshBaseline() {
        let p = pressured()
        #expect(select(p, frame(3, 1.1), status: .invalidated) == nil)
        #expect(select(p, frame(3, 1.1)) == nil)
        #expect(select(p, frame(4, 1.2)) == frame(4, 1.2))
    }

    @Test func invalidEvidenceClearsPending() {
        for invalid in [frame(nil, 1.1), frame(0, 1.1), frame(1, 1.1), frame(2, 1.1),
                        frame(3, 0.9), frame(3, .nan), frame(3, .infinity), frame(3, 2)] {
            let p = pressured()
            #expect(select(p, invalid, .largeSceneChange, now: 1.2) == nil)
            #expect(select(p, frame(4, 1.3)) == frame(4, 1.3))
        }
        for status: ObservationFreshnessState.Status in [.uninitialized, .unknownOwnActionInFlight, .staleFrame,
            .staleAX, .crossModalSkewExceeded, .preWriteEvidence, .unpairedEvidence] {
            let p = pressured()
            #expect(select(p, frame(3, 1.1), status: status) == nil)
            #expect(select(p, frame(4, 1.2)) == frame(4, 1.2))
        }
        for time: Double in [.nan, .infinity, 0.9, 4] {
            #expect(select(pressured(), frame(3, 1.1), .largeSceneChange, now: time) == nil)
        }
    }
}

extension AdaptiveFrameSelectionPolicyTests {
    @Test(arguments: [15, 30, 60])
    func replay(fps: Int) {
        let window = WindowCaptureScope(
            pid: 501, bundle: "com.example.Editor", windowID: 5,
            bounds: CGRect(x: 0, y: 0, width: 800, height: 640),
            display: DisplayGeometry(id: 1, widthPt: 1200, heightPt: 900, scale: 2)
        )
        var tracker = LocalObservationTracker()
        tracker.bind(scopeID: scope, scope: window, captureGeneration: 2, layoutRevision: 1, now: 0)
        var gate = FrameGate.photoshopUI
        let adaptive = policy()
        var baselineTicks = [Int]()
        var selectedTicks = [Int]()
        var confirmed = [VisualChangeKind]()
        for tick in 0..<(8 * fps) {
            let time = 1 + Double(tick) / Double(fps)
            var grid = [UInt8](repeating: tick >= 6 * fps ? 180 : 40, count: 256)
            if (fps..<(3 * fps)).contains(tick) {
                for i in 0..<4 { grid[i] = tick.isMultiple(of: 2) ? 110 : 210 }
            }
            if tick >= 4 * fps { for i in 16..<20 { grid[i] = 220 } }
            if tick >= 5 * fps { for i in 32..<64 { grid[i] = 120 } }
            let sample = LocalFrameSample(scopeID: scope, sequence: UInt32(tick + 1), captureGeneration: 2,
                                          layoutRevision: 1, timestamp: time, scope: window, luma: grid)
            // Complete synthetic AX reread before each sample, including after
            // the tracker's visual invalidation on a confirmed transition.
            tracker.ingestAXSnapshot(LocalAXObservationSnapshot(
                scopeID: scope, captureGeneration: 2, layoutRevision: 1, timestamp: time,
                scope: window, elements: []
            ), now: time)
            let decision = tracker.ingestFrame(sample, now: time)
            let kind = decision.visualChange?.kind ?? .unchanged
            if kind != .unchanged && kind != .transientAnimation { confirmed.append(kind) }
            let busy = (7 * fps..<(7 * fps + 3)).contains(tick)
            let fresh = decision.freshness.status
            if !busy && fresh == .fresh && gate.evaluate(sample: grid, timestamp: time) != nil {
                baselineTicks.append(tick)
            }
            if let selected = select(adaptive, sample.identity, kind, target: tick == 7 * fps,
                                     busy: busy, status: fresh) {
                #expect(!busy && fresh == .fresh && selected == sample.identity)
                selectedTicks.append(tick)
            }
        }
        #expect(confirmed == [.localControlChange, .unexpectedOverlayOrRegion, .largeSceneChange])
        // Ground truth comes from the script. Allow two ticks for persistence
        // and reread, and require the target at the first unpressured tick.
        let windows = [0...0, (4 * fps)...(4 * fps + 2), (5 * fps)...(5 * fps + 2),
                       (6 * fps)...(6 * fps + 2), (7 * fps + 3)...(7 * fps + 3)]
        func hits(_ ticks: [Int]) -> Int {
            windows.filter { window in ticks.contains(where: window.contains) }.count
        }
        let misses = windows.count - hits(selectedTicks)
        let redundant = selectedTicks.count - hits(selectedTicks)
        let baselineRedundant = baselineTicks.count - hits(baselineTicks)
        print("W3 \(fps) fps: gate misses \(windows.count - hits(baselineTicks)), total \(baselineTicks.count) (\(baselineRedundant) redundant), adaptive \(selectedTicks.count) (\(redundant) redundant), misses \(misses)")
        #expect(misses == 0)
        // Newer trackers invalidate the spinner before either selector sees it.
        // Compare wasted selections separately from additional critical hits.
        #expect(redundant <= baselineRedundant)
    }
}
