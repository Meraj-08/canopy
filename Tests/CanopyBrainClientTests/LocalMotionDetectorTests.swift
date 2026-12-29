import ApplicationServices
import CoreGraphics
import CoreVideo
import Foundation
import ScreenCaptureKit
import Testing
@testable import CanopyBrainClient

@Suite("W13.7 · Low-latency local motion detection: baseline reproduction, 15/30/60 FPS sequences, and safety")
struct LocalMotionDetectorTests {
    private let retinaDisplay = DisplayGeometry(id: 1, widthPt: 1512, heightPt: 982, scale: 2.0, originX: 0, originY: 0)
    private var scope: WindowCaptureScope {
        WindowCaptureScope(
            pid: 512,
            bundle: "com.example.MotionFixture",
            windowID: 9137,
            bounds: CGRect(x: 100, y: 80, width: 960, height: 640),
            display: retinaDisplay
        )
    }

    // Deterministic offline PRNG (xorshift64*) so all noisy fixtures are 100% reproducible.
    private struct DeterministicRNG {
        var state: UInt64
        init(seed: UInt64) { self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }
        mutating func nextUInt64() -> UInt64 {
            state ^= state >> 12
            state ^= state << 25
            state ^= state >> 27
            return state &* 0x2545_F491_4F6C_DD1D
        }
        mutating func nextUnitDouble() -> Double {
            Double(nextUInt64() >> 11) / Double(1 << 53)
        }
        /// Approximate Gaussian via Irwin-Hall sum of 6 uniforms (zero trig overhead, mean 0, std 1).
        mutating func nextGaussian(sigma: Double) -> Double {
            var sum = 0.0
            for _ in 0..<6 { sum += nextUnitDouble() }
            return (sum - 3.0) * sqrt(2.0) * sigma
        }
    }

    private func flatGrid(_ luma: UInt8, width: Int = 32, height: Int = 32) -> [UInt8] {
        [UInt8](repeating: luma, count: width * height)
    }

    private func paintRect(
        in grid: inout [UInt8],
        cols: ClosedRange<Int>,
        rows: ClosedRange<Int>,
        luma: UInt8,
        width: Int = 32,
        height: Int = 32
    ) {
        for r in max(0, rows.lowerBound)...min(height - 1, rows.upperBound) {
            for c in max(0, cols.lowerBound)...min(width - 1, cols.upperBound) {
                grid[r * width + c] = luma
            }
        }
    }

