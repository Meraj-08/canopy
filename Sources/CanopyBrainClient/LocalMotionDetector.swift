import CoreGraphics
import CoreVideo
import Foundation

/// Read-only classification emitted by on-device `LocalMotionDetector`.
///
/// Algorithmic references (public documentation & licenses; original Swift implementation, zero copied code):
/// - OpenCV Frame Differencing & Background Subtraction (`cv::absdiff`, `cv::accumulateWeighted`,
///   `cv::BackgroundSubtractorMOG2`): https://docs.opencv.org/4.x/d1/dc5/tutorial_background_subtraction.html
///   (Apache License 2.0 since OpenCV 4.5.0; previously 3-clause BSD).
/// - OpenCV Optical Flow (`cv::calcOpticalFlowPyrLK`, `cv::calcOpticalFlowFarneback`):
///   https://docs.opencv.org/4.x/d4/dee/tutorial_optical_flow.html (Apache License 2.0;
///   Lucas & Kanade 1981, Bouguet 2001, Farnebäck 2003).
/// - Robust spatial noise floor via 2x2 Haar diagonal-detail MAD estimator (Donoho & Johnstone 1994).
/// - FFmpeg `mpdecimate` dual-threshold block-SAD deduplication (algorithmic reference only):
///   https://ffmpeg.org/ffmpeg-filters.html#mpdecimate (`libavfilter/vf_mpdecimate.c` is GPLv2+;
///   core FFmpeg is LGPLv2.1+).
public enum LocalMotionKind: String, Codable, Sendable, Equatable {
    case baseline
    case staticScene = "static_scene"
    case subtleChange = "subtle_change"
    case moving
    case largeSceneChange = "large_scene_change"
    case invalidated
}

/// Estimated 2D displacement and velocity from active-ROI coarse block SAD + Lucas-Kanade refinement.
/// Purely local advisory geometry; never retargets input or authorizes dispatch.
public struct LocalMotionVector: Codable, Sendable, Equatable {
    public let dxGrid: Double
    public let dyGrid: Double
    public let dxNormalized: Double
    public let dyNormalized: Double
    public let dxPt: Double
    public let dyPt: Double
    public let velocityPtPerSecX: Double
    public let velocityPtPerSecY: Double
    public let confidence: Double

    enum CodingKeys: String, CodingKey {
        case dxGrid = "dx_grid"
        case dyGrid = "dy_grid"
        case dxNormalized = "dx_normalized"
        case dyNormalized = "dy_normalized"
        case dxPt = "dx_pt"
        case dyPt = "dy_pt"
        case velocityPtPerSecX = "velocity_pt_per_sec_x"
        case velocityPtPerSecY = "velocity_pt_per_sec_y"
        case confidence
    }

    public init(
        dxGrid: Double,
        dyGrid: Double,
        dxNormalized: Double,
        dyNormalized: Double,
        dxPt: Double,
        dyPt: Double,
        velocityPtPerSecX: Double,
        velocityPtPerSecY: Double,
        confidence: Double
    ) {
        self.dxGrid = dxGrid
        self.dyGrid = dyGrid
        self.dxNormalized = dxNormalized
        self.dyNormalized = dyNormalized
        self.dxPt = dxPt
        self.dyPt = dyPt
        self.velocityPtPerSecX = velocityPtPerSecX
        self.velocityPtPerSecY = velocityPtPerSecY
        self.confidence = min(1.0, max(0.0, confidence.isFinite ? confidence : 0.0))
    }

    /// Decodes through the initializer so its bounds also hold for received values.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            dxGrid: try values.decode(Double.self, forKey: .dxGrid),
            dyGrid: try values.decode(Double.self, forKey: .dyGrid),
            dxNormalized: try values.decode(Double.self, forKey: .dxNormalized),
            dyNormalized: try values.decode(Double.self, forKey: .dyNormalized),
            dxPt: try values.decode(Double.self, forKey: .dxPt),
            dyPt: try values.decode(Double.self, forKey: .dyPt),
            velocityPtPerSecX: try values.decode(Double.self, forKey: .velocityPtPerSecX),
            velocityPtPerSecY: try values.decode(Double.self, forKey: .velocityPtPerSecY),
            confidence: try values.decode(Double.self, forKey: .confidence)
        )
    }

    public var speedPtPerSec: Double {
        hypot(velocityPtPerSecX, velocityPtPerSecY)
    }

    public var displacementCells: Double {
        hypot(dxGrid, dyGrid)
    }
}

/// Privacy-safe, ID-and-geometry-only local motion signal emitted at the authorized frame source.
///
/// Invariants:
/// - Carries zero raw pixels, zero JPEG bytes, and zero AX text/labels.
/// - Never triggers external frame transfer or network traffic.
/// - `authorizesWrite` is unconditionally `false`; downstream consumers (including W13.4
///   steering/reacquisition) may use this signal only as a local invalidation or re-read hint.
public struct LocalMotionSignal: Codable, Sendable, Equatable {
    public let kind: LocalMotionKind
    public let motionDetected: Bool
    public let shouldAdmitFrame: Bool
    public let authorizesWrite: Bool
    public let windowID: UInt32
    public let captureGeneration: UInt64
    public let layoutRevision: UInt64
    public let frameSeq: UInt32?
    public let timestamp: Double
    public let deltaTimeSeconds: Double
    public let activeCellCount: Int
    public let activeFraction: Double
    public let peakBlockDelta: Double
    public let estimatedNoiseSigma: Double
    public let globalFlickerOffset: Double
    public let normalizedBounds: CGRect?
    public let windowPointBounds: CGRect?
    public let centroidNormalized: CGPoint?
    public let centroidWindowPt: CGPoint?
    public let motionVector: LocalMotionVector?
    public let confidence: Double
    public let processingLatencyMs: Double

    enum CodingKeys: String, CodingKey {
        case kind
        case motionDetected = "motion_detected"
        case shouldAdmitFrame = "should_admit_frame"
        case authorizesWrite = "authorizes_write"
        case windowID = "window_id"
        case captureGeneration = "capture_generation"
        case layoutRevision = "layout_revision"
        case frameSeq = "frame_seq"
        case timestamp
        case deltaTimeSeconds = "delta_time_seconds"
        case activeCellCount = "active_cell_count"
        case activeFraction = "active_fraction"
        case peakBlockDelta = "peak_block_delta"
        case estimatedNoiseSigma = "estimated_noise_sigma"
        case globalFlickerOffset = "global_flicker_offset"
        case normalizedBounds = "normalized_bounds"
        case windowPointBounds = "window_point_bounds"
        case centroidNormalized = "centroid_normalized"
        case centroidWindowPt = "centroid_window_pt"
        case motionVector = "motion_vector"
        case confidence
        case processingLatencyMs = "processing_latency_ms"
    }

    public init(
        kind: LocalMotionKind,
        motionDetected: Bool,
        shouldAdmitFrame: Bool,
        windowID: UInt32,
        captureGeneration: UInt64,
        layoutRevision: UInt64,
        frameSeq: UInt32? = nil,
        timestamp: Double,
        deltaTimeSeconds: Double = 0,
        activeCellCount: Int = 0,
        activeFraction: Double = 0,
        peakBlockDelta: Double = 0,
        estimatedNoiseSigma: Double = 0,
        globalFlickerOffset: Double = 0,
        normalizedBounds: CGRect? = nil,
        windowPointBounds: CGRect? = nil,
        centroidNormalized: CGPoint? = nil,
        centroidWindowPt: CGPoint? = nil,
        motionVector: LocalMotionVector? = nil,
        confidence: Double = 0,
        processingLatencyMs: Double = 0
    ) {
        self.kind = kind
        self.motionDetected = motionDetected
        self.shouldAdmitFrame = shouldAdmitFrame
        self.authorizesWrite = false
        self.windowID = windowID
        self.captureGeneration = captureGeneration
        self.layoutRevision = layoutRevision
        self.frameSeq = frameSeq
        self.timestamp = timestamp
        self.deltaTimeSeconds = deltaTimeSeconds
        self.activeCellCount = activeCellCount
        self.activeFraction = activeFraction
        self.peakBlockDelta = peakBlockDelta
        self.estimatedNoiseSigma = estimatedNoiseSigma
        self.globalFlickerOffset = globalFlickerOffset
        self.normalizedBounds = normalizedBounds
        self.windowPointBounds = windowPointBounds
        self.centroidNormalized = centroidNormalized
        self.centroidWindowPt = centroidWindowPt
        self.motionVector = motionVector
        self.confidence = min(1.0, max(0.0, confidence.isFinite ? confidence : 0.0))
        self.processingLatencyMs = processingLatencyMs.isFinite ? max(0, processingLatencyMs) : 0
    }

