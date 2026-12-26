import AppKit
import CoreGraphics
import Foundation

public struct CapturePrivacyFilter: Sendable, Equatable {
    public static let defaultExcludedBundleIDs: Set<String> = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "com.apple.keychainaccess",
        "com.apple.Passwords",
    ]
    /// Password managers under any version or edition of their name. This list
    /// covers pictures, control names, rows and text, and cannot be switched off.
    private static let alwaysExcluded = [
        "com.1password.", "com.agilebits.onepassword", "com.bitwarden.", "org.keepassx", "com.lastpass.",
        "com.dashlane.", "in.sinew.enpass", "me.proton.pass", "com.nordpass.", "com.markmcguill.strongbox",
        "com.apple.keychainaccess", "com.apple.passwords"
    ]

    public var targetAppBundleID: String?
    public var excludedBundleIDs: Set<String>

    public init(targetAppBundleID: String? = nil, excludedBundleIDs: Set<String> = Self.defaultExcludedBundleIDs) {
        self.targetAppBundleID = targetAppBundleID
        self.excludedBundleIDs = excludedBundleIDs
    }

    /// Returns true if a window belonging to `bundleID` is permitted to appear in captured frames.
    public func allowsWindow(bundleID: String) -> Bool {
        let normalized = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, !Self.alwaysExcluded.contains(where: normalized.lowercased().hasPrefix) else { return false }
        if excludedBundleIDs.contains(where: { normalized.caseInsensitiveCompare($0) == .orderedSame }) { return false }
        if let target = targetAppBundleID, !target.isEmpty {
            return normalized.caseInsensitiveCompare(target) == .orderedSame
        }
        return true
    }
}

public struct CaptureEncodingConfig: Sendable, Equatable {
    public let maxDimensionPx: Int
    public let jpegQuality: Double
    public let diffThreshold: Double
    public let minIntervalSeconds: Double
    public let maxBufferedFrames: Int

    public init(
        maxDimensionPx: Int = 1440,
        jpegQuality: Double = 0.72,
        diffThreshold: Double = 0.015,
        minIntervalSeconds: Double = 0.35,
        maxBufferedFrames: Int = 2
    ) {
        self.maxDimensionPx = max(320, maxDimensionPx)
        self.jpegQuality = min(1.0, max(0.2, jpegQuality))
        self.diffThreshold = diffThreshold
        self.minIntervalSeconds = minIntervalSeconds
        self.maxBufferedFrames = max(1, maxBufferedFrames)
    }
}

/// Generation-tagged encoded screen frame emitted by the coalesced capture pipeline.
public struct CoalescedFrame: Sendable, Equatable {
    public let seq: UInt32
    public let generation: UInt64
    public let jpeg: Data
    public let timestamp: Double
    public let sample: [UInt8]
    public let coalescedSupersededCount: Int

    public init(
        seq: UInt32,
        generation: UInt64,
        jpeg: Data,
        timestamp: Double = Date().timeIntervalSince1970,
        sample: [UInt8] = [],
        coalescedSupersededCount: Int = 0
    ) {
        self.seq = seq
        self.generation = generation
        self.jpeg = jpeg
        self.timestamp = timestamp
        self.sample = sample
        self.coalescedSupersededCount = coalescedSupersededCount
    }
}

public struct FrameBufferStats: Sendable, Equatable {
    public let generation: UInt64
    public let isRevoked: Bool
    public let pendingCount: Int
    public let droppedSuperseded: Int
    public let droppedStaleGeneration: Int
    public let purgedOnRevocation: Int
}

/// Bounded volatile frame buffer with drop-oldest coalescing, generation enforcement,
/// and instant byte-wipe on Stop, hold, privacy scope change, or revocation.
public struct CoalescedFrameBuffer: Sendable {
    public let maxBufferedFrames: Int
    public private(set) var generation: UInt64 = 0
    public private(set) var isRevoked: Bool = false
    public private(set) var droppedSupersededCount: Int = 0
    public private(set) var droppedStaleGenerationCount: Int = 0
    public private(set) var purgedOnRevocationCount: Int = 0

    private var queue: [CoalescedFrame] = []

    public init(maxBufferedFrames: Int = 2) {
        self.maxBufferedFrames = max(1, maxBufferedFrames)
    }

    public var pendingCount: Int { queue.count }
    public var isEmpty: Bool { queue.isEmpty }

    public var stats: FrameBufferStats {
        FrameBufferStats(
            generation: generation,
            isRevoked: isRevoked,
            pendingCount: queue.count,
            droppedSuperseded: droppedSupersededCount,
            droppedStaleGeneration: droppedStaleGenerationCount,
            purgedOnRevocation: purgedOnRevocationCount
        )
    }