    private func makeBGRA(
        width: Int = 320,
        height: Int = 200,
        background: UInt8 = 40,
        rect: (x: Int, y: Int, w: Int, h: Int, luma: UInt8)? = nil
    ) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &result)
        try #require(status == kCVReturnSuccess)
        let buffer = try #require(result)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer))
        let bpr = CVPixelBufferGetBytesPerRow(buffer)
        for row in 0..<height {
            let ptr = base.advanced(by: row * bpr).assumingMemoryBound(to: UInt8.self)
            for col in 0..<width {
                var val = background
                if let rect,
                   col >= rect.x, col < rect.x + rect.w,
                   row >= rect.y, row < rect.y + rect.h {
                    val = rect.luma
                }
                let o = col * 4
                ptr[o] = val
                ptr[o + 1] = val
                ptr[o + 2] = val
                ptr[o + 3] = 255
            }
        }
        return buffer
    }

    /// Generates realistic desktop synthetic sequences at 15, 30, and 60 FPS:
    /// - `static`: unchanged desktop window
    /// - `subtle`: localized low-contrast UI control highlights (+10..+14 luma on a 3x3 patch) toggled every 0.5s
    /// - `moving`: continuous smoothly translating 4x4 target across the window at every frame
    /// - `noisy`: Gaussian sensor/dither noise (sigma=6) + periodic global micro-flicker (±8) + isolated 1-cell spikes
    enum SequenceKind: String, CaseIterable {
        case `static`
        case subtle
        case moving
        case noisy
    }

    private struct FrameFixture {
        let index: Int
        let timestamp: Double
        let grid32: [UInt8]
        let sample16: [UInt8]
        let expectedEventEpoch: Int?
        let expectsMotion: Bool
    }

    private func buildSequence(_ kind: SequenceKind, fps: Int, durationSeconds: Double = 4.0) -> [FrameFixture] {
        let totalFrames = Int((durationSeconds * Double(fps)).rounded())
        var rng = DeterministicRNG(seed: UInt64(fps * 1009 + kind.rawValue.utf8.reduce(0) { $0 + Int($1) }))
        var out: [FrameFixture] = []
        out.reserveCapacity(totalFrames)

        // Base desktop layout with subtle chrome so optical flow & flicker fixtures are realistic.
        var base = flatGrid(48)
        paintRect(in: &base, cols: 0...31, rows: 0...2, luma: 72)
        paintRect(in: &base, cols: 2...8, rows: 6...12, luma: 62)

        for idx in 0..<totalFrames {
            let t = 10.0 + Double(idx) / Double(fps)
            var grid = base
            var expectedEpoch: Int? = nil
            var expectsMotion = false

            switch kind {
            case .static:
                break

            case .subtle:
                // Toggle a compact 3x3 UI control by +12 luma (below legacy 20-luma cell threshold) every 0.5s.
                let epoch = Int(floor((Double(idx) / Double(fps)) * 2.0))
                let prevEpoch = idx > 0 ? Int(floor((Double(idx - 1) / Double(fps)) * 2.0)) : 0
                if !epoch.isMultiple(of: 2) {
                    paintRect(in: &grid, cols: 14...16, rows: 14...16, luma: 60)
                }
                if idx > 0 && epoch != prevEpoch {
                    expectedEpoch = epoch
                    expectsMotion = true
                }

            case .moving:
                // Continuous translating 4x4 target moving every frame (smooth pan across X & Y).
                let progress = Double(idx) / Double(max(1, totalFrames - 1))
                let fx = 4.0 + progress * 20.0
                let fy = 8.0 + sin(progress * 2.0 * .pi) * 4.0
                let x0 = Int(floor(fx))
                let y0 = Int(floor(fy))
                let fracX = fx - Double(x0)
                // Bilinear-blended leading/trailing columns mimic real sub-pixel motion at 15/30/60 FPS.
                for r in y0..<(y0 + 4) {
                    for c in x0...(x0 + 4) {
                        guard r >= 0, r < 32, c >= 0, c < 32 else { continue }
                        let coverage: Double
                        if c == x0 {
                            coverage = 1.0 - fracX
                        } else if c == x0 + 4 {
                            coverage = fracX
                        } else {
                            coverage = 1.0
                        }
                        let bg = Double(grid[r * 32 + c])
                        grid[r * 32 + c] = UInt8(clamping: Int((bg + coverage * 150.0).rounded()))
                    }
                }
                if idx > 0 {
                    expectedEpoch = idx
                    expectsMotion = true
                }

            case .noisy:
                // Combine three real-world desktop noise sources:
                // 1) Gaussian temporal noise (sigma = 5.5 luma) across all cells
                // 2) Global illumination micro-flicker (±6 luma every other frame)
                // 3) Isolated single-cell salt-and-pepper spike (+65 luma)
                let flicker: Double = (idx % 2 == 0) ? 6.0 : -6.0
                for i in 0..<grid.count {
                    let noisyVal = Double(grid[i]) + flicker + rng.nextGaussian(sigma: 5.5)
                    grid[i] = UInt8(clamping: Int(noisyVal.rounded()))
                }
                // Deterministic non-adjacent isolated 1-cell spike.
                let spikeRow = 4 + ((idx * 7) % 24)
                let spikeCol = 4 + ((idx * 11) % 24)
                grid[spikeRow * 32 + spikeCol] = UInt8(clamping: Int(grid[spikeRow * 32 + spikeCol]) + 65)
            }

            let sample16 = LocalMotionGridExtractor.downsample16x16(from: grid, width: 32, height: 32)
            out.append(FrameFixture(
                index: idx,
                timestamp: t,
                grid32: grid,
                sample16: sample16,
                expectedEventEpoch: expectedEpoch,
                expectsMotion: expectsMotion
            ))
        }
        return out
    }

    // MARK: - 1. Baseline Reproduction on origin/main

    @Test func baselineReproducesSubtleMissesMovingMissesAndNoisyFalseAlarms() {
        // Reproduce exact origin/main baseline limitations across subtle, moving, and noisy 30 FPS sequences:
        // A. Legacy WindowFrameCache (dedupThreshold 0.008, localizedCellDeltaThreshold 20, minLocalizedChangedCells 4)
        //    misses 100% of subtle +12 luma localized changes AND fires massive false alarms on noisy frames.
        let subtleFrames = buildSequence(.subtle, fps: 30, durationSeconds: 3.0)
        let baselineSubtleCache = WindowFrameCache(
            scope: scope, generation: 1, layoutRevision: 0,
            dedupThreshold: 0.008, localizedCellDeltaThreshold: 20, minLocalizedChangedCells: 4
        )
        var legacySubtleHits = 0
        var expectedSubtleTransitions = 0
        for f in subtleFrames {
            let admitted = baselineSubtleCache.admit(timestamp: f.timestamp, sample: f.sample16, now: f.timestamp)
            if f.index == 0 {
                #expect(admitted)
            } else {
                if f.expectsMotion { expectedSubtleTransitions += 1 }
                if admitted { legacySubtleHits += 1 }
            }
        }
        // Legacy cache misses subtle +12 luma UI transitions (only 1 frame admitted due to 1.5s maxAge expiry).
        #expect(expectedSubtleTransitions >= 4)
        #expect(legacySubtleHits <= 1)

        // B. Legacy WindowFrameCache fires massive false alarms on noisy sequences (Gaussian + flicker).
        let noisyFrames = buildSequence(.noisy, fps: 30, durationSeconds: 2.0)
        let baselineNoisyCache = WindowFrameCache(
            scope: scope, generation: 1, layoutRevision: 0,
            dedupThreshold: 0.008, localizedCellDeltaThreshold: 20, minLocalizedChangedCells: 4
        )
        var legacyNoisyFalseAlarms = 0
        for f in noisyFrames {
            let admitted = baselineNoisyCache.admit(timestamp: f.timestamp, sample: f.sample16, now: f.timestamp)
            if f.index > 0 && admitted { legacyNoisyFalseAlarms += 1 }
        }
        #expect(legacyNoisyFalseAlarms > 20)

        // C. Legacy LocalObservationTracker requires two identical consecutive frames (stabilityTolerance <= 6),
        //    so continuous smooth motion at 30 FPS is misclassified as transient animation and missed while moving.
        let movingFrames = buildSequence(.moving, fps: 30, durationSeconds: 2.0)
        var tracker = LocalObservationTracker()
        let sid = UUID()
        tracker.bind(scopeID: sid, scope: scope, captureGeneration: 1, layoutRevision: 0, now: 10.0)
        var legacyMovingDetections = 0
        for f in movingFrames {
            let sample = LocalFrameSample(
                scopeID: sid, sequence: UInt32(f.index + 1), captureGeneration: 1, layoutRevision: 0,
                timestamp: f.timestamp, scope: scope, gridWidth: 16, gridHeight: 16, luma: f.sample16
            )
            let decision = tracker.ingestFrame(sample, now: f.timestamp)
            if f.index > 0 && (decision.route == .recheckAXLocal || decision.route == .escalateSemantic(reason: "large_scene_change")) {
                legacyMovingDetections += 1
            }
        }
        print("baseline reproduction (30fps): subtleHits=\(legacySubtleHits)/\(expectedSubtleTransitions) noisyFalseAlarms=\(legacyNoisyFalseAlarms)/\(noisyFrames.count - 1) trackerMovingDetections=\(legacyMovingDetections)/\(movingFrames.count - 1)")
        #expect(legacyMovingDetections < (movingFrames.count - 1) / 2)
    }

    // MARK: - 2. W13.7 LocalMotionDetector Benchmark Matrix (15 / 30 / 60 FPS)

    @Test(arguments: [15, 30, 60], SequenceKind.allCases)
    func motionDetectionMatrixMeasuresLatencyMissesAndFalseAlarms(fps: Int, kind: SequenceKind) throws {
        let fixtures = buildSequence(kind, fps: fps, durationSeconds: 4.0)
        var detector = LocalMotionDetector()
        detector.bind(scope: scope, captureGeneration: 1, layoutRevision: 0)

        var latenciesMs: [Double?] = []
        latenciesMs.reserveCapacity(fixtures.count)

        var expectedEvents = 0
        var detectedEpochs = Set<Int>()
        var movingHits = 0
        var movingFlowEstimates = 0
        var falseAlarms = 0

        for f in fixtures {
            let signal = detector.process(
                luma: f.grid32,
                gridWidth: 32,
                gridHeight: 32,
                timestamp: f.timestamp,
                frameSeq: UInt32(f.index + 1),
                scope: scope,
                captureGeneration: 1,
                layoutRevision: 0
            )
            #expect(!signal.authorizesWrite)
            #expect(signal.windowID == scope.windowID)
            #expect(signal.captureGeneration == 1)
            latenciesMs.append(signal.processingLatencyMs)

            if f.index == 0 {
                #expect(signal.kind == .baseline)
                #expect(signal.shouldAdmitFrame)
                continue
            }

            switch kind {
            case .static, .noisy:
                if signal.motionDetected { falseAlarms += 1 }

            case .subtle:
                if let epoch = f.expectedEventEpoch {
                    expectedEvents += 1
                    if signal.motionDetected {
                        detectedEpochs.insert(epoch)
                    }
                } else if signal.motionDetected {
                    // Allow a 1-frame lag if sub-threshold, otherwise count as redundant false alarm.
                    let currentEpoch = Int(floor((Double(f.index) / Double(fps)) * 2.0))
                    if currentEpoch > 0 && !detectedEpochs.contains(currentEpoch) {
                        detectedEpochs.insert(currentEpoch)
                    } else {
                        falseAlarms += 1
                    }
                }

            case .moving:
                expectedEvents += 1
                if signal.motionDetected {
                    movingHits += 1
                    if signal.motionVector != nil {
                        movingFlowEstimates += 1
                    }
                }
            }
        }

        let p50 = try #require(TelemetrySpanMath.nearestRankPercentile(latenciesMs, percentile: 50))
        let p95 = try #require(TelemetrySpanMath.nearestRankPercentile(latenciesMs, percentile: 95))
        let p99 = try #require(TelemetrySpanMath.nearestRankPercentile(latenciesMs, percentile: 99))

        let misses: Int
        switch kind {
        case .static, .noisy:
            misses = 0
        case .subtle:
            misses = max(0, expectedEvents - detectedEpochs.count)
        case .moving:
            // At 60 FPS with slow sub-cell motion, every frame or every second frame accumulates above floor.
            misses = max(0, expectedEvents - movingHits)
        }

        print(String(
            format: "W13.7 offline %@ %dfps n=%d p50=%.3fms p95=%.3fms p99=%.3fms misses=%d/%d falseAlarms=%d flowEstimates=%d",
            kind.rawValue, fps, fixtures.count, p50, p95, p99, misses, expectedEvents, falseAlarms, movingFlowEstimates
        ))

        // Hard accuracy & low-latency assertions:
        // - Zero false alarms on static, subtle hold frames, and noisy (Gaussian + flicker + salt-and-pepper).
        #expect(falseAlarms == 0)
        // - Zero misses on subtle localized UI transitions across 15/30/60 FPS.
        if kind == .subtle {
            #expect(misses == 0)
        }
        // - High continuous tracking on moving sequences (allow <= 10% quiet sub-cell accumulation frames at 60 FPS).
        if kind == .moving {
            let maxAllowedMisses = fps == 60 ? max(2, expectedEvents / 10) : 0
            #expect(misses <= maxAllowedMisses)
            #expect(movingFlowEstimates > 0)
        }
        // - Well below frame budget (even 60 FPS = 16.67 ms; p95 should stay well under 2.0 ms even in debug builds).
        #expect(p95 < 2.0)
    }

    // MARK: - 3. Direct CVPixelBuffer Extraction & Optical Flow Direction Accuracy

    @Test func directPixelBufferExtractionAndOpticalFlowDirectionMatchTranslation() throws {
        var detector = LocalMotionDetector()
        detector.bind(scope: scope, captureGeneration: 2, layoutRevision: 1)

        var extractionLatencies: [Double?] = []
        var totalLatencies: [Double?] = []
        let clock = ContinuousClock()

        // Move a 64x48 bright box rightward (+20px/frame) and downward (+10px/frame) across a 640x400 BGRA buffer.
        var lastVector: LocalMotionVector?
        for i in 0..<8 {
            let buf = try makeBGRA(
                width: 640,
                height: 400,
                background: 36,
                rect: (x: 80 + i * 20, y: 60 + i * 10, w: 80, h: 60, luma: 220)
            )
            let t0 = clock.now
            let grids = try #require(LocalMotionGridExtractor.extract(from: buf, width: 32, height: 32))
            let t1 = clock.now
            let signal = detector.process(
                luma: grids.motionLuma,
                gridWidth: grids.gridWidth,
                gridHeight: grids.gridHeight,
                timestamp: 1.0 + Double(i) / 30.0,
                frameSeq: UInt32(i + 1),
                scope: scope,
                captureGeneration: 2,
                layoutRevision: 1
            )
            let t2 = clock.now

            let extractMs = Double((t1 - t0).components.seconds) * 1000 + Double((t1 - t0).components.attoseconds) / 1e15
            let totalMs = Double((t2 - t0).components.seconds) * 1000 + Double((t2 - t0).components.attoseconds) / 1e15
            extractionLatencies.append(extractMs)
            totalLatencies.append(totalMs)

            #expect(grids.motionLuma.count == 1024)
            #expect(grids.sample16x16.count == 256)
            #expect(!signal.authorizesWrite)
            if i > 0 {
                #expect(signal.motionDetected)
                #expect(signal.kind == .moving)
                if let v = signal.motionVector {
                    // Rightward (+dx) and downward (+dy) displacement.
                    #expect(v.dxGrid > 0.25)
                    #expect(v.dyGrid > 0.1)
                    #expect(v.dxPt > 0)
                    #expect(v.dyPt > 0)
                    #expect(v.speedPtPerSec > 0)
                    lastVector = v
                }
            }
        }

        let extractP95 = try #require(TelemetrySpanMath.nearestRankPercentile(extractionLatencies, percentile: 95))
        let totalP95 = try #require(TelemetrySpanMath.nearestRankPercentile(totalLatencies, percentile: 95))
        print(String(format: "W13.7 BGRA 640x400 extractP95=%.3fms endToEndP95=%.3fms", extractP95, totalP95))
        #expect(lastVector != nil)
        #expect(totalP95 < 5.0)
    }

    @Test func movingObjectOverNoisyBackgroundIsStillDetected() {
        var rng = DeterministicRNG(seed: 4242)
        var detector = LocalMotionDetector()
        detector.bind(scope: scope, captureGeneration: 3, layoutRevision: 0)

        var hits = 0
        for i in 0..<20 {
            var grid = flatGrid(50)
            for idx in 0..<grid.count {
                grid[idx] = UInt8(clamping: Int((50.0 + rng.nextGaussian(sigma: 5.0)).rounded()))
            }
            paintRect(in: &grid, cols: (4 + i)...(7 + i), rows: 10...14, luma: 220)
            let sig = detector.process(
                luma: grid, timestamp: 1.0 + Double(i) / 30.0, frameSeq: UInt32(i + 1),
                scope: scope, captureGeneration: 3, layoutRevision: 0
            )
            if i > 0 && sig.motionDetected { hits += 1 }
        }
        #expect(hits == 19)
    }

    // MARK: - 4. Safety, Privacy, Revocation, Generation, and ID-Only Wire Invariants

    @Test func stopAndRevocationWipeBuffersRejectLateFramesAndEnforceReadOnlyContract() throws {
        var detector = LocalMotionDetector()
        detector.bind(scope: scope, captureGeneration: 5, layoutRevision: 2)

        let base = flatGrid(60)
        let baselineSig = detector.process(
            luma: base, timestamp: 10.0, frameSeq: 1,
            scope: scope, captureGeneration: 5, layoutRevision: 2
        )
        #expect(baselineSig.kind == .baseline)
        #expect(detector.hasRetainedFrameBytes)
        #expect(!baselineSig.authorizesWrite)

        // Mismatched generation, layoutRevision, or windowID must be rejected without mutating state.
        let wrongGen = detector.process(
            luma: flatGrid(200), timestamp: 10.05, frameSeq: 2,
            scope: scope, captureGeneration: 4, layoutRevision: 2
        )
        #expect(wrongGen.kind == .invalidated && !wrongGen.motionDetected && !wrongGen.shouldAdmitFrame)

        let wrongRev = detector.process(
            luma: flatGrid(200), timestamp: 10.06, frameSeq: 3,
            scope: scope, captureGeneration: 5, layoutRevision: 3
        )
        #expect(wrongRev.kind == .invalidated && !wrongRev.shouldAdmitFrame)

        // Regressing timestamp must be dropped.
        let regressing = detector.process(
            luma: flatGrid(200), timestamp: 9.9, frameSeq: 4,
            scope: scope, captureGeneration: 5, layoutRevision: 2
        )
        #expect(regressing.kind == .invalidated && !regressing.shouldAdmitFrame)

        // Excluded password manager bundle must be rejected immediately.
        let secretScope = WindowCaptureScope(
            pid: 999, bundle: "com.1password.1password", windowID: 44,
            bounds: scope.bounds, display: retinaDisplay
        )
        var secretDetector = LocalMotionDetector()
        secretDetector.bind(scope: secretScope, captureGeneration: 1, layoutRevision: 0)
        #expect(secretDetector.isStopped)
        let secretSig = secretDetector.process(
            luma: flatGrid(200), timestamp: 10.1, frameSeq: 1,
            scope: secretScope, captureGeneration: 1, layoutRevision: 0
        )
        #expect(secretSig.kind == .invalidated && !secretSig.shouldAdmitFrame && !secretDetector.hasRetainedFrameBytes)

        // Stop wipes all retained luma/background buffers and blocks subsequent frames.
        detector.stop()
        #expect(detector.isStopped)
        #expect(!detector.hasRetainedFrameBytes)
        let postStop = detector.process(
            luma: flatGrid(220), timestamp: 10.2, frameSeq: 5,
            scope: scope, captureGeneration: 5, layoutRevision: 2
        )
        #expect(postStop.kind == .invalidated && !postStop.motionDetected && !postStop.shouldAdmitFrame)
        #expect(!detector.hasRetainedFrameBytes)

        // Signal serialization is strictly ID/geometry-only (no pixels, no JPEG, authorizes_write == false).
        let data = try JSONEncoder().encode(baselineSig)
        let decoded = try JSONDecoder().decode(LocalMotionSignal.self, from: data)
        #expect(decoded == baselineSig)
        #expect(!decoded.authorizesWrite)
        let dict = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(dict["authorizes_write"] as? Bool == false)
        #expect(dict["jpeg"] == nil && dict["luma"] == nil && dict["pixels"] == nil)
    }

    // MARK: - 5. Production Integration at Authorized Frame Source (WindowStreamOutput + WindowFrameCache + WindowFrameStream)

    @MainActor @Test func authorizedWindowFrameStreamEmitsLocalMotionDropsNoisyFramesAndWipesOnClose() async throws {
        let target = try #require(DesktopTarget(pid: scope.pid, bundle: scope.bundle, window: AXUIElementCreateApplication(scope.pid)))
        let facts = WindowFacts(
            permitted: { true },
            focused: { _, _ in self.scope },
            listed: { _ in [[
                kCGWindowIsOnscreen as String: true,
                kCGWindowOwnerPID as String: self.scope.pid,
                kCGWindowNumber as String: self.scope.windowID,
                kCGWindowName as String: "MotionFixture"
            ]] },
            find: { _ in (self.scope.windowID, self.scope.display) }
        )
        let stream = WindowFrameStream(
            target: target,
            authorized: { true },
            lostConsent: {},
            windows: facts
        )
        try #require(stream.pin(scope) == scope)
        let sink = stream.makeOutput(for: scope)
        stream.deliver(from: sink, scope: scope)

        let updates = stream.localMotionUpdates()
        let collector = Task { () -> [LocalMotionSignal] in
            var collected: [LocalMotionSignal] = []
            for await signal in updates {
                collected.append(signal)
            }
            return collected
        }
        // Yield briefly so the subscriber task attaches before frames arrive.
        await Task.yield()

        // 1. Baseline BGRA frame arrives -> admitted and baseline signal recorded.
        let baseBuf = try makeBGRA(width: 320, height: 200, background: 48, rect: (x: 40, y: 40, w: 40, h: 40, luma: 180))
        let t0 = Date().timeIntervalSince1970 - 0.30
        sink.receive(status: .complete, pixels: baseBuf, age: 0, now: t0, hostTimestamp: LocalWindowObservation.now)
        #expect(stream.latestLocalMotionSignal?.kind == .baseline)
        #expect(sink.cache.metrics.admittedCount == 1)

        // 2. Identical static frame -> dropped before CGImage/JPEG conversion!
        sink.receive(status: .complete, pixels: baseBuf, age: 0, now: t0 + 0.033, hostTimestamp: LocalWindowObservation.now)
        #expect(stream.latestLocalMotionSignal?.kind == .staticScene)
        #expect(sink.cache.metrics.admittedCount == 1)
        #expect(sink.cache.metrics.deduplicatedCount == 1)

        // 3. Global micro-flicker (+6 luma everywhere) -> suppressed locally without admission!
        let flickerBuf = try makeBGRA(width: 320, height: 200, background: 54, rect: (x: 40, y: 40, w: 40, h: 40, luma: 186))
        sink.receive(status: .complete, pixels: flickerBuf, age: 0, now: t0 + 0.066, hostTimestamp: LocalWindowObservation.now)
        #expect(stream.latestLocalMotionSignal?.kind == .staticScene)
        #expect(sink.cache.metrics.admittedCount == 1)
        #expect(sink.cache.metrics.deduplicatedCount == 2)

        // 4. Subtle localized UI change (+12 luma on a 30x25 control) -> detected and admitted!
        let subtleBuf = try makeBGRA(width: 320, height: 200, background: 48, rect: (x: 40, y: 40, w: 40, h: 40, luma: 180))
        CVPixelBufferLockBaseAddress(subtleBuf, [])
        if let basePtr = CVPixelBufferGetBaseAddress(subtleBuf) {
            let bpr = CVPixelBufferGetBytesPerRow(subtleBuf)
            for row in 100..<125 {
                let ptr = basePtr.advanced(by: row * bpr).assumingMemoryBound(to: UInt8.self)
                for col in 140..<170 {
                    let o = col * 4
                    ptr[o] = 60; ptr[o + 1] = 60; ptr[o + 2] = 60; ptr[o + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(subtleBuf, [])
        sink.receive(status: .complete, pixels: subtleBuf, age: 0, now: t0 + 0.10, hostTimestamp: LocalWindowObservation.now)
        let subtleSignal = try #require(stream.latestLocalMotionSignal)
        #expect(subtleSignal.motionDetected)
        #expect(!subtleSignal.authorizesWrite)
        #expect(sink.cache.metrics.admittedCount == 2)

        // 5. Moving object (+30px right, +10px down) -> detected as `.moving` with positive optical flow!
        let movedBuf = try makeBGRA(width: 320, height: 200, background: 48, rect: (x: 70, y: 50, w: 40, h: 40, luma: 180))
        sink.receive(status: .complete, pixels: movedBuf, age: 0, now: t0 + 0.133, hostTimestamp: LocalWindowObservation.now)
        let movingSignal = try #require(stream.latestLocalMotionSignal)
        #expect(movingSignal.motionDetected)
        #expect(movingSignal.kind == .moving)
        #expect((movingSignal.motionVector?.dxGrid ?? 0) > 0.5)
        #expect(!movingSignal.authorizesWrite)
        #expect(sink.cache.metrics.admittedCount == 3)

        // Allow MainActor motion dispatch tasks to deliver before closing stream.
        try await Task.sleep(for: .milliseconds(30))

        // 6. Close stream -> wipes detector pixel buffers, clears latest signal, and finishes subscribers.
        stream.close()
        #expect(stream.latestLocalMotionSignal == nil)
        #expect(sink.cache.stopped)
        #expect(!sink.cache.motionMetrics.hasRetainedFrameBytes)

        let delivered = await collector.value
        #expect(delivered.count >= 4)
        #expect(delivered.allSatisfy { !$0.authorizesWrite && $0.windowID == scope.windowID })
    }
}
