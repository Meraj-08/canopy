import CoreGraphics
import Foundation

public struct DisplayGeometry: Codable, Sendable, Equatable {
    public let id: UInt32
    public let widthPt: Double
    public let heightPt: Double
    public let scale: Double
    public let originX: Double
    public let originY: Double

    public init(id: UInt32, widthPt: Double, heightPt: Double, scale: Double, originX: Double = 0, originY: Double = 0) {
        self.id = id
        self.widthPt = widthPt
        self.heightPt = heightPt
        self.scale = scale > 0 ? scale : 1.0
        self.originX = originX
        self.originY = originY
    }

    public var bounds: CGRect {
        CGRect(x: originX, y: originY, width: widthPt, height: heightPt)
    }

    public func pixelToPoint(xPx: Double, yPx: Double) -> CGPoint {
        CGPoint(x: originX + xPx / scale, y: originY + yPx / scale)
    }

    public func pointToPixel(xPt: Double, yPt: Double) -> CGPoint {
        CGPoint(x: (xPt - originX) * scale, y: (yPt - originY) * scale)
    }

    public func matchesGeometry(_ other: DisplayGeometry) -> Bool {
        id == other.id &&
            abs(scale - other.scale) <= 0.001 &&
            abs(originX - other.originX) <= 0.5 &&
            abs(originY - other.originY) <= 0.5 &&
            abs(widthPt - other.widthPt) <= 0.5 &&
            abs(heightPt - other.heightPt) <= 0.5
    }

    public func hasMixedScaleOrDisplayChange(comparedTo other: DisplayGeometry) -> Bool {
        id != other.id || abs(scale - other.scale) > 0.001 || !matchesGeometry(other)
    }

    public static func containing(windowBounds: CGRect, in displays: [DisplayGeometry]) -> DisplayGeometry? {
        guard !windowBounds.isEmpty, !windowBounds.isNull, !windowBounds.isInfinite else { return nil }
        var best: DisplayGeometry?
        var bestArea: Double = 0
        for display in displays {
            let intersection = display.bounds.intersection(windowBounds)
            guard !intersection.isEmpty else { continue }
            let area = Double(intersection.width * intersection.height)
            if area > bestArea {
                best = display
                bestArea = area
            }
        }
        if let best { return best }
        let center = CGPoint(x: windowBounds.midX, y: windowBounds.midY)
        return displays.first { $0.bounds.contains(center) }
    }
}

public enum FrameDropReason: String, Codable, Sendable, Equatable {
    case invalidSample = "invalid_sample"
    case rateLimited = "rate_limited"
    case deduplicated = "deduplicated"
}

public struct FrameGateDecision: Sendable, Equatable {
    public let accepted: Bool
    public let sequence: UInt32?
    public let dropReason: FrameDropReason?
    public let normalizedDiff: Double
    public let changedCellCount: Int
    public let maxCellDelta: Int

    public init(
        accepted: Bool,
        sequence: UInt32?,
        dropReason: FrameDropReason?,
        normalizedDiff: Double,
        changedCellCount: Int,
        maxCellDelta: Int
    ) {
        self.accepted = accepted
        self.sequence = sequence
        self.dropReason = dropReason
        self.normalizedDiff = normalizedDiff
        self.changedCellCount = changedCellCount
        self.maxCellDelta = maxCellDelta
    }
}

/// Change-gated frame differencer that drops static or rate-exceeding desktop frames to save vision tokens and latency.
public struct FrameGate: Sendable {
    public let diffThreshold: Double
    public let minIntervalSeconds: Double
    public let enableLocalizedDetection: Bool
    public let localizedCellDeltaThreshold: Int
    public let minLocalizedChangedCells: Int
    private var previousSample: [UInt8]?
    private var lastAcceptedTime: Double = -1_000_000
    public private(set) var sequence: UInt32 = 0
    public private(set) var acceptedCount: Int = 0
    public private(set) var deduplicatedCount: Int = 0
    public private(set) var rateLimitedCount: Int = 0

    public init(
        diffThreshold: Double = 0.015,
        minIntervalSeconds: Double = 0.35,
        enableLocalizedDetection: Bool = false,
        localizedCellDeltaThreshold: Int = 24,
        minLocalizedChangedCells: Int = 4
    ) {
        self.diffThreshold = diffThreshold
        self.minIntervalSeconds = minIntervalSeconds
        self.enableLocalizedDetection = enableLocalizedDetection
        self.localizedCellDeltaThreshold = max(1, localizedCellDeltaThreshold)
        self.minLocalizedChangedCells = max(1, minLocalizedChangedCells)
    }

    public static var photoshopUI: FrameGate {
        FrameGate(
            diffThreshold: 0.012,
            minIntervalSeconds: 0.18,
            enableLocalizedDetection: true,
            localizedCellDeltaThreshold: 20,
            minLocalizedChangedCells: 4
        )
    }

    /// Evaluates a downsampled grayscale byte sample. Returns a new sequence number when the frame changed enough.
    public mutating func evaluate(sample: [UInt8], timestamp: Double, force: Bool = false) -> UInt32? {
        evaluateDetailed(sample: sample, timestamp: timestamp, force: force).sequence
    }