    /// Enqueues a frame for the active generation, dropping the oldest superseded frame(s) under backpressure.
    @discardableResult
    public mutating func enqueue(
        seq: UInt32,
        jpeg: Data,
        sample: [UInt8] = [],
        timestamp: Double = Date().timeIntervalSince1970,
        generation explicitGeneration: UInt64? = nil
    ) -> CoalescedFrame? {
        guard !isRevoked else { return nil }
        let frameGeneration = explicitGeneration ?? generation
        guard frameGeneration == generation else {
            droppedStaleGenerationCount += 1
            return nil
        }
        guard !jpeg.isEmpty else { return nil }

        var superseded = 0
        while queue.count >= maxBufferedFrames {
            var dropped = queue.removeFirst().jpeg
            wipeData(&dropped)
            droppedSupersededCount += 1
            superseded += 1
        }

        let frame = CoalescedFrame(
            seq: seq,
            generation: frameGeneration,
            jpeg: jpeg,
            timestamp: timestamp,
            sample: sample,
            coalescedSupersededCount: superseded
        )
        queue.append(frame)
        return frame
    }

    /// Returns the newest valid current-generation frame and drops any older superseded frames.
    public mutating func popLatest() -> CoalescedFrame? {
        guard !isRevoked else {
            _ = purge()
            return nil
        }
        let valid = queue.filter { $0.generation == generation }
        let staleCount = queue.count - valid.count
        if staleCount > 0 {
            droppedStaleGenerationCount += staleCount
        }
        guard let newest = valid.last else {
            _ = wipeQueue()
            return nil
        }
        let supersededInDrain = max(0, valid.count - 1)
        droppedSupersededCount += supersededInDrain
        queue.removeAll(keepingCapacity: false)
        for idx in 0..<supersededInDrain {
            var dropped = valid[idx].jpeg
            wipeData(&dropped)
        }
        return CoalescedFrame(
            seq: newest.seq,
            generation: newest.generation,
            jpeg: newest.jpeg,
            timestamp: newest.timestamp,
            sample: newest.sample,
            coalescedSupersededCount: newest.coalescedSupersededCount + supersededInDrain
        )
    }

    /// Returns the oldest valid current-generation frame in FIFO order.
    public mutating func popNext() -> CoalescedFrame? {
        guard !isRevoked else {
            _ = purge()
            return nil
        }
        while !queue.isEmpty {
            var candidate = queue.removeFirst()
            if candidate.generation == generation {
                return candidate
            }
            var dropped = candidate.jpeg
            candidate = CoalescedFrame(seq: 0, generation: 0, jpeg: Data())
            wipeData(&dropped)
            droppedStaleGenerationCount += 1
        }
        return nil
    }

    /// Advances generation and discards any buffered frames from prior generations.
    @discardableResult
    public mutating func advanceGeneration() -> (generation: UInt64, droppedFrames: Int) {
        generation &+= 1
        let wiped = wipeQueue()
        droppedStaleGenerationCount += wiped
        return (generation, wiped)
    }

    /// Wipes all buffered volatile frame bytes without changing revocation state.
    @discardableResult
    public mutating func purge() -> Int {
        wipeQueue()
    }

    /// Immediately revokes capture emission, advances generation, and wipes all volatile frame bytes.
    @discardableResult
    public mutating func purgeAndRevoke() -> (generation: UInt64, purgedFrames: Int) {
        isRevoked = true
        generation &+= 1
        let purged = wipeQueue()
        purgedOnRevocationCount += purged
        return (generation, purged)
    }

    /// Clears revocation and starts a fresh empty buffer on a new generation.
    @discardableResult
    public mutating func resume(newGeneration: Bool = true) -> UInt64 {
        isRevoked = false
        if newGeneration {
            generation &+= 1
        }
        _ = wipeQueue()
        return generation
    }

    private mutating func wipeQueue() -> Int {
        let count = queue.count
        while !queue.isEmpty {
            var dropped = queue.removeLast().jpeg
            wipeData(&dropped)
        }
        queue.removeAll(keepingCapacity: false)
        return count
    }

    private func wipeData(_ data: inout Data) {
        if !data.isEmpty {
            data.resetBytes(in: 0..<data.count)
        }
        data.removeAll(keepingCapacity: false)
    }
}