    /// Refuses a value claiming write authority, and decodes the rest through the initializer
    /// so `authorizesWrite` cannot be anything but `false`.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard try !values.decode(Bool.self, forKey: .authorizesWrite) else {
            throw DecodingError.dataCorruptedError(
                forKey: .authorizesWrite, in: values,
                debugDescription: "A local motion signal never authorizes a write")
        }
        self.init(
            kind: try values.decode(LocalMotionKind.self, forKey: .kind),
            motionDetected: try values.decode(Bool.self, forKey: .motionDetected),
            shouldAdmitFrame: try values.decode(Bool.self, forKey: .shouldAdmitFrame),
            windowID: try values.decode(UInt32.self, forKey: .windowID),
            captureGeneration: try values.decode(UInt64.self, forKey: .captureGeneration),
            layoutRevision: try values.decode(UInt64.self, forKey: .layoutRevision),
            frameSeq: try values.decodeIfPresent(UInt32.self, forKey: .frameSeq),
            timestamp: try values.decode(Double.self, forKey: .timestamp),
            deltaTimeSeconds: try values.decode(Double.self, forKey: .deltaTimeSeconds),
            activeCellCount: try values.decode(Int.self, forKey: .activeCellCount),
            activeFraction: try values.decode(Double.self, forKey: .activeFraction),
            peakBlockDelta: try values.decode(Double.self, forKey: .peakBlockDelta),
            estimatedNoiseSigma: try values.decode(Double.self, forKey: .estimatedNoiseSigma),
            globalFlickerOffset: try values.decode(Double.self, forKey: .globalFlickerOffset),
            normalizedBounds: try values.decodeIfPresent(CGRect.self, forKey: .normalizedBounds),
            windowPointBounds: try values.decodeIfPresent(CGRect.self, forKey: .windowPointBounds),
            centroidNormalized: try values.decodeIfPresent(CGPoint.self, forKey: .centroidNormalized),
            centroidWindowPt: try values.decodeIfPresent(CGPoint.self, forKey: .centroidWindowPt),
            motionVector: try values.decodeIfPresent(LocalMotionVector.self, forKey: .motionVector),
            confidence: try values.decode(Double.self, forKey: .confidence),
            processingLatencyMs: try values.decode(Double.self, forKey: .processingLatencyMs)
        )
    }

    /// The same source and moment with the reading withdrawn. It says nothing about motion,
    /// but still counts against anything that needs a current one.
    func withdrawn() -> LocalMotionSignal {
        LocalMotionSignal(
            kind: .invalidated,
            motionDetected: false,
            shouldAdmitFrame: false,
            windowID: windowID,
            captureGeneration: captureGeneration,
            layoutRevision: layoutRevision,
            frameSeq: frameSeq,
            timestamp: timestamp
        )
    }

    /// The same reading, reported as a change the detector alone took for noise.
    /// There is no single region or direction to report.
    func reportingMaterialChange(cells: Int, fraction: Double) -> LocalMotionSignal {
        LocalMotionSignal(
            kind: .subtleChange,
            motionDetected: true,
            shouldAdmitFrame: true,
            windowID: windowID,
            captureGeneration: captureGeneration,
            layoutRevision: layoutRevision,
            frameSeq: frameSeq,
            timestamp: timestamp,
            deltaTimeSeconds: deltaTimeSeconds,
            activeCellCount: cells,
            activeFraction: fraction,
            peakBlockDelta: peakBlockDelta,
            estimatedNoiseSigma: estimatedNoiseSigma,
            globalFlickerOffset: globalFlickerOffset,
            processingLatencyMs: processingLatencyMs
        )
    }
}

/// Configuration for `LocalMotionDetector`. Time constants are in physical seconds so
/// detection and background adaptation behave consistently across 15, 30, and 60 FPS.
public struct LocalMotionConfig: Codable, Sendable, Equatable {
    public let gridWidth: Int
    public let gridHeight: Int
    public let subtleBlockThreshold: Double
    public let minActiveCellDelta: Double
    public let minBlockSupportCells: Int
    public let noiseBlockSigmaMultiplier: Double
    public let noiseCellSigmaMultiplier: Double
    public let maxGlobalFlickerLuma: Double
    public let backgroundTimeConstantSeconds: Double
    public let noiseTimeConstantSeconds: Double
    public let largeSceneChangeFraction: Double
    public let flowSearchRadiusCells: Int
    public let minFlowDisplacementCells: Double

    public init(
        gridWidth: Int = 32,
        gridHeight: Int = 32,
        subtleBlockThreshold: Double = 6.0,
        minActiveCellDelta: Double = 4.5,
        minBlockSupportCells: Int = 2,
        noiseBlockSigmaMultiplier: Double = 4.8,
        noiseCellSigmaMultiplier: Double = 2.1,
        maxGlobalFlickerLuma: Double = 14.0,
        backgroundTimeConstantSeconds: Double = 1.2,
        noiseTimeConstantSeconds: Double = 0.5,
        largeSceneChangeFraction: Double = 0.30,
        flowSearchRadiusCells: Int = 3,
        minFlowDisplacementCells: Double = 0.05
    ) {
        self.gridWidth = max(4, min(64, gridWidth))
        self.gridHeight = max(4, min(64, gridHeight))
        self.subtleBlockThreshold = max(2.0, min(64.0, subtleBlockThreshold.isFinite ? subtleBlockThreshold : 6.0))
        self.minActiveCellDelta = max(1.5, min(64.0, minActiveCellDelta.isFinite ? minActiveCellDelta : 4.5))
        self.minBlockSupportCells = max(2, min(4, minBlockSupportCells))
        self.noiseBlockSigmaMultiplier = max(2.5, min(8.0, noiseBlockSigmaMultiplier.isFinite ? noiseBlockSigmaMultiplier : 4.8))
        self.noiseCellSigmaMultiplier = max(1.2, min(5.0, noiseCellSigmaMultiplier.isFinite ? noiseCellSigmaMultiplier : 2.1))
        self.maxGlobalFlickerLuma = max(0.0, min(32.0, maxGlobalFlickerLuma.isFinite ? maxGlobalFlickerLuma : 14.0))
        self.backgroundTimeConstantSeconds = max(0.1, min(10.0, backgroundTimeConstantSeconds.isFinite ? backgroundTimeConstantSeconds : 1.2))
        self.noiseTimeConstantSeconds = max(0.05, min(5.0, noiseTimeConstantSeconds.isFinite ? noiseTimeConstantSeconds : 0.5))
        self.largeSceneChangeFraction = max(0.1, min(0.95, largeSceneChangeFraction.isFinite ? largeSceneChangeFraction : 0.30))
        self.flowSearchRadiusCells = max(1, min(6, flowSearchRadiusCells))
        self.minFlowDisplacementCells = max(0.02, min(3.0, minFlowDisplacementCells.isFinite ? minFlowDisplacementCells : 0.05))
    }
}

/// Counters for local on-device motion detection telemetry.
public struct LocalMotionMetrics: Codable, Sendable, Equatable {
    public let framesProcessed: Int
    public let staticFrames: Int
    public let subtleChanges: Int
    public let movingFrames: Int
    public let largeSceneChanges: Int
    public let noiseSuppressedFrames: Int
    public let invalidDrops: Int
    public let lastNoiseSigma: Double
    public let hasRetainedFrameBytes: Bool

    public init(
        framesProcessed: Int = 0,
        staticFrames: Int = 0,
        subtleChanges: Int = 0,
        movingFrames: Int = 0,
        largeSceneChanges: Int = 0,
        noiseSuppressedFrames: Int = 0,
        invalidDrops: Int = 0,
        lastNoiseSigma: Double = 0,
        hasRetainedFrameBytes: Bool = false
    ) {
        self.framesProcessed = framesProcessed
        self.staticFrames = staticFrames
        self.subtleChanges = subtleChanges
        self.movingFrames = movingFrames
        self.largeSceneChanges = largeSceneChanges
        self.noiseSuppressedFrames = noiseSuppressedFrames
        self.invalidDrops = invalidDrops
        self.lastNoiseSigma = lastNoiseSigma
        self.hasRetainedFrameBytes = hasRetainedFrameBytes
    }
}

/// Paired higher-resolution local motion luma grid (default 32x32) and legacy-compatible 16x16 luma sample.
public struct LocalMotionGridPair: Sendable, Equatable {
    public let gridWidth: Int
    public let gridHeight: Int
    public let motionLuma: [UInt8]
    public let sample16x16: [UInt8]

    public init(gridWidth: Int, gridHeight: Int, motionLuma: [UInt8], sample16x16: [UInt8]) {
        self.gridWidth = gridWidth
        self.gridHeight = gridHeight
        self.motionLuma = motionLuma
        self.sample16x16 = sample16x16
    }
}

