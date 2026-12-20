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

/// Change-gated frame differencer that drops static desktop frames to save vision tokens and latency.
public struct FrameGate: Sendable {
    public let diffThreshold: Double
    public let minIntervalSeconds: Double
    private var previousSample: [UInt8]?
    private var lastAcceptedTime: Double = -1_000_000
    public private(set) var sequence: UInt32 = 0

    public init(diffThreshold: Double = 0.015, minIntervalSeconds: Double = 0.35) {
        self.diffThreshold = diffThreshold
        self.minIntervalSeconds = minIntervalSeconds
    }

    /// Evaluates a downsampled grayscale byte sample. Returns a new sequence number when the frame changed enough.
    public mutating func evaluate(sample: [UInt8], timestamp: Double, force: Bool = false) -> UInt32? {
        guard !sample.isEmpty else { return nil }
        if !force, (timestamp - lastAcceptedTime) < minIntervalSeconds {
            return nil
        }
        if !force, let prev = previousSample, prev.count == sample.count {
            var totalDiff: Int = 0
            for i in 0..<sample.count {
                totalDiff += abs(Int(sample[i]) - Int(prev[i]))
            }
            let normalized = Double(totalDiff) / Double(sample.count * 255)
            if normalized < diffThreshold {
                return nil
            }
        }
        previousSample = sample
        lastAcceptedTime = timestamp
        sequence &+= 1
        if sequence == 0 { sequence = 1 }
        return sequence
    }

    public mutating func reset() {
        previousSample = nil
        lastAcceptedTime = -1_000_000
    }
}

/// Confirms a meaningful patch persisted across two local samples. Moving
/// pixels alone cannot invalidate a proposal or supply an effect receipt.
public struct FrameChangeProbe: Sendable {
    private let baseline: [UInt8]
    private var previous: [UInt8]?

    public init(baseline: [UInt8]) {
        self.baseline = baseline
    }

    public mutating func inspect(sample: [UInt8]) -> Bool {
        guard sample.count == 256, baseline.count == sample.count else { return false }
        defer { previous = sample }
        guard let previous else { return false }
        return differs(sample: sample, matching: previous)
    }

    func differs(sample: [UInt8], matching previous: [UInt8]) -> Bool {
        guard sample.count == 256, baseline.count == sample.count, previous.count == sample.count else { return false }
        let changed = sample.indices.filter { index in
            abs(Int(sample[index]) - Int(baseline[index])) >= 28
                && abs(Int(sample[index]) - Int(previous[index])) <= 6
        }
        return changed.count >= 8
    }
}

/// A local observer never advances the planner binding. Only persistent
/// changes newer than the exact image sent to the planner invalidate it.
package struct WindowPlanProbe {
    private let timestamp: Double
    package let generation: UInt64
    package let sequence: UInt32
    private let scope: WindowCaptureScope
    private var probe: FrameChangeProbe

    package init(_ frame: CapturedObservationFrame) {
        timestamp = frame.timestamp
        sequence = frame.seq
        generation = frame.captureGeneration
        scope = frame.scope
        probe = FrameChangeProbe(baseline: frame.sample)
    }

    /// Dispatch cannot wait for JPEG compression or the second watchdog poll.
    func differs(sample: [UInt8], at time: Double) -> Bool {
        time > timestamp && probe.differs(sample: sample, matching: sample)
    }

    package mutating func inspect(_ frame: CapturedObservationFrame?) -> Bool {
        guard let frame else { return false }
        if frame.captureGeneration > generation { return true }
        guard frame.captureGeneration == generation, frame.timestamp > timestamp,
              frame.scope == scope else { return false }
        return probe.inspect(sample: frame.sample)
    }
}