    /// Evaluates a downsampled grayscale byte sample and returns detailed acceptance/dedup/rate telemetry.
    public mutating func evaluateDetailed(sample: [UInt8], timestamp: Double, force: Bool = false) -> FrameGateDecision {
        guard !sample.isEmpty, timestamp.isFinite else {
            return FrameGateDecision(
                accepted: false,
                sequence: nil,
                dropReason: .invalidSample,
                normalizedDiff: 0,
                changedCellCount: 0,
                maxCellDelta: 0
            )
        }
        if !force, (timestamp - lastAcceptedTime) < minIntervalSeconds {
            rateLimitedCount += 1
            return FrameGateDecision(
                accepted: false,
                sequence: nil,
                dropReason: .rateLimited,
                normalizedDiff: 0,
                changedCellCount: 0,
                maxCellDelta: 0
            )
        }

        var normalized = 1.0
        var changedCells = sample.count
        var maxDelta = 255
        if let prev = previousSample, prev.count == sample.count {
            var totalDiff: Int = 0
            changedCells = 0
            maxDelta = 0
            for i in 0..<sample.count {
                let delta = abs(Int(sample[i]) - Int(prev[i]))
                totalDiff += delta
                if delta > maxDelta { maxDelta = delta }
                if delta >= localizedCellDeltaThreshold { changedCells += 1 }
            }
            normalized = Double(totalDiff) / Double(sample.count * 255)
            let localizedHit = enableLocalizedDetection && changedCells >= minLocalizedChangedCells
            if !force && normalized < diffThreshold && !localizedHit {
                deduplicatedCount += 1
                return FrameGateDecision(
                    accepted: false,
                    sequence: nil,
                    dropReason: .deduplicated,
                    normalizedDiff: normalized,
                    changedCellCount: changedCells,
                    maxCellDelta: maxDelta
                )
            }
        }

        previousSample = sample
        lastAcceptedTime = timestamp
        sequence &+= 1
        if sequence == 0 { sequence = 1 }
        acceptedCount += 1
        return FrameGateDecision(
            accepted: true,
            sequence: sequence,
            dropReason: nil,
            normalizedDiff: normalized,
            changedCellCount: changedCells,
            maxCellDelta: maxDelta
        )
    }

    public mutating func reset() {
        previousSample = nil
        lastAcceptedTime = -1_000_000
    }
}

/// Confirms a meaningful patch persisted across two local samples. Moving
/// pixels alone cannot invalidate a proposal or supply an effect receipt.
public struct FrameChangeProbe: Sendable {
    public enum Sensitivity: String, Sendable, Equatable {
        case standard
        case localizedUI
    }

    private let baseline: [UInt8]
    private let sensitivity: Sensitivity
    private var previous: [UInt8]?

    public init(baseline: [UInt8], sensitivity: Sensitivity = .standard) {
        self.baseline = baseline
        self.sensitivity = sensitivity
    }

    public mutating func inspect(sample: [UInt8]) -> Bool {
        guard sample.count == 256, baseline.count == sample.count else { return false }
        defer { previous = sample }
        guard let previous else { return false }
        return differs(sample: sample, matching: previous)
    }

    func differs(sample: [UInt8], matching previous: [UInt8]) -> Bool {
        guard sample.count == 256, baseline.count == sample.count, previous.count == sample.count else { return false }
        let deltaThreshold = sensitivity == .localizedUI ? 20 : 28
        let minChangedCells = sensitivity == .localizedUI ? 4 : 8
        let changed = sample.indices.filter { index in
            abs(Int(sample[index]) - Int(baseline[index])) >= deltaThreshold
                && abs(Int(sample[index]) - Int(previous[index])) <= 6
        }
        return changed.count >= minChangedCells
    }
}

/// A local observer never advances the planner binding. Only persistent
/// changes newer than the exact image sent to the planner invalidate it.
package struct WindowPlanProbe {
    private let timestamp: Double
    package let generation: UInt64
    package let layoutRevision: UInt64
    package let sequence: UInt32
    private let scope: WindowCaptureScope
    private var probe: FrameChangeProbe

    package init(
        _ frame: CapturedObservationFrame,
        layoutRevision: UInt64 = 0,
        sensitivity: FrameChangeProbe.Sensitivity = .standard
    ) {
        timestamp = frame.timestamp
        sequence = frame.seq
        generation = frame.captureGeneration
        self.layoutRevision = layoutRevision
        scope = frame.scope
        probe = FrameChangeProbe(baseline: frame.sample, sensitivity: sensitivity)
    }

    /// A later picture of the same source that shows something new.
    package func isReplaced(by frame: CapturedObservationFrame) -> Bool {
        frame.captureGeneration == generation && frame.scope == scope && frame.seq > sequence
            && differs(sample: frame.sample, at: frame.timestamp)
    }

    /// Dispatch cannot wait for JPEG compression or the second watchdog poll.
    func differs(sample: [UInt8], at time: Double) -> Bool {
        time > timestamp && probe.differs(sample: sample, matching: sample)
    }

    package mutating func inspect(_ frame: CapturedObservationFrame?, currentLayoutRevision: UInt64 = 0) -> Bool {
        guard let frame else { return false }
        if frame.captureGeneration > generation || currentLayoutRevision > layoutRevision { return true }
        guard frame.captureGeneration == generation, frame.scope == scope else { return false }
        return inspect(sample: frame.sample, at: frame.timestamp)
    }

    mutating func inspect(sample: [UInt8], at time: Double) -> Bool {
        guard time > timestamp else { return false }
        return probe.inspect(sample: sample)
    }
}
