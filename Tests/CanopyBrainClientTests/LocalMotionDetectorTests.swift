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

    /// The search region touches the edge here, so its offsets reach the first and last cells.
    @Test(arguments: [-1, 1], [-1, 1])
    func motionIntoEachCornerKeepsItsDirection(dx: Int, dy: Int) throws {
        var detector = LocalMotionDetector()
        detector.bind(scope: scope, captureGeneration: 1, layoutRevision: 0)
        var last: LocalMotionSignal?
        for step in 0..<3 {
            // Ends flush with the corner. The inner step gives the object some texture to follow.
            let col = dx < 0 ? 2 - step : 24 + step
            let row = dy < 0 ? 2 - step : 24 + step
            var grid = flatGrid(40)
            paintRect(in: &grid, cols: col...(col + 5), rows: row...(row + 5), luma: 150)
            paintRect(in: &grid, cols: (col + 2)...(col + 3), rows: (row + 2)...(row + 3), luma: 230)
            last = detector.process(luma: grid, timestamp: 10 + Double(step) / 30, scope: scope,
                                    captureGeneration: 1, layoutRevision: 0)
        }
        let signal = try #require(last)
        #expect(signal.normalizedBounds?.minX == (dx < 0 ? 0 : 25.0 / 32))
        #expect(signal.normalizedBounds?.maxY == (dy < 0 ? 7.0 / 32 : 1))
        let vector = try #require(signal.motionVector)
        #expect(vector.dxGrid * Double(dx) > 0.5)
        #expect(vector.dyGrid * Double(dy) > 0.5)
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

    @MainActor @Test(.timeLimit(.minutes(1))) func authorizedWindowFrameStreamEmitsLocalMotionDropsNoisyFramesAndWipesOnClose() async throws {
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
        defer { stream.close() }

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

        // A delayed reader still sees the change after the latest sample has settled.
        // All six fit in both eight-entry queues. Wait for delivery before revoking access.
        sink.receive(status: .complete, pixels: movedBuf, age: 0, now: t0 + 0.166,
                     hostTimestamp: LocalWindowObservation.now)
        #expect(stream.latestLocalMotionSignal?.kind == .staticScene)
        var reader = updates.makeAsyncIterator()
        var delivered: [LocalMotionSignal] = []
        for _ in 0..<6 {
            let next = await reader.next()
            delivered.append(try #require(next))
        }
        #expect(delivered.map(\.kind) == [.baseline, .staticScene, .staticScene, subtleSignal.kind, .moving, .staticScene])
        #expect(delivered[4] == movingSignal)
        #expect(delivered.allSatisfy { !$0.authorizesWrite && $0.windowID == scope.windowID })

        stream.close()
        #expect(stream.latestLocalMotionSignal == nil)
        #expect(sink.cache.stopped)
        #expect(!sink.cache.motionMetrics.hasRetainedFrameBytes)
        let end = await reader.next()
        #expect(end == nil)
    }

    // MARK: - 6. Material sparse changes, delivery-time revocation, and decoding invariants

    private static let sparseCells = [(4, 4), (4, 12), (12, 4), (12, 12)]

    private func productionCache() -> WindowFrameCache {
        WindowFrameCache(
            scope: scope, generation: 1, layoutRevision: 0,
            dedupThreshold: 0.008, localizedCellDeltaThreshold: 20, minLocalizedChangedCells: 4
        )
    }

    private func admit(_ grid: [UInt8], to cache: WindowFrameCache, at time: Double) -> Bool {
        cache.admit(
            timestamp: time,
            sample: LocalMotionGridExtractor.downsample16x16(from: grid, width: 32, height: 32),
            motionGrid: grid, gridWidth: 32, gridHeight: 32, now: time
        )
    }

    private func raisingSparseCells(_ grid: [UInt8], by delta: Int = 100) -> [UInt8] {
        var changed = grid
        for (row, col) in Self.sparseCells {
            changed[row * 32 + col] = UInt8(clamping: Int(changed[row * 32 + col]) + delta)
        }
        return changed
    }

    private func capturedFrame(_ grid: [UInt8], seq: UInt32, at time: Double) -> CapturedObservationFrame {
        CapturedObservationFrame(
            seq: seq, jpeg: Data([1]), captureGeneration: 1, scope: scope,
            sample: LocalMotionGridExtractor.downsample16x16(from: grid, width: 32, height: 32),
            timestamp: time
        )
    }

    @Test func motionHistoryOverflowRequiresANewerBasis() {
        let cache = productionCache()
        let quiet = flatGrid(80)
        var changed = quiet
        paintRect(in: &changed, cols: 20...24, rows: 4...8, luma: 180)
        let first = capturedFrame(quiet, seq: 1, at: 10)
        #expect(admit(quiet, to: cache, at: 10))
        #expect(cache.publish(first))
        // Overflow the 128-entry bound with disjoint changes. Even a goal
        // outside all retained rectangles needs coverage back to its basis.
        for index in 1...130 {
            #expect(admit(index.isMultiple(of: 2) ? quiet : changed, to: cache, at: 10 + Double(index) / 100))
        }
        let restored = capturedFrame(quiet, seq: 131, at: 11.3)
        #expect(cache.publish(restored))
        #expect(!admit(quiet, to: cache, at: 11.31))
        let goal = CGPoint(x: 220, y: 200)
        let old = VisualFrameBinding(first, layoutRevision: 0)
        let fresh = VisualFrameBinding(restored, layoutRevision: 0)
        #expect(cache.matches(old, now: 11.31))
        #expect(!cache.matchingSnapshot(old, now: 11.31, goal: goal).matches)
        #expect(cache.matchingSnapshot(fresh, now: 11.31, goal: goal).matches)
    }

    @Test func motionHistoryFollowsTheSignedBasisAndGoalWithinOneCache() {
        let cache = productionCache()
        let quiet = flatGrid(80)
        var changed = quiet
        paintRect(in: &changed, cols: 2...6, rows: 4...8, luma: 180)
        let first = capturedFrame(quiet, seq: 1, at: 10)
        let restored = capturedFrame(quiet, seq: 3, at: 10.1)
        let old = VisualFrameBinding(first, layoutRevision: 0)
        let fresh = VisualFrameBinding(restored, layoutRevision: 0)
        let goal = CGPoint(x: 220, y: 200)
        let elsewhere = CGPoint(x: 820, y: 200)
        #expect(admit(quiet, to: cache, at: 10))
        #expect(cache.publish(first))
        #expect(admit(changed, to: cache, at: 10.05))
        #expect(cache.latestMotionSignal?.windowPointBounds?.contains(goal) == true)
        #expect(admit(quiet, to: cache, at: 10.1))
        #expect(cache.publish(restored))
        #expect(!admit(quiet, to: cache, at: 10.15))
        #expect(cache.latestMotionSignal?.kind == .staticScene)
        #expect(cache.matches(old, now: 10.15))
        #expect(cache.matchingSnapshot(old, now: 10.15, goal: elsewhere).matches)
        #expect(!cache.matchingSnapshot(old, now: 10.15, goal: goal, requireAppearance: false).matches)
        #expect(cache.matchingSnapshot(fresh, now: 10.15, goal: goal).matches)
        #expect(!cache.matchingSnapshot(old, now: 10.15, goal: goal).matches)
        #expect(!cache.matchingSnapshot(fresh, now: 12, goal: goal).matches)

        let independent = productionCache()
        #expect(admit(quiet, to: independent, at: 10))
        #expect(independent.publish(first))
        #expect(independent.matchingSnapshot(old, now: 10.15, goal: goal).matches)
    }

    @Test(arguments: [15, 30, 60])
    func sparseMaterialStartupChangeRetiresThePreviousFrame(fps: Int) {
        let step = 1.0 / Double(fps)
        let before = flatGrid(40)
        let after = raisingSparseCells(before)

        // Published first frame: the change must retire it.
        let cache = productionCache()
        #expect(admit(before, to: cache, at: 10))
        #expect(cache.publish(capturedFrame(before, seq: 1, at: 10)))
        #expect(admit(after, to: cache, at: 10 + step))
        #expect(cache.latest(now: 10 + step) == nil)
        #expect(cache.latestMotionSignal?.motionDetected == true)
        #expect(cache.latestMotionSignal?.shouldAdmitFrame == true)
        #expect(cache.latestMotionSignal?.authorizesWrite == false)
        #expect(cache.publish(capturedFrame(after, seq: 2, at: 10 + step)))
        #expect(!admit(after, to: cache, at: 10 + 2 * step))
        #expect(cache.latestMotionSignal?.motionDetected == false)
        #expect(cache.latest(now: 10 + 2 * step)?.seq == 2)
        // The reverse change is just as material.
        #expect(admit(before, to: cache, at: 10 + 3 * step))

        // First frame still compressing: its late publication must be refused.
        let delayed = productionCache()
        #expect(admit(before, to: delayed, at: 10))
        #expect(admit(after, to: delayed, at: 10 + step))
        #expect(!delayed.publish(capturedFrame(before, seq: 1, at: 10)))
        #expect(delayed.latest(now: 10 + step) == nil)
        #expect(delayed.publish(capturedFrame(after, seq: 2, at: 10 + step)))
    }

    @Test(arguments: [15, 30, 60])
    func sparseMaterialChangeIsAdmittedOverNoiseWithoutNoisyAdmissions(fps: Int) throws {
        let frames = buildSequence(.noisy, fps: fps)
        let cache = productionCache()
        var falseAdmissions = 0
        var falseSignals = 0
        var latencies: [Double?] = []
        let clock = ContinuousClock()
        // Without the change, only the normal 1.5 s refresh may admit a noisy frame.
        var lastAdmitted = -Double.infinity
        for frame in frames {
            let refreshDue = frame.timestamp - lastAdmitted > WindowFrameCache.maxAge
            let began = clock.now
            let admitted = admit(frame.grid32, to: cache, at: frame.timestamp)
            let elapsed = (clock.now - began).components
            latencies.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15)
            if admitted { lastAdmitted = frame.timestamp }
            if admitted && !refreshDue { falseAdmissions += 1 }
            if cache.latestMotionSignal?.motionDetected == true { falseSignals += 1 }
        }
        print("W13.7 cache noisy \(fps)fps falseAdmissions=\(falseAdmissions)/\(frames.count - 1) falseSignals=\(falseSignals)")
        // One 15 FPS pass has 60 samples, where three stalls elsewhere on the Mac decide the p95.
        var processorMs: [Double?] = []
        while latencies.count < 960 {
            let repeated = productionCache()
            for frame in frames {
                let processorBegan = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                let began = clock.now
                _ = admit(frame.grid32, to: repeated, at: frame.timestamp)
                let elapsed = (clock.now - began).components
                processorMs.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - processorBegan) / 1e6)
                latencies.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15)
            }
        }
        let p95 = try #require(TelemetrySpanMath.nearestRankPercentile(latencies, percentile: 95))
        let p50 = try #require(TelemetrySpanMath.nearestRankPercentile(latencies, percentile: 50))
        let processorP95 = try #require(TelemetrySpanMath.nearestRankPercentile(processorMs, percentile: 95))
        print(String(format: "W13.7 cache noisy %dfps admission p95=%.3fms p50=%.3fms processorP95=%.3fms", fps, p95, p50, processorP95))
        #expect(p95 < 2.0)
        #expect(falseAdmissions == 0)
        #expect(falseSignals == 0)

        // Every noisy frame in the first second is a possible moment for the change. Frame 0 is left
        // out: its noise spike sits on changed cell (4, 4), so the real change there is 65 smaller.
        let quietStart = Array(frames.dropFirst())
        #expect(frames[0].grid32[4 * 32 + 4] > 100)
        func framesUntilAdmitted(changeAt index: Int, by delta: Int) -> Int? {
            let changed = productionCache()
            for frame in quietStart[..<index] { _ = admit(frame.grid32, to: changed, at: frame.timestamp) }
            // Stay inside one frame lifetime so the periodic refresh cannot count as detection.
            for later in index..<(index + fps / 3) {
                let frame = quietStart[later]
                if admit(raisingSparseCells(frame.grid32, by: delta), to: changed, at: frame.timestamp) { return later - index }
            }
            return nil
        }
        for delta in [160, 100] {
            let delays = (1..<fps).map { framesUntilAdmitted(changeAt: $0, by: delta) }
            let missed = delays.count { $0 == nil }
            let immediate = delays.count { $0 == 0 }
            print("W13.7 cache sparse +\(delta) over noise \(fps)fps immediate=\(immediate)/\(delays.count) missed=\(missed) worstDelayFrames=\(delays.compactMap { $0 }.max() ?? -1)")
            #expect(missed == 0)
            if delta == 160 { #expect(immediate == delays.count) }
        }
    }

    /// Many separated changes that are each too small to count alone.
    private func raisingRows(_ grid: [UInt8], by delta: Int = 72) -> [UInt8] {
        var changed = grid
        for row in [4, 12] {
            for col in stride(from: 0, through: 30, by: 2) {
                changed[row * 32 + col] = UInt8(clamping: Int(changed[row * 32 + col]) + delta)
            }
        }
        return changed
    }

    /// Raises only the top-left cell of the first `count` 2x2 tiles. The 16x16 average rounds up,
    /// so it can move further than the native mean does.
    private func raisingTiles(_ grid: [UInt8], first count: Int, by delta: Int) -> [UInt8] {
        var changed = grid
        for tile in 0..<count {
            let cell = (tile / 16) * 64 + (tile % 16) * 2
            changed[cell] = UInt8(clamping: Int(changed[cell]) + delta)
        }
        return changed
    }

    private func legacyAdmits(_ after: [UInt8], after before: [UInt8]) -> Bool {
        let legacy = productionCache()
        func sample(_ grid: [UInt8]) -> [UInt8] { LocalMotionGridExtractor.downsample16x16(from: grid, width: 32, height: 32) }
        _ = legacy.admit(timestamp: 10, sample: sample(before), now: 10)
        return legacy.admit(timestamp: 10.03, sample: sample(after), now: 10.03)
    }

    @Test(arguments: [15, 30, 60], [(180, 10), (28, 74)])
    func changeVisibleOnlyInTheRoundedSampleRetiresThePreviousFrame(fps: Int, tiles: (count: Int, delta: Int)) {
        let before = flatGrid(40)
        let after = raisingTiles(before, first: tiles.count, by: tiles.delta)
        #expect(legacyAdmits(after, after: before))
        expectRetired(before, by: after, step: 1.0 / Double(fps))
    }

    /// The first frame is published or still compressing when `after` arrives.
    private func expectRetired(_ before: [UInt8], by after: [UInt8], step: Double) {
        let published = productionCache()
        #expect(admit(before, to: published, at: 10))
        #expect(published.publish(capturedFrame(before, seq: 1, at: 10)))
        #expect(admit(after, to: published, at: 10 + step))
        #expect(published.latest(now: 10 + step) == nil)
        #expect(published.latestMotionSignal?.motionDetected == true)
        #expect(published.latestMotionSignal?.authorizesWrite == false)
        #expect(published.publish(capturedFrame(after, seq: 2, at: 10 + step)))
        #expect(!admit(after, to: published, at: 10 + 2 * step))
        #expect(admit(before, to: published, at: 10 + 3 * step))

        let delayed = productionCache()
        #expect(admit(before, to: delayed, at: 10))
        #expect(admit(after, to: delayed, at: 10 + step))
        #expect(!delayed.publish(capturedFrame(before, seq: 1, at: 10)))
        #expect(delayed.latest(now: 10 + step) == nil)
        #expect(delayed.publish(capturedFrame(after, seq: 2, at: 10 + step)))
    }

    @Test(arguments: [15, 30, 60])
    func aggregateSparseChangeRetiresThePreviousFrame(fps: Int) {
        let before = flatGrid(40)
        let step = 1.0 / Double(fps)
        expectRetired(before, by: raisingRows(before), step: step)
        // One raised cell in every 2x2 lifts all averages alike, which must not pass for flicker.
        var everywhere = before
        for row in stride(from: 0, to: 32, by: 2) {
            for col in stride(from: 0, to: 32, by: 2) { everywhere[row * 32 + col] += 40 }
        }
        expectRetired(before, by: everywhere, step: step)
        // Real uniform flicker and one-step dither stay suppressed.
        for quiet in [before.map { $0 + 12 }, before.indices.map { UInt8(40 + $0 % 2) }] {
            let cache = productionCache()
            #expect(admit(before, to: cache, at: 10))
            #expect(!admit(quiet, to: cache, at: 10 + step))
        }
    }

    /// Whatever the previous gate admitted on a quiet window must still be admitted.
    @Test func quietWindowNeverLosesAChangeThePreviousGateAdmitted() {
        var rng = DeterministicRNG(seed: 312)
        var compared = 0
        var lost = 0
        func check(_ before: [UInt8], _ after: [UInt8]) {
            guard legacyAdmits(after, after: before) else { return }
            compared += 1
            let cache = productionCache()
            _ = admit(before, to: cache, at: 10)
            if !admit(after, to: cache, at: 10.03) { lost += 1 }
        }
        for _ in 0..<1_500 {
            let before = flatGrid(120)
            var after = before
            let limit = 1 + Int(rng.nextUInt64() % 120)
            for _ in 0..<(4 + Int(rng.nextUInt64() % 400)) {
                let delta = Int(rng.nextUInt64() % UInt64(2 * limit + 1)) - limit
                after[Int(rng.nextUInt64() % 1024)] = UInt8(120 + delta)
            }
            check(before, after)
        }
        // Every tile count and step: this walks along the limit, where rounding decides.
        for count in stride(from: 4, through: 256, by: 4) {
            for delta in 2...82 { check(flatGrid(120), raisingTiles(flatGrid(120), first: count, by: delta)) }
        }
        // The same with a different step in every tile, so most sample cells vary.
        for count in stride(from: 100, through: 256, by: 4) {
            for limit in 8...40 {
                var after = flatGrid(120)
                for tile in 0..<count {
                    after[(tile / 16) * 64 + (tile % 16) * 2] = UInt8(120 + Int(rng.nextUInt64() % UInt64(limit)))
                }
                check(flatGrid(120), after)
            }
        }
        print("W13.7 quiet window: previousGateAdmitted=\(compared) lost=\(lost)")
        #expect(compared > 500)
        #expect(lost == 0)
    }

    @Test func aggregateChangeAfterAStillRetiresIt() {
        let before = flatGrid(40)
        for after in [raisingTiles(before, first: 180, by: 10), raisingTiles(before, first: 28, by: 74)] {
            let cache = productionCache()
            #expect(admit(before, to: cache, at: 10))
            #expect(cache.publishStill(capturedFrame(before, seq: 1, at: 10.01)))
            #expect(admit(after, to: cache, at: 10.04))
            #expect(cache.latest(now: 10.04) == nil)
            #expect(cache.latestMotionSignal?.motionDetected == true)
        }
        // A still is reduced differently from a stream frame. That difference may retire the
        // still, but the window did not move; and a window that went back must retire it too.
        let other = productionCache()
        #expect(admit(before, to: other, at: 10))
        #expect(other.publishStill(capturedFrame(raisingRows(before), seq: 1, at: 10.01)))
        #expect(admit(before, to: other, at: 10.04))
        #expect(other.latest(now: 10.04) == nil)
        #expect(other.latestMotionSignal?.motionDetected == false)
        let cache = productionCache()
        #expect(admit(before, to: cache, at: 10))
        #expect(cache.publishStill(capturedFrame(before, seq: 1, at: 10.01)))
        #expect(!admit(before, to: cache, at: 10.02))
        #expect(admit(raisingRows(before), to: cache, at: 10.04))
        #expect(cache.latest(now: 10.04) == nil)
    }

    @Test(arguments: [15, 30, 60])
    func aggregateSparseChangeIsAdmittedOverNoise(fps: Int) {
        let frames = buildSequence(.noisy, fps: fps)
        var misses = 0
        for index in 1..<fps {
            let cache = productionCache()
            for frame in frames[..<index] { _ = admit(frame.grid32, to: cache, at: frame.timestamp) }
            if !admit(raisingRows(frames[index].grid32), to: cache, at: frames[index].timestamp) { misses += 1 }
        }
        print("W13.7 cache aggregate +72 over noise \(fps)fps misses=\(misses)/\(fps - 1)")
        #expect(misses == 0)
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func directReadHidesMotionThatIsNoLongerCurrentButStillVetoes() async throws {
        var allowed = true
        let stream = try makeStream(authorized: { allowed })
        #expect(stream.latestLocalMotionSignal == nil)
        try await queueSignals(3, fps: 30, on: stream)
        let live = try #require(stream.latestLocalMotionSignal)
        #expect(live.motionDetected && live.normalizedBounds != nil)

        // Nil would read as "nothing against moving", so an unusable reading stays a refusal.
        func expectRefusal(_ signal: LocalMotionSignal?) throws {
            let signal = try #require(signal)
            #expect(signal.kind == .invalidated)
            #expect(!signal.motionDetected && !signal.shouldAdmitFrame && !signal.authorizesWrite)
            #expect(signal.normalizedBounds == nil && signal.motionVector == nil && signal.centroidWindowPt == nil)
            #expect(signal.timestamp == live.timestamp && signal.windowID == live.windowID)
            #expect(signal.captureGeneration == live.captureGeneration && signal.layoutRevision == live.layoutRevision)
        }
        allowed = false
        try expectRefusal(stream.latestLocalMotionSignal)
        allowed = true
        #expect(stream.latestLocalMotionSignal == live)

        try await Task.sleep(for: .seconds(WindowFrameCache.maxAge + 0.1))
        try expectRefusal(stream.latestLocalMotionSignal)

        // A retired source has no reading at all, and its successor starts clean.
        stream.pause()
        #expect(stream.latestLocalMotionSignal == nil)
        try await queueSignals(2, fps: 30, on: stream)
        #expect(stream.latestLocalMotionSignal?.captureGeneration == stream.currentGeneration)
        #expect(stream.latestLocalMotionSignal?.motionDetected == true)
        stream.close()
        #expect(stream.latestLocalMotionSignal == nil)
    }

    @MainActor func makeStream(
        scope fixtureScope: WindowCaptureScope? = nil,
        authorized: @escaping @MainActor () -> Bool = { true },
        permitted: @escaping @MainActor () -> Bool = { true },
        focused: (@MainActor () -> WindowCaptureScope?)? = nil
    ) throws -> WindowFrameStream {
        let fixture = fixtureScope ?? scope
        let target = try #require(DesktopTarget(pid: fixture.pid, bundle: fixture.bundle, window: AXUIElementCreateApplication(fixture.pid)))
        let stream = WindowFrameStream(target: target, authorized: authorized, lostConsent: {}, windows: WindowFacts(
            permitted: permitted,
            focused: { _, _ in focused.map { $0() } ?? fixture },
            listed: { _ in [[
                kCGWindowIsOnscreen as String: true,
                kCGWindowOwnerPID as String: fixture.pid,
                kCGWindowNumber as String: fixture.windowID,
                kCGWindowName as String: "MotionFixture"
            ]] },
            find: { _ in (fixture.windowID, fixture.display) }
        ))
        try #require(stream.pin(fixture) == fixture)
        return stream
    }

    /// Connects a source for the current generation and queues `count` real signals from it.
    @MainActor private func queueSignals(_ count: Int, fps: Int, on stream: WindowFrameStream) async throws {
        let sink = stream.makeOutput(for: scope)
        stream.deliver(from: sink, scope: scope)
        // A second subscriber witnesses delivery to both queues, leaving the test reader untouched.
        var witness = stream.localMotionUpdates().makeAsyncIterator()
        let start = Date().timeIntervalSince1970 - Double(count) / Double(fps)
        for index in 0..<count {
            let pixels = try makeBGRA(rect: (x: 40 + index * 20, y: 40, w: 40, h: 40, luma: 180))
            sink.receive(status: .complete, pixels: pixels, age: 0, now: start + Double(index) / Double(fps),
                         hostTimestamp: LocalWindowObservation.now)
        }
        for _ in 0..<count {
            let signal = await witness.next()
            #expect(signal?.captureGeneration == stream.currentGeneration)
        }
    }

    @MainActor private final class Received {
        var signals: [LocalMotionSignal] = []
    }

    @MainActor private func collect(_ updates: AsyncStream<LocalMotionSignal>, into received: Received) -> Task<Void, Never> {
        Task { @MainActor in
            for await signal in updates { received.signals.append(signal) }
        }
    }

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [15, 30, 60])
    func pauseRevokesQueuedMotionAndANewSourceStillDelivers(fps: Int) async throws {
        let stream = try makeStream()
        defer { stream.close() }
        let updates = stream.localMotionUpdates()
        try await queueSignals(4, fps: fps, on: stream)
        stream.pause()

        // The first three readable signals must all come from the replacement source.
        try await queueSignals(3, fps: fps, on: stream)
        var reader = updates.makeAsyncIterator()
        for _ in 0..<3 {
            let signal = await reader.next()
            #expect(signal?.captureGeneration == stream.currentGeneration)
        }
        stream.close()
        let end = await reader.next()
        #expect(end == nil)
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func closeLayoutChangeConsentLossAndAgeRevokeQueuedMotion() async throws {
        let closed = try makeStream()
        let closedUpdates = closed.localMotionUpdates()
        try await queueSignals(4, fps: 30, on: closed)
        closed.close()
        let afterClose = Received()
        await collect(closedUpdates, into: afterClose).value
        #expect(afterClose.signals.isEmpty)

        let moved = try makeStream()
        let movedUpdates = moved.localMotionUpdates()
        try await queueSignals(4, fps: 30, on: moved)
        let bounds = scope.bounds.offsetBy(dx: 20, dy: 0)
        moved.handleObservedLayoutChange(WindowCaptureScope(
            pid: scope.pid, bundle: scope.bundle, windowID: scope.windowID, bounds: bounds, display: scope.display))
        let afterMove = Received()
        let moveReader = collect(movedUpdates, into: afterMove)
        try await Task.sleep(for: .milliseconds(30))
        #expect(afterMove.signals.isEmpty)
        moved.close()
        await moveReader.value

        var allowed = true
        let revoked = try makeStream(authorized: { allowed })
        let revokedUpdates = revoked.localMotionUpdates()
        try await queueSignals(4, fps: 30, on: revoked)
        allowed = false
        let afterRevoke = Received()
        let revokeReader = collect(revokedUpdates, into: afterRevoke)
        try await Task.sleep(for: .milliseconds(30))
        #expect(afterRevoke.signals.isEmpty)
        revoked.close()
        await revokeReader.value

        // A reader that was away longer than a frame may live gets no old motion.
        let slow = try makeStream()
        let slowUpdates = slow.localMotionUpdates()
        try await queueSignals(1, fps: 30, on: slow)
        try await Task.sleep(for: .seconds(WindowFrameCache.maxAge + 0.1))
        let afterWait = Received()
        let slowReader = collect(slowUpdates, into: afterWait)
        try await Task.sleep(for: .milliseconds(30))
        #expect(afterWait.signals.isEmpty)
        slow.close()
        await slowReader.value
    }

    /// The capture can keep running for a moment after its permission or window is gone.
    @MainActor @Test(.timeLimit(.minutes(1)), arguments: ["permission", "window", "moved"])
    func motionReadsRecheckTheLiveWindowBeforeTheStreamIsInterrupted(lost: String) async throws {
        var changed = false
        let fixture = scope
        let shifted = WindowCaptureScope(
            pid: fixture.pid, bundle: fixture.bundle, windowID: fixture.windowID,
            bounds: fixture.bounds.offsetBy(dx: 40, dy: 0), display: fixture.display)
        let stream = try makeStream(
            permitted: { !(changed && lost == "permission") },
            focused: { changed ? (lost == "window" ? nil : lost == "moved" ? shifted : fixture) : fixture })
        let updates = stream.localMotionUpdates()
        try await queueSignals(4, fps: 30, on: stream)
        let live = try #require(stream.latestLocalMotionSignal)
        #expect(live.motionDetected)

        changed = true
        #expect(stream.isStreaming)
        #expect(!stream.isCurrentLocalMotion(live))
        #expect(stream.latestLocalMotionSignal?.kind == .invalidated)
        #expect(stream.latestLocalMotionSignal?.timestamp == live.timestamp)
        let received = Received()
        let reader = collect(updates, into: received)
        try await Task.sleep(for: .milliseconds(30))
        #expect(received.signals.isEmpty)
        stream.close()
        await reader.value
    }

    /// Frames keep arriving on the capture queue while the main actor is busy.
    @MainActor @Test func busyMainActorKeepsOnlyTheNewestMotion() async throws {
        let stream = try makeStream()
        let sink = stream.makeOutput(for: scope)
        stream.deliver(from: sink, scope: scope)
        // An unlimited subscriber shows everything the source left waiting.
        let (signals, continuation) = AsyncStream.makeStream(of: LocalMotionSignal.self)
        stream.motionContinuations[UUID()] = continuation
        let pixels = try makeBGRA()
        let start = Date().timeIntervalSince1970 - 1
        for index in 0..<100 {
            sink.receive(status: .complete, pixels: pixels, age: 0, now: start + Double(index) / 100,
                         hostTimestamp: LocalWindowObservation.now)
        }
        #expect(sink.cache.motionMetrics.framesProcessed == 100)
        try await Task.sleep(for: .milliseconds(50))
        let delivery = try #require(stream.motionDelivery)
        // An interruption ends delivery by itself, before anything disconnects the stream.
        sink.finish()
        await delivery.value
        stream.close()
        #expect(stream.motionDelivery == nil)
        var delivered: [Double] = []
        for await signal in signals { delivered.append(signal.timestamp) }
        #expect(delivered.count == 8)
        #expect(delivered == delivered.sorted())
        #expect(delivered.last == start + 0.99)
    }

    @Test func decodingRefusesWriteAuthorityAndKeepsInitializerBounds() throws {
        let signal = LocalMotionSignal(
            kind: .moving, motionDetected: true, shouldAdmitFrame: true, windowID: 7,
            captureGeneration: 1, layoutRevision: 0, frameSeq: 3, timestamp: 10,
            normalizedBounds: CGRect(x: 0, y: 0, width: 0.5, height: 0.5),
            motionVector: LocalMotionVector(
                dxGrid: 1, dyGrid: 0, dxNormalized: 0.1, dyNormalized: 0, dxPt: 3, dyPt: 0,
                velocityPtPerSecX: 90, velocityPtPerSecY: 0, confidence: 0.5),
            confidence: 0.5
        )
        let data = try JSONEncoder().encode(signal)
        #expect(try JSONDecoder().decode(LocalMotionSignal.self, from: data) == signal)
        let valid = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        var forged = valid
        forged["authorizes_write"] = true
        let forgedData = try JSONSerialization.data(withJSONObject: forged)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(LocalMotionSignal.self, from: forgedData) }

        var outOfRange = valid
        outOfRange["confidence"] = 9
        outOfRange["processing_latency_ms"] = -4
        var vector = try #require(valid["motion_vector"] as? [String: Any])
        vector["confidence"] = 9
        outOfRange["motion_vector"] = vector
        let bounded = try JSONDecoder().decode(
            LocalMotionSignal.self, from: JSONSerialization.data(withJSONObject: outOfRange))
        #expect(bounded.confidence == 1)
        #expect(bounded.processingLatencyMs == 0)
        #expect(bounded.motionVector?.confidence == 1)
    }
}