/// Downscales, JPEG-encodes, change-gates, and coalesces macOS screen frames before streaming to Canopy Brain.
public actor ScreenFramePipeline {
    public let config: CaptureEncodingConfig
    public var privacyFilter: CapturePrivacyFilter
    private var gate: FrameGate
    private var buffer: CoalescedFrameBuffer

    public var generation: UInt64 { buffer.generation }
    public var isRevoked: Bool { buffer.isRevoked }

    public init(config: CaptureEncodingConfig = CaptureEncodingConfig(), privacyFilter: CapturePrivacyFilter = CapturePrivacyFilter()) {
        self.config = config
        self.privacyFilter = privacyFilter
        self.gate = FrameGate(diffThreshold: config.diffThreshold, minIntervalSeconds: config.minIntervalSeconds)
        self.buffer = CoalescedFrameBuffer(maxBufferedFrames: config.maxBufferedFrames)
    }

    public func updatePrivacyFilter(_ filter: CapturePrivacyFilter) {
        self.privacyFilter = filter
        self.gate.reset()
        _ = self.buffer.advanceGeneration()
    }

    /// Accepts a CGImage, computes a lightweight 16x16 luma sample for FrameGate, and returns
    /// `(seq, jpegData)` only if the frame changed beyond `diffThreshold` and capture is active.
    public func process(image: CGImage, timestamp: Double = Date().timeIntervalSince1970, force: Bool = false) -> (UInt32, Data)? {
        guard let frame = processTagged(image: image, timestamp: timestamp, force: force) else {
            return nil
        }
        return (frame.seq, frame.jpeg)
    }

    /// Processes a CGImage into a generation-tagged `CoalescedFrame`, queueing it inside the bounded buffer.
    public func processTagged(image: CGImage, timestamp: Double = Date().timeIntervalSince1970, force: Bool = false) -> CoalescedFrame? {
        guard !buffer.isRevoked else { return nil }
        let requestGeneration = buffer.generation
        let sample = Self.lumaSample16x16(image)
        guard let seq = gate.evaluate(sample: sample, timestamp: timestamp, force: force) else {
            return nil
        }
        guard let jpeg = Self.encodeJPEG(image, maxDimension: config.maxDimensionPx, quality: config.jpegQuality) else {
            return nil
        }
        guard !buffer.isRevoked, buffer.generation == requestGeneration else {
            return nil
        }
        return buffer.enqueue(
            seq: seq,
            jpeg: jpeg,
            sample: sample,
            timestamp: timestamp,
            generation: requestGeneration
        )
    }

    /// Submits a pre-encoded JPEG frame through the bounded coalescing and generation guardrail.
    @discardableResult
    public func submitEncodedFrame(
        seq: UInt32,
        jpeg: Data,
        sample: [UInt8] = [],
        timestamp: Double = Date().timeIntervalSince1970,
        generation explicitGeneration: UInt64? = nil
    ) -> CoalescedFrame? {
        buffer.enqueue(
            seq: seq,
            jpeg: jpeg,
            sample: sample,
            timestamp: timestamp,
            generation: explicitGeneration
        )
    }

    /// Drains the newest current-generation frame, dropping older superseded queued frames.
    public func drainLatestFrame() -> CoalescedFrame? {
        buffer.popLatest()
    }

    /// Immediately revokes frame emission, resets the change gate, advances generation, and purges volatile buffers.
    @discardableResult
    public func revokeAndPurge() -> (generation: UInt64, purgedFrames: Int) {
        gate.reset()
        return buffer.purgeAndRevoke()
    }

    /// Starts a fresh active generation with an empty volatile buffer and reset change gate.
    @discardableResult
    public func resetForNewSession() -> UInt64 {
        gate.reset()
        return buffer.resume(newGeneration: true)
    }

    /// A geometry update can retire pixels but cannot grant capture consent.
    func advanceLayoutIfActive() -> Bool {
        guard !buffer.isRevoked else { return false }
        gate.reset()
        buffer.advanceGeneration()
        return true
    }

    public func bufferStats() -> FrameBufferStats {
        buffer.stats
    }

    public func gateMetrics() -> (accepted: Int, deduplicated: Int, rateLimited: Int) {
        (gate.acceptedCount, gate.deduplicatedCount, gate.rateLimitedCount)
    }

    public static func isPerceptuallyDuplicate(
        previous: [UInt8],
        current: [UInt8],
        meanDiffThreshold: Double = 0.008,
        maxCellDeltaThreshold: Int = 10
    ) -> Bool {
        guard previous.count == current.count, !previous.isEmpty else { return false }
        var totalDiff = 0
        var maxDelta = 0
        for i in 0..<previous.count {
            let delta = abs(Int(current[i]) - Int(previous[i]))
            totalDiff += delta
            if delta > maxDelta { maxDelta = delta }
        }
        let meanDiff = Double(totalDiff) / Double(previous.count * 255)
        return meanDiff < meanDiffThreshold && maxDelta < maxCellDeltaThreshold
    }

    public static func lumaSample16x16(_ image: CGImage) -> [UInt8] {
        let size = 16
        var pixels = [UInt8](repeating: 0, count: size * size)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        pixels.withUnsafeMutableBytes { ptr in
            if let ctx = CGContext(
                data: ptr.baseAddress,
                width: size,
                height: size,
                bitsPerComponent: 8,
                bytesPerRow: size,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) {
                ctx.interpolationQuality = .low
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
            }
        }
        return pixels
    }

    static func jpegPixelSize(_ image: CGImage, maxDimension: Int) -> CGSize {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0, maxDimension > 0 else { return .zero }
        let scale = min(1.0, Double(maxDimension) / Double(max(w, h)))
        return CGSize(width: max(1, Int(Double(w) * scale)), height: max(1, Int(Double(h) * scale)))
    }

    public static func encodeJPEG(_ image: CGImage, maxDimension: Int, quality: Double) -> Data? {
        let size = jpegPixelSize(image, maxDimension: maxDimension)
        guard size.width > 0, size.height > 0 else { return nil }
        let targetW = Int(size.width)
        let targetH = Int(size.height)

        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: targetW,
            pixelsHigh: targetH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        guard let rep else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .medium
        NSImage(cgImage: image, size: NSSize(width: targetW, height: targetH))
            .draw(in: NSRect(x: 0, y: 0, width: targetW, height: targetH))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .jpeg, properties: [.compressionFactor: quality])
    }
}