/// Zero-CoreGraphics direct `CVPixelBuffer` (32BGRA) luma grid extractor with `CGImage` fallback.
/// Avoids VideoToolbox/CGImage allocation for dropped static or noisy frames at 15/30/60 FPS.
public enum LocalMotionGridExtractor {
    /// Extracts a `width x height` luma grid and a 16x16 sample directly from a `32BGRA` `CVPixelBuffer`.
    /// Returns `nil` for unsupported pixel formats so callers can fall back to `CGImage` extraction.
    public static func extract(
        from pixelBuffer: CVPixelBuffer,
        width: Int = 32,
        height: Int = 32
    ) -> LocalMotionGridPair? {
        guard width >= 4, height >= 4 else { return nil }
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return nil
        }
        let pxWidth = CVPixelBufferGetWidth(pixelBuffer)
        let pxHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard pxWidth > 0, pxHeight > 0 else { return nil }

        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard bytesPerRow >= pxWidth * 4 else { return nil }
        let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)

        var grid = [UInt8](repeating: 0, count: width * height)
        // Bounded O(1) 2x2 sub-sampling per cell (4,096 taps for 32x32 = 64x64 effective grid)
        // keeps direct BGRA extraction sub-millisecond across any Retina window dimension.
        let tapsPerAxis = 2

        // Every sampled column is the same in each row, so work the columns out once.
        var columnOffsets = [Int](repeating: 0, count: width * tapsPerAxis)
        var columnTaps = [Int](repeating: 0, count: width)
        for col in 0..<width {
            let x0 = (col * pxWidth) / width
            let x1 = max(x0 + 1, ((col + 1) * pxWidth) / width)
            let cellW = x1 - x0
            let xSamples = min(cellW, tapsPerAxis)
            columnTaps[col] = xSamples
            for sx in 0..<xSamples {
                let px = x0 + ((sx * cellW) + (cellW / (2 * xSamples))) / xSamples
                columnOffsets[col * tapsPerAxis + sx] = min(pxWidth - 1, max(0, px)) * 4
            }
        }
        grid.withUnsafeMutableBufferPointer { dstBuffer in
            columnOffsets.withUnsafeBufferPointer { offsetBuffer in
                columnTaps.withUnsafeBufferPointer { tapBuffer in
                    guard let dst = dstBuffer.baseAddress, let offsets = offsetBuffer.baseAddress,
                          let taps = tapBuffer.baseAddress else { return }
                    var row = 0
                    while row < height {
                        let y0 = (row * pxHeight) / height
                        let y1 = max(y0 + 1, ((row + 1) * pxHeight) / height)
                        let cellH = y1 - y0
                        let ySamples = min(cellH, tapsPerAxis)
                        let firstY = min(pxHeight - 1, max(0, y0 + (cellH / (2 * ySamples)) / ySamples))
                        let lastY = min(pxHeight - 1, max(0, y0 + (((ySamples - 1) * cellH) + (cellH / (2 * ySamples))) / ySamples))
                        let rowOut = row &* width
                        var col = 0
                        while col < width {
                            let xSamples = taps[col]
                            let count = ySamples &* xSamples
                            var sum = 0
                            var sy = 0
                            while sy < ySamples {
                                let line = bytes + (sy == 0 ? firstY : lastY) &* bytesPerRow
                                var sx = 0
                                while sx < xSamples {
                                    let pixel = line + offsets[col &* tapsPerAxis &+ sx]
                                    // 32BGRA layout -> BT.601 integer luma: (77*R + 150*G + 29*B + 128) >> 8
                                    let b = Int(pixel[0])
                                    let g = Int(pixel[1])
                                    let r = Int(pixel[2])
                                    sum &+= (77 &* r &+ 150 &* g &+ 29 &* b &+ 128) >> 8
                                    sx &+= 1
                                }
                                sy &+= 1
                            }
                            // An average of values up to 255 always fits.
                            dst[rowOut &+ col] = UInt8(truncatingIfNeeded: (sum &+ (count >> 1)) / count)
                            col &+= 1
                        }
                        row &+= 1
                    }
                }
            }
        }

        let sample16 = downsample16x16(from: grid, width: width, height: height)
        return LocalMotionGridPair(gridWidth: width, gridHeight: height, motionLuma: grid, sample16x16: sample16)
    }

    /// Fallback extractor from `CGImage` using a compact grayscale `CGContext`.
    public static func extract(
        from image: CGImage,
        width: Int = 32,
        height: Int = 32
    ) -> LocalMotionGridPair {
        let w = max(4, width)
        let h = max(4, height)
        var grid = [UInt8](repeating: 0, count: w * h)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        grid.withUnsafeMutableBytes { ptr in
            if let ctx = CGContext(
                data: ptr.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) {
                ctx.interpolationQuality = .low
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        let sample16 = downsample16x16(from: grid, width: w, height: h)
        return LocalMotionGridPair(gridWidth: w, gridHeight: h, motionLuma: grid, sample16x16: sample16)
    }

    /// Downsamples any `width x height` luma grid into the canonical 16x16 (256-byte) sample.
    public static func downsample16x16(from grid: [UInt8], width: Int, height: Int) -> [UInt8] {
        guard width > 0, height > 0, grid.count == width * height else {
            return [UInt8](repeating: 0, count: 256)
        }
        if width == 16 && height == 16 {
            return grid
        }
        var out = [UInt8](repeating: 0, count: 256)
        if width == 32 && height == 32 {
            // Fast 2x2 box average for the standard 32x32 -> 16x16 path.
            grid.withUnsafeBufferPointer { gridBuffer in
                out.withUnsafeMutableBufferPointer { outBuffer in
                    guard let source = gridBuffer.baseAddress, let target = outBuffer.baseAddress else { return }
                    var cell = 0
                    while cell < 256 {
                        let corner = source + ((cell >> 4) &* 64 &+ (cell & 15) &* 2)
                        let sum = Int(corner[0]) &+ Int(corner[1]) &+ Int(corner[32]) &+ Int(corner[33])
                        target[cell] = UInt8(truncatingIfNeeded: (sum &+ 2) >> 2)
                        cell &+= 1
                    }
                }
            }
            return out
        }
        for r in 0..<16 {
            let y0 = (r * height) / 16
            let y1 = max(y0 + 1, ((r + 1) * height) / 16)
            for c in 0..<16 {
                let x0 = (c * width) / 16
                let x1 = max(x0 + 1, ((c + 1) * width) / 16)
                var sum = 0
                var count = 0
                for y in y0..<y1 {
                    let rowOff = y * width
                    for x in x0..<x1 {
                        sum += Int(grid[rowOff + x])
                        count += 1
                    }
                }
                out[r * 16 + c] = count > 0 ? UInt8((sum + (count >> 1)) / count) : 0
            }
        }
        return out
    }
}

/// Low-latency, purely on-device local motion detector bound to one authorized capture scope.
///
/// Combines:
/// 1. Byte-equal fast path for static scenes.
/// 2. Bounded global illumination/flicker DC-offset compensation.
/// 3. Spatial 2x2 Haar HH wavelet MAD noise estimator (instant frame-level noise floor without
///    suppressing full-window motion) + FPS-normalized per-cell adaptive background & MAD EMA.
/// 4. Signed 2x2 coherent neighborhood pooling (amplifies subtle localized UI changes while
///    rejecting isolated single-cell spikes and random sensor/dither noise).
/// 5. Active-ROI coarse block-matching SAD + sub-cell Lucas-Kanade 2x2 structure-tensor optical flow
///    refinement (runs only when motion is active).
public struct LocalMotionDetector: Sendable {
    public let config: LocalMotionConfig
    public let privacyFilter: CapturePrivacyFilter

    public private(set) var boundScope: WindowCaptureScope?
    public private(set) var captureGeneration: UInt64 = 0
    public private(set) var layoutRevision: UInt64 = 0
    public private(set) var isStopped: Bool = false

    private var gridWidth: Int
    private var gridHeight: Int
    private var background: [Float] = []
    private var noiseMAD: [Float] = []
    private var previousLuma: [UInt8] = []
    private var lastTimestamp: Double = -.infinity
    private var lastFrameSeq: UInt32?
    private var lastNoiseSigma: Double = 0
    private var lastSignOscillation: [Int8] = []
    private var oscillationStreak: [UInt8] = []

    // Scratch buffers reused across frames to avoid per-frame heap allocations at 60 FPS.
    private var frameDiffScratch: [Float] = []
    private var bgDiffScratch: [Float] = []
    private var activeMaskScratch: [UInt8] = []
    private var activeBlockScratch: [UInt8] = []
    private var haarHistogram = [Int](repeating: 0, count: 256)
    private var absDiffHistogram = [Int](repeating: 0, count: 256)

    private var framesProcessedCount = 0
    private var staticFramesCount = 0
    private var subtleChangesCount = 0
    private var movingFramesCount = 0
    private var largeSceneChangesCount = 0
    private var noiseSuppressedFramesCount = 0
    private var invalidDropsCount = 0

    public init(
        config: LocalMotionConfig = LocalMotionConfig(),
        privacyFilter: CapturePrivacyFilter = CapturePrivacyFilter()
    ) {
        self.config = config
        self.privacyFilter = privacyFilter
        self.gridWidth = config.gridWidth
        self.gridHeight = config.gridHeight
    }

    public var metrics: LocalMotionMetrics {
        LocalMotionMetrics(
            framesProcessed: framesProcessedCount,
            staticFrames: staticFramesCount,
            subtleChanges: subtleChangesCount,
            movingFrames: movingFramesCount,
            largeSceneChanges: largeSceneChangesCount,
            noiseSuppressedFrames: noiseSuppressedFramesCount,
            invalidDrops: invalidDropsCount,
            lastNoiseSigma: lastNoiseSigma,
            hasRetainedFrameBytes: hasRetainedFrameBytes
        )
    }

    public var hasRetainedFrameBytes: Bool {
        !background.isEmpty || !previousLuma.isEmpty || !noiseMAD.isEmpty
    }

    /// Binds this detector to an authorized single-window scope and stream generation.
    /// Does not mint or increment generation/layoutRevision; wipes any prior frame buffers.
    public mutating func bind(
        scope: WindowCaptureScope,
        captureGeneration: UInt64,
        layoutRevision: UInt64
    ) {
        wipeBuffers()
        guard scope.pid > 0, scope.windowID != 0,
              !scope.bounds.isEmpty, !scope.bounds.isNull, !scope.bounds.isInfinite,
              privacyFilter.allowsWindow(bundleID: scope.bundle) else {
            self.boundScope = nil
            self.isStopped = true
            return
        }
        self.boundScope = scope
        self.captureGeneration = captureGeneration
        self.layoutRevision = layoutRevision
        self.isStopped = false
    }

    /// Clears all retained frame/background state immediately (zero-filling buffers).
    public mutating func reset() {
        wipeBuffers()
        lastTimestamp = -.infinity
        lastFrameSeq = nil
        lastNoiseSigma = 0
    }

    /// Permanently stops this detector instance for the retired stream and wipes all pixel state.
    public mutating func stop() {
        isStopped = true
        boundScope = nil
        wipeBuffers()
        lastTimestamp = -.infinity
        lastFrameSeq = nil
        lastNoiseSigma = 0
    }

    /// Processes a raw `CVPixelBuffer` directly on-device, returning both the read-only motion signal
    /// and the extracted grids (32x32 motion + 16x16 legacy sample).
    public mutating func process(
        pixelBuffer: CVPixelBuffer,
        timestamp: Double,
        frameSeq: UInt32? = nil,
        scope: WindowCaptureScope,
        captureGeneration: UInt64,
        layoutRevision: UInt64
    ) -> (signal: LocalMotionSignal, grids: LocalMotionGridPair)? {
        guard let grids = LocalMotionGridExtractor.extract(
            from: pixelBuffer,
            width: config.gridWidth,
            height: config.gridHeight
        ) else {
            return nil
        }
        let signal = process(
            luma: grids.motionLuma,
            gridWidth: grids.gridWidth,
            gridHeight: grids.gridHeight,
            timestamp: timestamp,
            frameSeq: frameSeq,
            scope: scope,
            captureGeneration: captureGeneration,
            layoutRevision: layoutRevision
        )
        return (signal, grids)
    }

    /// Evaluates one downsampled luma grid strictly within the bound authorized scope.
    public mutating func process(
        luma: [UInt8],
        gridWidth: Int? = nil,
        gridHeight: Int? = nil,
        timestamp: Double,
        frameSeq: UInt32? = nil,
        scope: WindowCaptureScope,
        captureGeneration: UInt64,
        layoutRevision: UInt64
    ) -> LocalMotionSignal {
        let clock = ContinuousClock()
        let startInstant = clock.now

        func elapsedMs() -> Double {
            let elapsed = clock.now - startInstant
            return Double(elapsed.components.seconds) * 1_000.0
                + Double(elapsed.components.attoseconds) / 1e15
        }

        func invalidSignal() -> LocalMotionSignal {
            invalidDropsCount += 1
            return LocalMotionSignal(
                kind: .invalidated,
                motionDetected: false,
                shouldAdmitFrame: false,
                windowID: scope.windowID,
                captureGeneration: captureGeneration,
                layoutRevision: layoutRevision,
                frameSeq: frameSeq,
                timestamp: timestamp.isFinite ? timestamp : 0,
                processingLatencyMs: elapsedMs()
            )
        }

        // Fail-closed authorization, scope, generation, and temporal monotonicity checks.
        let w = gridWidth ?? config.gridWidth
        let h = gridHeight ?? config.gridHeight
        let count = w * h
        guard !isStopped,
              w >= 4, h >= 4, count > 0, luma.count == count,
              timestamp.isFinite,
              scope.pid > 0, scope.windowID != 0,
              !scope.bounds.isEmpty, !scope.bounds.isNull, !scope.bounds.isInfinite,
              privacyFilter.allowsWindow(bundleID: scope.bundle) else {
            return invalidSignal()
        }
        if let boundScope {
            guard boundScope == scope,
                  captureGeneration == self.captureGeneration,
                  layoutRevision == self.layoutRevision else {
                return invalidSignal()
            }
        } else {
            self.boundScope = scope
            self.captureGeneration = captureGeneration
            self.layoutRevision = layoutRevision
        }
        if lastTimestamp.isFinite {
            guard timestamp >= lastTimestamp else { return invalidSignal() }
            if timestamp == lastTimestamp {
                guard let frameSeq, frameSeq != 0, let prevSeq = lastFrameSeq else {
                    return invalidSignal()
                }
                let distance = frameSeq >= prevSeq ? frameSeq - prevSeq : (UInt32.max - prevSeq) + frameSeq
                guard distance > 0 && distance <= UInt32.max / 2 else { return invalidSignal() }
            }
        }

        framesProcessedCount += 1

        // Stage 0: First frame or grid geometry change establishes the baseline.
        if previousLuma.count != count || self.gridWidth != w || self.gridHeight != h {
            self.gridWidth = w
            self.gridHeight = h
            background = luma.map { Float($0) }
            noiseMAD = [Float](repeating: 0.5, count: count)
            previousLuma = luma
            lastSignOscillation = [Int8](repeating: 0, count: count)
            oscillationStreak = [UInt8](repeating: 0, count: count)
            ensureScratchCapacity(count: count, blockCount: (w - 1) * (h - 1))
            lastTimestamp = timestamp
            lastFrameSeq = frameSeq
            lastNoiseSigma = 0
            return LocalMotionSignal(
                kind: .baseline,
                motionDetected: false,
                shouldAdmitFrame: true,
                windowID: scope.windowID,
                captureGeneration: captureGeneration,
                layoutRevision: layoutRevision,
                frameSeq: frameSeq,
                timestamp: timestamp,
                deltaTimeSeconds: 0,
                confidence: 1.0,
                processingLatencyMs: elapsedMs()
            )
        }

        let rawDt = timestamp - lastTimestamp
        let dt = max(1.0 / 240.0, min(0.5, rawDt > 0 ? rawDt : (1.0 / 60.0)))
        lastTimestamp = timestamp
        lastFrameSeq = frameSeq

        // Stage 1: Fast-path exact equality check for static frames.
        if luma == previousLuma {
            // Gently decay per-cell noise floor toward zero while genuinely static.
            let noiseAlpha = Float(1.0 - exp(-dt / config.noiseTimeConstantSeconds))
            let decay = 1.0 - noiseAlpha
            var maxBgResidual: Float = 0
            for i in 0..<count {
                noiseMAD[i] *= decay
                oscillationStreak[i] = 0
                let r = abs(Float(luma[i]) - background[i])
                if r > maxBgResidual { maxBgResidual = r }
            }
            // Converge any tiny residual background lag once frame-to-frame is identical.
            if maxBgResidual > 0.25 && maxBgResidual < Float(config.subtleBlockThreshold) {
                let bgAlpha = Float(1.0 - exp(-dt / config.backgroundTimeConstantSeconds))
                for i in 0..<count {
                    background[i] += bgAlpha * (Float(luma[i]) - background[i])
                }
            }
            lastNoiseSigma *= Double(decay)
            staticFramesCount += 1
            return LocalMotionSignal(
                kind: .staticScene,
                motionDetected: false,
                shouldAdmitFrame: false,
                windowID: scope.windowID,
                captureGeneration: captureGeneration,
                layoutRevision: layoutRevision,
                frameSeq: frameSeq,
                timestamp: timestamp,
                deltaTimeSeconds: dt,
                estimatedNoiseSigma: lastNoiseSigma,
                processingLatencyMs: elapsedMs()
            )
        }

        ensureScratchCapacity(count: count, blockCount: (w - 1) * (h - 1))

        // Stage 2: Signed frame-to-frame and background residuals.
        var sumFrameDiff: Float = 0
        var sumBgDiff: Float = 0
        luma.withUnsafeBufferPointer { curPtr in
            previousLuma.withUnsafeBufferPointer { prevPtr in
                background.withUnsafeBufferPointer { bgPtr in
                    frameDiffScratch.withUnsafeMutableBufferPointer { fdPtr in
                        bgDiffScratch.withUnsafeMutableBufferPointer { bdPtr in
                            guard let curPtr = curPtr.baseAddress, let prevPtr = prevPtr.baseAddress,
                                  let bgPtr = bgPtr.baseAddress, let fdPtr = fdPtr.baseAddress,
                                  let bdPtr = bdPtr.baseAddress else { return }
                            var i = 0
                            while i < count {
                                let cur = Float(curPtr[i])
                                let fd = cur - Float(prevPtr[i])
                                let bd = cur - bgPtr[i]
                                fdPtr[i] = fd
                                bdPtr[i] = bd
                                sumFrameDiff += fd
                                sumBgDiff += bd
                                i &+= 1
                            }
                        }
                    }
                }
            }
        }

        // Stage 3A: Instantaneous spatial 2x2 Haar HH wavelet MAD noise estimator.
        // Because h = (d00 - d10 - d01 + d11) / 4 is strictly invariant to any constant global
        // illumination/flicker offset, run it BEFORE DC flicker compensation so noisy+flickering
        // frames accurately separate uniform flicker from Gaussian/dither noise.
        for b in 0..<256 {
            haarHistogram[b] = 0
            absDiffHistogram[b] = 0
        }
        let haarCount = (h - 1) * (w - 1)
        frameDiffScratch.withUnsafeBufferPointer { fdBuffer in
            haarHistogram.withUnsafeMutableBufferPointer { histogramBuffer in
                guard let fdPtr = fdBuffer.baseAddress, let hHist = histogramBuffer.baseAddress else { return }
                var r = 0
                while r < h &- 1 {
                    let top = fdPtr + r &* w
                    let bottom = top + w
                    var c = 0
                    while c < w &- 1 {
                        let hh = 0.25 * (
                            top[c]
                            - top[c &+ 1]
                            - bottom[c]
                            + bottom[c &+ 1]
                        )
                        let q = Int(((hh < 0 ? -hh : hh) * 4.0) + 0.5)
                        hHist[q > 255 ? 255 : q] &+= 1
                        c &+= 1
                    }
                    r &+= 1
                }
            }
        }
        let medianHaarQuarter = histogramPercentile(haarHistogram, total: haarCount, fraction: 0.5)
        let haarSigmaDiff = (Double(medianHaarQuarter) * 0.25) / 0.3372
        let p75HaarQuarter = histogramPercentile(haarHistogram, total: haarCount, fraction: 0.75)
        let p75HaarSigma = (Double(p75HaarQuarter) * 0.25) / 0.575

        // Stage 2B: Global micro-flicker DC-offset compensation (noise-floor aware).
        // Under uniform global flicker + noise of std haarSigmaDiff, residual MAD around the mean
        // is ~0.80 * haarSigmaDiff. The background starts as one noisy frame, so its
        // residual can be just as large until averaging reduces its variance.
        // A tighter background gate would leave flicker in the block comparisons.
        let invCount = 1.0 / Float(count)
        let meanFrameDiff = sumFrameDiff * invCount
        let meanBgDiff = sumBgDiff * invCount
        let noiseMadAllowance = Float(max(3.5, haarSigmaDiff * 1.05))

        var dcFrameOffset: Float = 0
        var dcBgOffset: Float = 0
        let maxFlicker = Float(config.maxGlobalFlickerLuma)
        if maxFlicker > 0 && abs(meanBgDiff) <= maxFlicker && abs(meanBgDiff) >= 0.5 {
            var residualAbsSum: Float = 0
            bgDiffScratch.withUnsafeBufferPointer { bdPtr in
                guard let bdPtr = bdPtr.baseAddress else { return }
                var i = 0
                while i < count {
                    let residual = bdPtr[i] - meanBgDiff
                    residualAbsSum += residual < 0 ? -residual : residual
                    i &+= 1
                }
            }
            let residualMAD = residualAbsSum * invCount
            if residualMAD <= max(noiseMadAllowance, 0.35 * abs(meanBgDiff)) {
                dcBgOffset = meanBgDiff
            }
        }
        let frameFlickerCap = abs(meanBgDiff) <= maxFlicker ? (2.0 * maxFlicker) : maxFlicker
        if maxFlicker > 0 && abs(meanFrameDiff) <= frameFlickerCap && abs(meanFrameDiff) >= 0.5 {
            var residualAbsSum: Float = 0
            frameDiffScratch.withUnsafeBufferPointer { fdPtr in
                guard let fdPtr = fdPtr.baseAddress else { return }
                var i = 0
                while i < count {
                    let residual = fdPtr[i] - meanFrameDiff
                    residualAbsSum += residual < 0 ? -residual : residual
                    i &+= 1
                }
            }
            let residualMAD = residualAbsSum * invCount
            if residualMAD <= max(noiseMadAllowance, 0.35 * abs(meanFrameDiff)) {
                dcFrameOffset = meanFrameDiff
            }
        }

        frameDiffScratch.withUnsafeMutableBufferPointer { fdPtr in
            absDiffHistogram.withUnsafeMutableBufferPointer { aHist in
                guard let fdPtr = fdPtr.baseAddress, let aHist = aHist.baseAddress else { return }
                var i = 0
                while i < count {
                    if dcFrameOffset != 0 { fdPtr[i] -= dcFrameOffset }
                    let fd = fdPtr[i]
                    let bin = Int((fd < 0 ? -fd : fd) + 0.5)
                    aHist[bin > 255 ? 255 : bin] &+= 1
                    i &+= 1
                }
            }
        }
        if dcBgOffset != 0 {
            bgDiffScratch.withUnsafeMutableBufferPointer { bdPtr in
                guard let bdPtr = bdPtr.baseAddress else { return }
                var i = 0
                while i < count {
                    bdPtr[i] -= dcBgOffset
                    i &+= 1
                }
            }
        }

        // For periodic uniform jitter (e.g. (i + tick) % 4), Haar can be smaller than raw median diff;
        // guard against suppressing real large motion by taking median(|d|) only when it's small (<= 6).
        let medianAbsDiff = Double(histogramPercentile(absDiffHistogram, total: count, fraction: 0.5))
        let lowAmpJitterSigma = medianAbsDiff <= 6.0 ? (medianAbsDiff / 0.6745) : 0.0

        let rawSigmaDiff = max(haarSigmaDiff, min(p75HaarSigma, haarSigmaDiff * 1.35 + 0.5), lowAmpJitterSigma)
        // Smooth noise floor upward instantaneously, decay with FPS-normalized time constant.
        let noiseAlpha = 1.0 - exp(-dt / config.noiseTimeConstantSeconds)
        let effectiveFrameSigma: Double
        if rawSigmaDiff >= lastNoiseSigma {
            effectiveFrameSigma = rawSigmaDiff
        } else {
            effectiveFrameSigma = lastNoiseSigma + noiseAlpha * (rawSigmaDiff - lastNoiseSigma)
        }
        lastNoiseSigma = effectiveFrameSigma

        // Stage 4: Dual-path signed 2x2 coherent block detection (background + instantaneous frame diff).
        let blocksW = w - 1
        let blocksH = h - 1
        let blockCount = blocksW * blocksH
        activeMaskScratch.withUnsafeMutableBufferPointer { ptr in
            if let base = ptr.baseAddress { memset(base, 0, count) }
        }
        activeBlockScratch.withUnsafeMutableBufferPointer { ptr in
            if let base = ptr.baseAddress { memset(base, 0, blockCount) }
        }

        let baseBlockThreshold = Float(config.subtleBlockThreshold)
        let baseCellThreshold = Float(config.minActiveCellDelta)
        let blockSigmaMult = Float(config.noiseBlockSigmaMultiplier)
        let cellSigmaMult = Float(config.noiseCellSigmaMultiplier)
        let minSupport = config.minBlockSupportCells
        let frameSigmaF = Float(effectiveFrameSigma)
        let noisyRegime = effectiveFrameSigma > 2.0
        // No block's own threshold is lower than this, so most blocks need no local noise estimate.
        let lowestBlockThreshold = max(baseBlockThreshold, blockSigmaMult * 0.5 * frameSigmaF)

        var peakBlockDelta: Float = 0
        var activeBlockCount = 0
        var strongBlockCount = 0
        var peakRatio: Float = 0

        bgDiffScratch.withUnsafeBufferPointer { bdPtr in
            frameDiffScratch.withUnsafeBufferPointer { fdPtr in
                noiseMAD.withUnsafeBufferPointer { madPtr in
                    oscillationStreak.withUnsafeBufferPointer { oscPtr in
                        activeMaskScratch.withUnsafeMutableBufferPointer { maskPtr in
                            activeBlockScratch.withUnsafeMutableBufferPointer { blkPtr in
                                guard let bdPtr = bdPtr.baseAddress, let fdPtr = fdPtr.baseAddress,
                                      let madPtr = madPtr.baseAddress, let oscPtr = oscPtr.baseAddress,
                                      let maskPtr = maskPtr.baseAddress, let blkPtr = blkPtr.baseAddress else { return }
                                var row = 0
                                while row < blocksH {
                                    let r0 = row &* w
                                    let r1 = r0 &+ w
                                    let bRow = row &* blocksW
                                    row &+= 1
                                    var next = 0
                                    while next < blocksW {
                                        let c = next
                                        next &+= 1
                                        let i00 = r0 &+ c
                                        let i01 = i00 &+ 1
                                        let i10 = r1 &+ c
                                        let i11 = i10 &+ 1

                                        let b00 = bdPtr[i00], b01 = bdPtr[i01]
                                        let b10 = bdPtr[i10], b11 = bdPtr[i11]
                                        let bgMean = 0.25 * (b00 + b01 + b10 + b11)
                                        let bgAbsMean = bgMean < 0 ? -bgMean : bgMean

                                        let f00 = fdPtr[i00], f01 = fdPtr[i01]
                                        let f10 = fdPtr[i10], f11 = fdPtr[i11]
                                        let frMean = 0.25 * (f00 + f01 + f10 + f11)
                                        let frAbsMean = frMean < 0 ? -frMean : frMean

                                        let useBg = bgAbsMean >= frAbsMean
                                        let chosenMean = useBg ? bgMean : frMean
                                        let chosenAbs = useBg ? bgAbsMean : frAbsMean

                                        if chosenAbs > peakBlockDelta {
                                            peakBlockDelta = chosenAbs
                                        }
                                        guard chosenAbs >= lowestBlockThreshold else { continue }

                                        let localMAD = 0.25 * (madPtr[i00] + madPtr[i01] + madPtr[i10] + madPtr[i11])
                                        let oscPenalty: Float = (oscPtr[i00] >= 3 || oscPtr[i01] >= 3
                                            || oscPtr[i10] >= 3 || oscPtr[i11] >= 3) ? 2.4 : 1.0
                                        let localSigma = max(frameSigmaF, 1.8 * localMAD * oscPenalty)
                                        let blockThreshold = max(baseBlockThreshold, blockSigmaMult * 0.5 * localSigma)
                                        let cellThreshold = max(baseCellThreshold, cellSigmaMult * localSigma)
                                        guard chosenAbs >= blockThreshold else { continue }

                                        let v0 = useBg ? b00 : f00
                                        let v1 = useBg ? b01 : f01
                                        let v2 = useBg ? b10 : f10
                                        let v3 = useBg ? b11 : f11
                                        let positive = chosenMean >= 0

                                        var support = 0
                                        if positive {
                                            if v0 >= cellThreshold { support += 1 }
                                            if v1 >= cellThreshold { support += 1 }
                                            if v2 >= cellThreshold { support += 1 }
                                            if v3 >= cellThreshold { support += 1 }
                                        } else {
                                            if -v0 >= cellThreshold { support += 1 }
                                            if -v1 >= cellThreshold { support += 1 }
                                            if -v2 >= cellThreshold { support += 1 }
                                            if -v3 >= cellThreshold { support += 1 }
                                        }

                                        let ratio = chosenAbs / max(1.0, blockThreshold)
                                        // In noisy regime, require >= 3 agreeing cells to suppress single-cell spikes + Gaussian tails.
                                        let requiredSupport = noisyRegime ? max(minSupport, 3) : minSupport
                                        guard support >= requiredSupport else { continue }

                                        blkPtr[bRow + c] = 1
                                        activeBlockCount += 1
                                        if ratio >= 1.65 { strongBlockCount += 1 }
                                        if ratio > peakRatio { peakRatio = ratio }

                                        if positive {
                                            if v0 >= cellThreshold { maskPtr[i00] = 1 }
                                            if v1 >= cellThreshold { maskPtr[i01] = 1 }
                                            if v2 >= cellThreshold { maskPtr[i10] = 1 }
                                            if v3 >= cellThreshold { maskPtr[i11] = 1 }
                                        } else {
                                            if -v0 >= cellThreshold { maskPtr[i00] = 1 }
                                            if -v1 >= cellThreshold { maskPtr[i01] = 1 }
                                            if -v2 >= cellThreshold { maskPtr[i10] = 1 }
                                            if -v3 >= cellThreshold { maskPtr[i11] = 1 }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // In noisy regime, require at least 2 adjacent active blocks (spatial cluster) or 1 very strong block
        // to eliminate rare tail excursions over hundreds of 60 FPS frames.
        var confirmedMotion = activeBlockCount > 0
        if confirmedMotion && noisyRegime && strongBlockCount == 0 {
            var hasAdjacentBlocks = false
            outer: for r in 0..<blocksH {
                let rowOff = r * blocksW
                for c in 0..<blocksW where activeBlockScratch[rowOff + c] != 0 {
                    if (c + 1 < blocksW && activeBlockScratch[rowOff + c + 1] != 0)
                        || (r + 1 < blocksH && activeBlockScratch[rowOff + blocksW + c] != 0) {
                        hasAdjacentBlocks = true
                        break outer
                    }
                }
            }
            if !hasAdjacentBlocks {
                confirmedMotion = false
            }
        }

        // Collect active cell statistics & bounding box.
        var activeCells = 0
        var minCol = w
        var maxCol = -1
        var minRow = h
        var maxRow = -1
        var weightedSumX: Double = 0
        var weightedSumY: Double = 0
        var totalWeight: Double = 0

        if confirmedMotion {
            activeMaskScratch.withUnsafeBufferPointer { maskBuffer in
                bgDiffScratch.withUnsafeBufferPointer { bdBuffer in
                    frameDiffScratch.withUnsafeBufferPointer { fdBuffer in
                        guard let mask = maskBuffer.baseAddress, let bdPtr = bdBuffer.baseAddress,
                              let fdPtr = fdBuffer.baseAddress else { return }
                        var next = 0
                        while next < count {
                            let idx = next
                            next &+= 1
                            guard mask[idx] != 0 else { continue }
                            let r = idx / w
                            let c = idx &- r &* w
                            activeCells += 1
                            if c < minCol { minCol = c }
                            if c > maxCol { maxCol = c }
                            if r < minRow { minRow = r }
                            if r > maxRow { maxRow = r }
                            let weight = Double(max(abs(bdPtr[idx]), abs(fdPtr[idx])))
                            weightedSumX += (Double(c) + 0.5) * weight
                            weightedSumY += (Double(r) + 0.5) * weight
                            totalWeight += weight
                        }
                    }
                }
            }
            if activeCells < minSupport {
                confirmedMotion = false
            }
        }

        // If no motion confirmed, update adaptive background & per-cell noise floor and return `.staticScene`.
        if !confirmedMotion {
            updateQuietModels(luma: luma, dt: dt, dcBgOffset: dcBgOffset)
            previousLuma = luma
            staticFramesCount += 1
            if effectiveFrameSigma > 0.75 || dcFrameOffset != 0 || peakBlockDelta >= Float(config.minActiveCellDelta) {
                noiseSuppressedFramesCount += 1
            }
            return LocalMotionSignal(
                kind: .staticScene,
                motionDetected: false,
                shouldAdmitFrame: false,
                windowID: scope.windowID,
                captureGeneration: captureGeneration,
                layoutRevision: layoutRevision,
                frameSeq: frameSeq,
                timestamp: timestamp,
                deltaTimeSeconds: dt,
                activeCellCount: 0,
                activeFraction: 0,
                peakBlockDelta: Double(peakBlockDelta),
                estimatedNoiseSigma: effectiveFrameSigma,
                globalFlickerOffset: Double(dcFrameOffset),
                processingLatencyMs: elapsedMs()
            )
        }

        // Stage 5: Active-ROI coarse block-matching SAD + Lucas-Kanade sub-cell optical flow.
        let activeFraction = Double(activeCells) / Double(count)
        let normBounds = CGRect(
            x: Double(minCol) / Double(w),
            y: Double(minRow) / Double(h),
            width: Double(maxCol - minCol + 1) / Double(w),
            height: Double(maxRow - minRow + 1) / Double(h)
        )
        let ptBounds = CGRect(
            x: scope.bounds.minX + normBounds.minX * scope.bounds.width,
            y: scope.bounds.minY + normBounds.minY * scope.bounds.height,
            width: normBounds.width * scope.bounds.width,
            height: normBounds.height * scope.bounds.height
        )
        let centroidNorm: CGPoint?
        let centroidPt: CGPoint?
        if totalWeight > 0 {
            let cx = (weightedSumX / totalWeight) / Double(w)
            let cy = (weightedSumY / totalWeight) / Double(h)
            centroidNorm = CGPoint(x: cx, y: cy)
            centroidPt = CGPoint(
                x: scope.bounds.minX + cx * scope.bounds.width,
                y: scope.bounds.minY + cy * scope.bounds.height
            )
        } else {
            centroidNorm = nil
            centroidPt = nil
        }

        let vector: LocalMotionVector?
        if activeFraction < config.largeSceneChangeFraction {
            vector = estimateOpticalFlow(
                previous: previousLuma,
                current: luma,
                width: w,
                height: h,
                minCol: minCol,
                maxCol: maxCol,
                minRow: minRow,
                maxRow: maxRow,
                windowBounds: scope.bounds,
                dt: dt
            )
        } else {
            vector = nil
        }

        let kind: LocalMotionKind
        if activeFraction >= config.largeSceneChangeFraction {
            kind = .largeSceneChange
            largeSceneChangesCount += 1
        } else if let vector, vector.displacementCells >= config.minFlowDisplacementCells {
            kind = .moving
            movingFramesCount += 1
        } else {
            kind = .subtleChange
            subtleChangesCount += 1
        }

        // Stage 6: Re-anchor detected active cells in background so settled one-shot changes
        // don't emit redundant alarms, while quiet cells adapt slowly via FPS-normalized EMA.
        updateModelsAfterMotion(luma: luma, dt: dt, dcBgOffset: dcBgOffset, activeFraction: activeFraction)
        previousLuma = luma

        let snrConfidence = min(1.0, max(0.15, Double(peakRatio - 0.8) / 2.2))
        let confidence = max(snrConfidence, vector?.confidence ?? 0)

        return LocalMotionSignal(
            kind: kind,
            motionDetected: true,
            shouldAdmitFrame: true,
            windowID: scope.windowID,
            captureGeneration: captureGeneration,
            layoutRevision: layoutRevision,
            frameSeq: frameSeq,
            timestamp: timestamp,
            deltaTimeSeconds: dt,
            activeCellCount: activeCells,
            activeFraction: activeFraction,
            peakBlockDelta: Double(peakBlockDelta),
            estimatedNoiseSigma: effectiveFrameSigma,
            globalFlickerOffset: Double(dcFrameOffset),
            normalizedBounds: normBounds,
            windowPointBounds: ptBounds,
            centroidNormalized: centroidNorm,
            centroidWindowPt: centroidPt,
            motionVector: vector,
            confidence: confidence,
            processingLatencyMs: elapsedMs()
        )
    }

    // MARK: - Private helpers

    private mutating func ensureScratchCapacity(count: Int, blockCount: Int) {
        if frameDiffScratch.count != count {
            frameDiffScratch = [Float](repeating: 0, count: count)
            bgDiffScratch = [Float](repeating: 0, count: count)
            activeMaskScratch = [UInt8](repeating: 0, count: count)
        }
        if activeBlockScratch.count != blockCount {
            activeBlockScratch = [UInt8](repeating: 0, count: blockCount)
        }
    }

    private mutating func wipeBuffers() {
        for i in background.indices { background[i] = 0 }
        background.removeAll(keepingCapacity: false)
        for i in noiseMAD.indices { noiseMAD[i] = 0 }
        noiseMAD.removeAll(keepingCapacity: false)
        for i in previousLuma.indices { previousLuma[i] = 0 }
        previousLuma.removeAll(keepingCapacity: false)
        for i in lastSignOscillation.indices { lastSignOscillation[i] = 0 }
        lastSignOscillation.removeAll(keepingCapacity: false)
        for i in oscillationStreak.indices { oscillationStreak[i] = 0 }
        oscillationStreak.removeAll(keepingCapacity: false)
        for i in frameDiffScratch.indices { frameDiffScratch[i] = 0 }
        frameDiffScratch.removeAll(keepingCapacity: false)
        for i in bgDiffScratch.indices { bgDiffScratch[i] = 0 }
        bgDiffScratch.removeAll(keepingCapacity: false)
        for i in activeMaskScratch.indices { activeMaskScratch[i] = 0 }
        activeMaskScratch.removeAll(keepingCapacity: false)
        for i in activeBlockScratch.indices { activeBlockScratch[i] = 0 }
        activeBlockScratch.removeAll(keepingCapacity: false)
    }

    private func histogramPercentile(_ histogram: [Int], total: Int, fraction: Double) -> Int {
        guard total > 0 else { return 0 }
        let target = max(1, Int(ceil(Double(total) * fraction)))
        var cumulative = 0
        for bin in 0..<histogram.count {
            cumulative += histogram[bin]
            if cumulative >= target {
                return bin
            }
        }
        return histogram.count - 1
    }

    private mutating func updateQuietModels(luma: [UInt8], dt: Double, dcBgOffset: Float) {
        let count = luma.count
        let bgAlpha = Float(1.0 - exp(-dt / config.backgroundTimeConstantSeconds))
        let noiseAlpha = Float(1.0 - exp(-dt / config.noiseTimeConstantSeconds))
        let quietPreserveCutoff = Float(config.minActiveCellDelta) * 0.65

        luma.withUnsafeBufferPointer { curPtr in
            frameDiffScratch.withUnsafeBufferPointer { fdPtr in
                background.withUnsafeMutableBufferPointer { bgPtr in
                    noiseMAD.withUnsafeMutableBufferPointer { madPtr in
                        lastSignOscillation.withUnsafeMutableBufferPointer { signPtr in
                            oscillationStreak.withUnsafeMutableBufferPointer { streakPtr in
                                guard let curPtr = curPtr.baseAddress, let fdPtr = fdPtr.baseAddress,
                                      let bgPtr = bgPtr.baseAddress, let madPtr = madPtr.baseAddress,
                                      let signPtr = signPtr.baseAddress, let streakPtr = streakPtr.baseAddress else { return }
                                var next = 0
                                while next < count {
                                    let i = next
                                    next &+= 1
                                    let cur = Float(curPtr[i])
                                    let fd = fdPtr[i]
                                    let absFd = fd < 0 ? -fd : fd

                                    if absFd >= 2.0 {
                                        let sign: Int8 = fd > 0 ? 1 : -1
                                        if signPtr[i] == -sign {
                                            streakPtr[i] = min(20, streakPtr[i] &+ 1)
                                        } else if signPtr[i] == sign {
                                            streakPtr[i] = streakPtr[i] > 0 ? streakPtr[i] - 1 : 0
                                        }
                                        signPtr[i] = sign
                                    } else if streakPtr[i] > 0 {
                                        streakPtr[i] -= 1
                                    }

                                    let mad = madPtr[i] + noiseAlpha * (absFd - madPtr[i])
                                    madPtr[i] = mad > 24.0 ? 24.0 : mad

                                    if dcBgOffset != 0 {
                                        bgPtr[i] += dcBgOffset * 0.5
                                    }

                                    let bd = cur - bgPtr[i]
                                    let cellBgAlpha = ((bd < 0 ? -bd : bd) >= quietPreserveCutoff && absFd > 0.25 && streakPtr[i] == 0)
                                        ? (bgAlpha * 0.2)
                                        : bgAlpha
                                    bgPtr[i] += cellBgAlpha * bd
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private mutating func updateModelsAfterMotion(
        luma: [UInt8],
        dt: Double,
        dcBgOffset: Float,
        activeFraction: Double
    ) {
        let count = luma.count
        let bgAlpha = Float(1.0 - exp(-dt / config.backgroundTimeConstantSeconds))
        let noiseAlpha = Float(1.0 - exp(-dt / config.noiseTimeConstantSeconds))
        // Only track localized in-place oscillation (e.g. blinking caret / tiny spinner) for
        // tiny active areas (< 5% of window); never poison thresholds on real scene switches.
        let trackLocalizedOscillation = activeFraction < 0.05

        luma.withUnsafeBufferPointer { curPtr in
            frameDiffScratch.withUnsafeBufferPointer { fdPtr in
                activeMaskScratch.withUnsafeBufferPointer { maskPtr in
                    background.withUnsafeMutableBufferPointer { bgPtr in
                        noiseMAD.withUnsafeMutableBufferPointer { madPtr in
                            lastSignOscillation.withUnsafeMutableBufferPointer { signPtr in
                                oscillationStreak.withUnsafeMutableBufferPointer { streakPtr in
                                    guard let curPtr = curPtr.baseAddress, let fdPtr = fdPtr.baseAddress,
                                          let maskPtr = maskPtr.baseAddress, let bgPtr = bgPtr.baseAddress,
                                          let madPtr = madPtr.baseAddress, let signPtr = signPtr.baseAddress,
                                          let streakPtr = streakPtr.baseAddress else { return }
                                    var next = 0
                                    while next < count {
                                        let i = next
                                        next &+= 1
                                        let cur = Float(curPtr[i])
                                        if maskPtr[i] != 0 {
                                            bgPtr[i] = cur
                                            if trackLocalizedOscillation {
                                                let fd = fdPtr[i]
                                                let sign: Int8 = fd > 0 ? 1 : (fd < 0 ? -1 : 0)
                                                if sign != 0 && signPtr[i] == -sign {
                                                    streakPtr[i] = min(20, streakPtr[i] &+ 1)
                                                    madPtr[i] = min(24.0, madPtr[i] + min(0.5, noiseAlpha * 2.5) * (abs(fd) - madPtr[i]))
                                                } else {
                                                    streakPtr[i] = 0
                                                }
                                                if sign != 0 { signPtr[i] = sign }
                                            } else {
                                                streakPtr[i] = 0
                                                signPtr[i] = 0
                                                madPtr[i] *= (1.0 - noiseAlpha)
                                            }
                                        } else {
                                            let fd = fdPtr[i]
                                            let absFd = fd < 0 ? -fd : fd
                                            let mad = madPtr[i] + noiseAlpha * (absFd - madPtr[i])
                                            madPtr[i] = mad > 24.0 ? 24.0 : mad
                                            if dcBgOffset != 0 {
                                                bgPtr[i] += dcBgOffset * 0.5
                                            }
                                            bgPtr[i] += bgAlpha * (cur - bgPtr[i])
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Two-stage active-ROI optical flow:
    /// 1. Coarse integer block matching via Sum of Absolute Differences (SAD) over `[-R, R]^2`.
    /// 2. Sub-cell Lucas-Kanade 2x2 structure-tensor refinement with Shi-Tomasi eigenvalue gate.
    private func estimateOpticalFlow(
        previous: [UInt8],
        current: [UInt8],
        width: Int,
        height: Int,
        minCol: Int,
        maxCol: Int,
        minRow: Int,
        maxRow: Int,
        windowBounds: CGRect,
        dt: Double
    ) -> LocalMotionVector? {
        // Pad ROI by 1 cell to include spatial boundary gradients of moving regions.
        let r0 = max(1, minRow - 1)
        let r1 = min(height - 2, maxRow + 1)
        let c0 = max(1, minCol - 1)
        let c1 = min(width - 2, maxCol + 1)
        guard r1 >= r0, c1 >= c0 else { return nil }

        let roiCells = (r1 - r0 + 1) * (c1 - c0 + 1)
        guard roiCells >= 4 else { return nil }

        let radius = config.flowSearchRadiusCells
        let strideStep = roiCells > 144 ? 2 : 1

        func sad(dx: Int, dy: Int) -> Int? {
            guard c0 + dx >= 0, c1 + dx < width, r0 + dy >= 0, r1 + dy < height else {
                return nil
            }
            var total = 0
            previous.withUnsafeBufferPointer { prevBuffer in
                current.withUnsafeBufferPointer { curBuffer in
                    guard let prevPtr = prevBuffer.baseAddress, let curPtr = curBuffer.baseAddress else { return }
                    var r = r0
                    while r <= r1 {
                        let prevRow = prevPtr + r &* width
                        let curRow = curPtr + ((r &+ dy) &* width &+ dx)
                        var c = c0
                        while c <= c1 {
                            let difference = Int(curRow[c]) &- Int(prevRow[c])
                            total &+= difference < 0 ? 0 &- difference : difference
                            c &+= strideStep
                        }
                        r &+= strideStep
                    }
                }
            }
            return total
        }

        guard let zeroSAD = sad(dx: 0, dy: 0), zeroSAD > 0 else { return nil }

        var bestSAD = zeroSAD
        var bestDx = 0
        var bestDy = 0

        for dy in -radius...radius {
            for dx in -radius...radius where !(dx == 0 && dy == 0) {
                guard let candidate = sad(dx: dx, dy: dy) else { continue }
                if candidate < bestSAD {
                    bestSAD = candidate
                    bestDx = dx
                    bestDy = dy
                }
            }
        }

        // Accept integer coarse displacement only if it genuinely explains the patch transition.
        let improvement = Double(zeroSAD - bestSAD) / Double(zeroSAD)
        let coarseAccepted = (bestDx != 0 || bestDy != 0) && improvement >= 0.18
        let u0 = coarseAccepted ? bestDx : 0
        let v0 = coarseAccepted ? bestDy : 0

        // Sub-cell Lucas-Kanade 2x2 structure-tensor refinement around (u0, v0).
        var sxx: Double = 0
        var syy: Double = 0
        var sxy: Double = 0
        var bx: Double = 0
        var by: Double = 0

        let lkR0 = max(1, r0 - min(0, v0))
        let lkR1 = min(height - 2, r1 - max(0, v0))
        let lkC0 = max(1, c0 - min(0, u0))
        let lkC1 = min(width - 2, c1 - max(0, u0))

        if lkR1 >= lkR0 && lkC1 >= lkC0 {
            previous.withUnsafeBufferPointer { prevBuffer in
                current.withUnsafeBufferPointer { curBuffer in
                    guard let prevPtr = prevBuffer.baseAddress, let curPtr = curBuffer.baseAddress else { return }
                    var r = lkR0
                    while r <= lkR1 {
                        let line = prevPtr + r &* width
                        let above = line - width
                        let below = line + width
                        let warped = curPtr + ((r &+ v0) &* width &+ u0)
                        var c = lkC0
                        while c <= lkC1 {
                            let ix = 0.5 * Double(Int(line[c &+ 1]) &- Int(line[c &- 1]))
                            let iy = 0.5 * Double(Int(below[c]) &- Int(above[c]))
                            let it = Double(Int(warped[c]) &- Int(line[c]))
                            sxx += ix * ix
                            syy += iy * iy
                            sxy += ix * iy
                            bx -= ix * it
                            by -= iy * it
                            c &+= 1
                        }
                        r &+= 1
                    }
                }
            }
        }

        var du: Double = 0
        var dv: Double = 0
        let trace = sxx + syy
        let det = sxx * syy - sxy * sxy
        let disc = sqrt(max(0.0, (sxx - syy) * (sxx - syy) + 4.0 * sxy * sxy))
        let minEig = 0.5 * (trace - disc)

        // Shi-Tomasi minimum eigenvalue gate avoids aperture-problem blowups on flat/1D edges.
        var lkValid = false
        if minEig > 12.0 && det > 1.0 {
            let rawDu = (syy * bx - sxy * by) / det
            let rawDv = (-sxy * bx + sxx * by) / det
            if rawDu.isFinite && rawDv.isFinite {
                du = max(-0.75, min(0.75, rawDu))
                dv = max(-0.75, min(0.75, rawDv))
                lkValid = true
            }
        } else if !coarseAccepted && trace > 25.0 {
            // 1D normal-flow fallback along strong straight edges (e.g. horizontal/vertical scroll bar).
            let rawDu = bx / max(trace, 1.0)
            let rawDv = by / max(trace, 1.0)
            if rawDu.isFinite && rawDv.isFinite {
                du = max(-0.75, min(0.75, rawDu))
                dv = max(-0.75, min(0.75, rawDv))
                lkValid = hypot(du, dv) >= 0.25
            }
        }

        let totalDx = Double(u0) + du
        let totalDy = Double(v0) + dv
        let magnitude = hypot(totalDx, totalDy)
        guard coarseAccepted || (lkValid && magnitude >= config.minFlowDisplacementCells) else {
            return nil
        }

        let dxNorm = totalDx / Double(width)
        let dyNorm = totalDy / Double(height)
        let dxPt = dxNorm * Double(windowBounds.width)
        let dyPt = dyNorm * Double(windowBounds.height)
        let vx = dxPt / dt
        let vy = dyPt / dt
        let conf = coarseAccepted ? min(1.0, 0.45 + 0.55 * improvement) : min(0.75, 0.25 + 0.5 * min(1.0, magnitude))

        return LocalMotionVector(
            dxGrid: totalDx,
            dyGrid: totalDy,
            dxNormalized: dxNorm,
            dyNormalized: dyNorm,
            dxPt: dxPt,
            dyPt: dyPt,
            velocityPtPerSecX: vx,
            velocityPtPerSecY: vy,
            confidence: conf
        )
    }
}
