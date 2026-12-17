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

    public func pixelToPoint(xPx: Double, yPx: Double) -> CGPoint {
        CGPoint(x: originX + xPx / scale, y: originY + yPx / scale)
    }

    public func pointToPixel(xPt: Double, yPt: Double) -> CGPoint {
        CGPoint(x: (xPt - originX) * scale, y: (yPt - originY) * scale)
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
