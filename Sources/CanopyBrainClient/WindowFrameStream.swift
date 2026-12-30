import Foundation
import VideoToolbox
import os
@preconcurrency import ScreenCaptureKit

public struct CaptureFreshness: Sendable, Equatable {
    public let generation: UInt64
    public let layoutRevision: UInt64
    public let sequence: UInt32
    public let windowID: UInt32
    public let bounds: CGRect
    public let imageSizePx: CGSize
    public let ageSeconds: Double
    public let maxAgeSeconds: Double
    public let isFresh: Bool

    public init(
        generation: UInt64,
        layoutRevision: UInt64,
        sequence: UInt32,
        windowID: UInt32,
        bounds: CGRect,
        imageSizePx: CGSize,
        ageSeconds: Double,
        maxAgeSeconds: Double,
        isFresh: Bool
    ) {
        self.generation = generation
        self.layoutRevision = layoutRevision
        self.sequence = sequence
        self.windowID = windowID
        self.bounds = bounds
        self.imageSizePx = imageSizePx
        self.ageSeconds = ageSeconds
        self.maxAgeSeconds = maxAgeSeconds
        self.isFresh = isFresh
    }
}

extension CapturedObservationFrame {
    public func freshness(
        now: Double = Date().timeIntervalSince1970,
        maxAge: Double? = nil,
        layoutRevision: UInt64 = 0
    ) -> CaptureFreshness {
        let maxAge = maxAge ?? WindowFrameCache.maxAge
        let age = now - timestamp
        let valid = age.isFinite && age >= 0 && age <= maxAge && seq != 0 && !jpeg.isEmpty
        return CaptureFreshness(
            generation: captureGeneration,
            layoutRevision: layoutRevision,
            sequence: seq,
            windowID: scope.windowID,
            bounds: scope.bounds,
            imageSizePx: imageSizePx,
            ageSeconds: age,
            maxAgeSeconds: maxAge,
            isFresh: valid
        )
    }
}

public struct FreshObservationMetrics: Sendable, Equatable {
    public let generation: UInt64
    public let layoutRevision: UInt64
    public let admittedCount: Int
    public let deduplicatedCount: Int
    public let rateLimitedCount: Int
    public let supersededCount: Int
    public let staleGenerationDroppedCount: Int
    public let publishedCount: Int
    public let wakeupCount: Int
    public let layoutRecoveryCount: Int

    public init(
        generation: UInt64 = 0,
        layoutRevision: UInt64 = 0,
        admittedCount: Int = 0,
        deduplicatedCount: Int = 0,
        rateLimitedCount: Int = 0,
        supersededCount: Int = 0,
        staleGenerationDroppedCount: Int = 0,
        publishedCount: Int = 0,
        wakeupCount: Int = 0,
        layoutRecoveryCount: Int = 0
    ) {
        self.generation = generation
        self.layoutRevision = layoutRevision
        self.admittedCount = admittedCount
        self.deduplicatedCount = deduplicatedCount
        self.rateLimitedCount = rateLimitedCount
        self.supersededCount = supersededCount
        self.staleGenerationDroppedCount = staleGenerationDroppedCount
        self.publishedCount = publishedCount
        self.wakeupCount = wakeupCount
        self.layoutRecoveryCount = layoutRecoveryCount
    }
}

package enum ObservationWakeup: Sendable, Equatable {
    case checkStill
    case freshSnapshot(CapturedObservationFrame, layoutChanged: Bool)
    case layoutRecovered(scope: WindowCaptureScope, generation: UInt64, layoutRevision: UInt64)
    case invalidated(reason: CaptureInvalidationReason, generation: UInt64)
}

package struct FreshObservationOutcome: Sendable, Equatable {
    package enum Status: Sendable, Equatable {
        case fresh
        case cached
        case layoutRecovered
        case blocked(CaptureInvalidationReason)
        case unavailable
    }

    package let status: Status
    package let frame: CapturedObservationFrame?
    package let scope: WindowCaptureScope?
    package let generation: UInt64
    package let layoutRevision: UInt64
    package let freshness: CaptureFreshness?
    package let metrics: FreshObservationMetrics
    package let evidenceSummary: String

    package var targetBounds: CGRect? { scope?.bounds }
    package var isUsable: Bool { frame != nil && (status == .fresh || status == .cached || status == .layoutRecovered) }
}

/// Sliding-window rate limiter preventing unbounded layout-recovery thrashing.
struct LayoutRecoveryBudget: Sendable {
    let maxRecoveries: Int
    let windowSeconds: Double
    private var timestamps: [Double] = []

    init(maxRecoveries: Int = 4, windowSeconds: Double = 2.5) {
        self.maxRecoveries = max(1, maxRecoveries)
        self.windowSeconds = max(0.1, windowSeconds)
    }

    mutating func consume(now: Double) -> Bool {
        guard now.isFinite else { return false }
        timestamps.removeAll { (now - $0) > windowSeconds || $0 > now }
        guard timestamps.count < maxRecoveries else { return false }
        timestamps.append(now)
        return true
    }

    mutating func reset() {
        timestamps.removeAll(keepingCapacity: false)
    }
}

/// One stream lifetime. The output queue can invalidate a selection even while
/// the main actor is scanning AX. No lock spans AX, compression or socket I/O.
final class WindowFrameCache: Sendable {
    private struct Waiter {
        let since: Double
        let continuation: CheckedContinuation<CapturedObservationFrame?, Never>
        let timeout: Task<Void, Never>
    }

    /// One stream frame, reduced twice the same way every time so two of them can be compared.
    private struct StreamPicture {
        let grid: [UInt8]
        let sample: [UInt8]
    }

    /// Per-source vetoes in AX window coordinates. A stable sample can replace
    /// latestMotion before the next checkpoint, even without a new publication.
    private struct MotionHistory {
        private var changes: [(time: Double, area: CGRect)] = []
        private var invalidThrough = -Double.infinity

        mutating func record(_ signal: LocalMotionSignal) {
            switch signal.kind {
            case .baseline, .staticScene: return
            case .moving, .subtleChange:
                if let area = signal.windowPointBounds, !area.isEmpty {
                    // Never silently forget a change that an older binding needs.
                    if changes.count == 128 { invalidThrough = changes.removeFirst().time }
                    changes.append((signal.timestamp, area))
                    return
                }
            case .invalidated, .largeSceneChange: break
            }
            // Unlocalized changes invalidate every older target.
            invalidate(at: signal.timestamp)
        }

        mutating func invalidate(at time: Double) {
            changes.removeAll(keepingCapacity: true)
            invalidThrough = time
        }

        func targetMoved(_ goal: CGPoint, since basis: Double) -> Bool? {
            guard basis >= invalidThrough else { return nil }
            return changes.contains { $0.time > basis && $0.area.contains(goal) }
        }
    }

    private struct State {
        var stopped = false
        var newest = -Double.infinity
        var lastSeen = -Double.infinity
        // Invalidate local AX comparisons on drift, even if the original sample returns.
        var comparisonRevision: UInt64 = 0
        var observedSample: [UInt8] = [] {
            didSet { if observedSample != oldValue { comparisonRevision &+= 1 } }
        }
        var sample: [UInt8] = []
        var observedPicture: StreamPicture?
        /// The stream frame that `sample` stands for. A still is reduced differently, so after one
        /// this is the last stream frame seen before it and `sampleIsStill` is set.
        var referencePicture: StreamPicture?
        var sampleIsStill = false
        var latest: CapturedObservationFrame?
        var motionDetector: LocalMotionDetector
        var latestMotion: LocalMotionSignal?
        var motionHistory = MotionHistory()
        var waiters: [UUID: Waiter] = [:]
        var admittedCount = 0
        var deduplicatedCount = 0
        var supersededCount = 0
        var staleGenerationDroppedCount = 0
        var publishedCount = 0
        var wakeupCount = 0
    }

    private let state: OSAllocatedUnfairLock<State>
    private let onMotion: (@Sendable (LocalMotionSignal) -> Void)?
    let scope: WindowCaptureScope
    let generation: UInt64
    let layoutRevision: UInt64
    let dedupThreshold: Double
    let localizedCellDeltaThreshold: Int
    let minLocalizedChangedCells: Int
    static let maxAge = 1.5

    init(
        scope: WindowCaptureScope,
        generation: UInt64,
        layoutRevision: UInt64 = 0,
        dedupThreshold: Double = 0,
        localizedCellDeltaThreshold: Int = 20,
        minLocalizedChangedCells: Int = 4,
        motionConfig: LocalMotionConfig = LocalMotionConfig(),
        onMotion: (@Sendable (LocalMotionSignal) -> Void)? = nil
    ) {
        var detector = LocalMotionDetector(config: motionConfig)
        detector.bind(scope: scope, captureGeneration: generation, layoutRevision: layoutRevision)
        self.state = OSAllocatedUnfairLock(initialState: State(motionDetector: detector))
        self.onMotion = onMotion
        self.scope = scope
        self.generation = generation
        self.layoutRevision = layoutRevision
        self.dedupThreshold = max(0, dedupThreshold)
        self.localizedCellDeltaThreshold = max(1, localizedCellDeltaThreshold)
        self.minLocalizedChangedCells = max(1, minLocalizedChangedCells)
    }

    var stopped: Bool { state.withLock { $0.stopped } }
    var latestMotionSignal: LocalMotionSignal? { state.withLock { $0.stopped ? nil : $0.latestMotion } }
    var motionMetrics: LocalMotionMetrics { state.withLock { $0.motionDetector.metrics } }

    var metrics: FreshObservationMetrics {
        state.withLock {
            FreshObservationMetrics(
                generation: generation,
                layoutRevision: layoutRevision,
                admittedCount: $0.admittedCount,
                deduplicatedCount: $0.deduplicatedCount,
                supersededCount: $0.supersededCount,
                staleGenerationDroppedCount: $0.staleGenerationDroppedCount,
                publishedCount: $0.publishedCount,
                wakeupCount: $0.wakeupCount,
                layoutRecoveryCount: 0
            )
        }
    }

    func stop() {
        let pendingWaiters = state.withLock { state -> [Waiter] in
            state.stopped = true
            state.sample = []
            state.observedPicture = nil
            state.referencePicture = nil
            state.observedSample = []
            state.latest = nil
            state.latestMotion = nil
            state.motionHistory = MotionHistory()
            state.motionDetector.stop()
            let drained = Array(state.waiters.values)
            state.waiters.removeAll(keepingCapacity: false)
            return drained
        }
        for waiter in pendingWaiters {
            waiter.timeout.cancel()
            waiter.continuation.resume(returning: nil)
        }
    }

    /// Low-latency local motion evaluation + admission directly at the authorized frame source.
    /// Runs before `VTCreateCGImageFromCVPixelBuffer` and JPEG encoding so static/noisy frames
    /// never allocate CoreGraphics images or trigger downstream work.
    func admit(
        timestamp: Double,
        sample: [UInt8],
        motionGrid: [UInt8],
        gridWidth: Int,
        gridHeight: Int,
        now: Double
    ) -> Bool {
        let outcome: (admitted: Bool, signal: LocalMotionSignal?) = state.withLock {
            guard !$0.stopped, timestamp.isFinite, now.isFinite, timestamp > $0.lastSeen,
                  timestamp <= now, sample.count == 256,
                  gridWidth >= 4, gridHeight >= 4, motionGrid.count == gridWidth * gridHeight else {
                return (false, nil)
            }
            $0.lastSeen = timestamp
            guard now - timestamp <= Self.maxAge else {
                $0.newest = timestamp
                $0.sample = []
                $0.observedPicture = nil
                $0.referencePicture = nil
                $0.observedSample = []
                $0.latest = nil
                $0.latestMotion = nil
                $0.motionHistory.invalidate(at: timestamp)
                $0.motionDetector.reset()
                return (false, nil)
            }
            $0.observedSample = sample
            let picture = StreamPicture(grid: motionGrid, sample: sample)
            $0.observedPicture = picture
            var signal = $0.motionDetector.process(
                luma: motionGrid,
                gridWidth: gridWidth,
                gridHeight: gridHeight,
                timestamp: timestamp,
                scope: scope,
                captureGeneration: generation,
                layoutRevision: layoutRevision
            )
            // Noise suppression needs neighbouring cells to agree, so it calls separated
            // changes static. It may not decide alone that the retained picture is still true.
            if signal.kind == .staticScene {
                if let reference = $0.referencePicture, let change = materialChange(
                    from: reference, to: picture,
                    maxFlicker: Int($0.motionDetector.config.maxGlobalFlickerLuma)) {
                    signal = signal.reportingMaterialChange(cells: change.cells, fraction: change.fraction)
                }
            }
            if signal.kind != .baseline && signal.kind != .staticScene { $0.comparisonRevision &+= 1 }
            $0.motionHistory.record(signal)
            $0.latestMotion = signal

            if !$0.sample.isEmpty, now - $0.newest <= Self.maxAge {
                let duplicate: Bool
                if dedupThreshold == 0 {
                    duplicate = $0.sample == sample
                } else {
                    // The still itself is compared by the older rule. A difference retires it,
                    // but is no evidence that anything moved.
                    duplicate = !signal.shouldAdmitFrame
                        && (!$0.sampleIsStill || isDuplicateSample(previous: $0.sample, current: sample))
                }
                if duplicate {
                    $0.deduplicatedCount += 1
                    return (false, signal)
                }
            }
            if $0.latest == nil && $0.admittedCount > $0.publishedCount {
                $0.supersededCount += 1
            }
            $0.newest = timestamp
            $0.sample = sample
            $0.referencePicture = picture
            $0.sampleIsStill = false
            $0.latest = nil
            $0.admittedCount += 1
            return (true, signal)
        }
        if let signal = outcome.signal {
            onMotion?(signal)
        }
        return outcome.admitted
    }

    /// Retire old pixels at admission, before asynchronous compression.
    func admit(timestamp: Double, sample: [UInt8], now: Double) -> Bool {
        state.withLock {
            guard !$0.stopped, timestamp.isFinite, now.isFinite, timestamp > $0.lastSeen,
                  timestamp <= now, sample.count == 256 else { return false }
            $0.lastSeen = timestamp
            guard now - timestamp <= Self.maxAge else {
                $0.newest = timestamp
                $0.sample = []
                $0.observedPicture = nil
                $0.referencePicture = nil
                $0.observedSample = []
                $0.latest = nil
                return false
            }
            $0.observedSample = sample
            // ScreenCaptureKit owns the minimum interval. A meaningfully changed
            // frame must retire the previous pixels even if callbacks arrive in a burst.
            if !$0.sample.isEmpty, now - $0.newest <= Self.maxAge,
               $0.sample == sample || (dedupThreshold > 0 && isDuplicateSample(previous: $0.sample, current: sample)) {
                $0.deduplicatedCount += 1
                return false
            }
            if $0.latest == nil && $0.admittedCount > $0.publishedCount {
                $0.supersededCount += 1
            }
            $0.newest = timestamp
            $0.sample = sample
            $0.observedPicture = nil
            $0.referencePicture = nil
            $0.sampleIsStill = false
            $0.latest = nil
            $0.admittedCount += 1
            return true
        }
    }

    /// How much of the reference picture has materially changed, or nil when it still holds.
    /// Uses the limits of `isDuplicateSample`, after removing flicker and noise:
    /// - a few cells that each changed a lot. A 2x2 average moves by the threshold when one of
    ///   its cells moves by four times that, so the native cell counts where noise blurs the average.
    /// - many cells that each changed a little, by the mean of either grid. Averages are rounded,
    ///   so a change can pass the limit in the sample and not in the native grid.
    ///
    /// On a quiet window without flicker nothing is removed, so whatever `isDuplicateSample`
    /// finds changed is found here too.
    private func materialChange(
        from old: StreamPicture, to new: StreamPicture, maxFlicker: Int
    ) -> (cells: Int, fraction: Double)? {
        guard old.sample.count == 256, new.sample.count == 256,
              old.grid.count == 1024, new.grid.count == 1024 else { return nil }
        return old.sample.withUnsafeBufferPointer { oldSample in
            new.sample.withUnsafeBufferPointer { newSample in
                old.grid.withUnsafeBufferPointer { oldGrid in
                    new.grid.withUnsafeBufferPointer { newGrid in
                        materialChange(oldSample: oldSample, newSample: newSample,
                                       oldGrid: oldGrid, newGrid: newGrid, maxFlicker: maxFlicker)
                    }
                }
            }
        }
    }

    /// Runs for every noisy frame under the cache lock, so it visits only the occupied bins.
    private func materialChange(
        oldSample: UnsafeBufferPointer<UInt8>, newSample: UnsafeBufferPointer<UInt8>,
        oldGrid: UnsafeBufferPointer<UInt8>, newGrid: UnsafeBufferPointer<UInt8>,
        maxFlicker: Int
    ) -> (cells: Int, fraction: Double)? {
        let cellThreshold = localizedCellDeltaThreshold
        let nativeThreshold = 4 * localizedCellDeltaThreshold
        return withUnsafeTemporaryAllocation(of: Int32.self, capacity: 1022) { bins in
            bins.initialize(repeating: 0)
            // Bins 0...510 hold signed native deltas, 511...1021 distances from their median.
            var low = 510
            var high = 0
            var i = 0
            while i < 1024 {
                let bin = Int(newGrid[i]) &- Int(oldGrid[i]) &+ 255
                bins[bin] &+= 1
                if bin < low { low = bin }
                if bin > high { high = bin }
                i &+= 1
            }
            var seen = 0
            var middle = low
            while true {
                seen &+= Int(bins[middle])
                if seen >= 512 { break }
                middle &+= 1
            }
            var bin = low
            while bin <= high {
                bins[511 &+ abs(bin &- middle)] &+= bins[bin]
                bin &+= 1
            }
            // Median deviation from the median: zero unless most cells vary, so separated
            // changes never count as noise.
            seen = 0
            var deviation = 0
            while true {
                seen &+= Int(bins[511 &+ deviation])
                if seen >= 512 { break }
                deviation &+= 1
            }

            // Without noise, flicker moves nearly every cell alike. A shift shared by a mere
            // majority is a change.
            let sharesShift = deviation > 0 || Int(bins[511] &+ bins[512]) >= 922
            let flicker = abs(middle - 255) <= maxFlicker && sharesShift ? middle - 255 : 0
            // Three standard deviations of the noise. Averaging four cells halves it.
            let noise = 3 * 1.4826 * Double(deviation)
            let smallestNative = max(1, Int(min(noise, Double(nativeThreshold)).rounded(.up)))
            let smallestSample = max(1, Int(min(noise / 2, Double(cellThreshold)).rounded(.up)))

            var localized = 0
            var sampleSum = 0
            var sampleCells = 0
            i = 0
            while i < 256 {
                let signed = Int(newSample[i]) &- Int(oldSample[i]) &- flicker
                let change = signed < 0 ? 0 &- signed : signed
                if change >= smallestSample {
                    sampleSum &+= change
                    sampleCells &+= 1
                }
                if change >= cellThreshold {
                    localized &+= 1
                } else {
                    let corner = (i >> 4) &* 64 &+ (i & 15) &* 2
                    let a = Int(newGrid[corner]) &- Int(oldGrid[corner]) &- flicker
                    let b = Int(newGrid[corner &+ 1]) &- Int(oldGrid[corner &+ 1]) &- flicker
                    let c = Int(newGrid[corner &+ 32]) &- Int(oldGrid[corner &+ 32]) &- flicker
                    let d = Int(newGrid[corner &+ 33]) &- Int(oldGrid[corner &+ 33]) &- flicker
                    if a >= nativeThreshold || a <= -nativeThreshold || b >= nativeThreshold || b <= -nativeThreshold
                        || c >= nativeThreshold || c <= -nativeThreshold || d >= nativeThreshold || d <= -nativeThreshold {
                        localized &+= 1
                    }
                }
                i &+= 1
            }
            if localized >= minLocalizedChangedCells { return (localized, Double(localized) / 256) }
            guard dedupThreshold > 0 else { return nil }
            if Double(sampleSum) / Double(256 * 255) >= dedupThreshold {
                return (sampleCells, Double(sampleCells) / 256)
            }

            var nativeSum = 0
            var nativeCells = 0
            bin = low
            while bin <= high {
                let change = abs(bin &- 255 &- flicker)
                if change >= smallestNative {
                    let count = Int(bins[bin])
                    nativeSum &+= change &* count
                    nativeCells &+= count
                }
                bin &+= 1
            }
            guard Double(nativeSum) / Double(1024 * 255) >= dedupThreshold else { return nil }
            return (nativeCells, Double(nativeCells) / 1024)
        }
    }

    private func isDuplicateSample(previous: [UInt8], current: [UInt8]) -> Bool {
        guard previous.count == current.count, !previous.isEmpty else { return false }
        var totalDiff = 0
        var localizedChanged = 0
        for i in 0..<previous.count {
            let delta = abs(Int(current[i]) - Int(previous[i]))
            totalDiff += delta
            if delta >= localizedCellDeltaThreshold {
                localizedChanged += 1
            }
        }
        let meanDiff = Double(totalDiff) / Double(previous.count * 255)
        return meanDiff < dedupThreshold && localizedChanged < minLocalizedChangedCells
    }

    @discardableResult
    func publish(_ frame: CapturedObservationFrame) -> Bool {
        let readyWaiters = state.withLock { state -> [Waiter]? in
            guard !state.stopped, frame.captureGeneration == generation, frame.scope == scope else {
                state.staleGenerationDroppedCount += 1
                return nil
            }
            guard frame.timestamp == state.newest, state.latest == nil, frame.sample == state.sample, frame.seq != 0, !frame.jpeg.isEmpty else {
                state.supersededCount += 1
                return nil
            }
            state.latest = frame
            state.publishedCount += 1
            return drainMatchingWaiters(state: &state, frame: frame)
        }
        guard let readyWaiters else { return false }
        for waiter in readyWaiters {
            waiter.timeout.cancel()
            waiter.continuation.resume(returning: frame)
        }
        return true
    }

    /// A verification still advances the same watermark as the stream.
    /// Never restore a pre-write JPEG on a subsequent turn with no cutoff.
    @discardableResult
    func publishStill(_ frame: CapturedObservationFrame) -> Bool {
        let readyWaiters = state.withLock { state -> [Waiter]? in
            guard !state.stopped, frame.captureGeneration == generation, frame.scope == scope else {
                state.staleGenerationDroppedCount += 1
                return nil
            }
            guard frame.seq != 0, !frame.jpeg.isEmpty, frame.sample.count == 256,
                  frame.timestamp.isFinite, frame.timestamp > (state.latest?.timestamp ?? -.infinity),
                  frame.timestamp >= state.newest,
                  frame.timestamp >= state.lastSeen || state.observedSample == frame.sample else {
                state.supersededCount += 1
                return nil
            }
            if frame.timestamp >= state.lastSeen {
                state.lastSeen = frame.timestamp
                state.observedSample = frame.sample
            }
            state.newest = frame.timestamp
            state.sample = frame.sample
            state.referencePicture = state.observedPicture
            state.comparisonRevision &+= 1
            state.sampleIsStill = true
            state.latest = frame
            state.publishedCount += 1
            return drainMatchingWaiters(state: &state, frame: frame)
        }
        guard let readyWaiters else { return false }
        for waiter in readyWaiters {
            waiter.timeout.cancel()
            waiter.continuation.resume(returning: frame)
        }
        return true
    }

    private func drainMatchingWaiters(
        state: inout State,
        frame: CapturedObservationFrame
    ) -> [Waiter] {
        let matchedIDs = state.waiters.compactMap { id, waiter in
            frame.timestamp >= waiter.since ? id : nil
        }
        guard !matchedIDs.isEmpty else { return [] }
        var continuations: [Waiter] = []
        continuations.reserveCapacity(matchedIDs.count)
        for id in matchedIDs {
            if let removed = state.waiters.removeValue(forKey: id) {
                continuations.append(removed)
            }
        }
        state.wakeupCount += continuations.count
        return continuations
    }

    /// A veto only. Static stream refreshes need no old image or extended frame lifetime.
    var comparisonRevision: UInt64? {
        state.withLock { $0.stopped ? nil : $0.comparisonRevision }
    }

    func latest(now: Double, since: Double = 0) -> CapturedObservationFrame? {
        state.withLock {
            guard let frame = $0.latest, frame.timestamp >= since, frame.timestamp <= now,
                  now - frame.timestamp <= Self.maxAge else { return nil }
            return frame
        }
    }

    func awaitFreshFrame(since: Double, now: Double, timeout: Duration) async -> CapturedObservationFrame? {
        if let existing = latest(now: now, since: since) {
            return existing
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: (resumeNow: Bool, frame: CapturedObservationFrame?) = state.withLock { state in
                    if state.stopped {
                        return (true, nil)
                    }
                    if let current = state.latest, current.timestamp >= since,
                       now - current.timestamp <= Self.maxAge {
                        state.wakeupCount += 1
                        return (true, current)
                    }
                    if Task.isCancelled || timeout <= .zero {
                        return (true, nil)
                    }
                    // The timer takes the same lock, so it cannot remove the waiter
                    // until registration has finished.
                    let timer = Task { [weak self] in
                        do { try await Task.sleep(for: timeout) } catch { return }
                        self?.cancelWaiter(id: waiterID)
                    }
                    state.waiters[waiterID] = Waiter(since: since, continuation: continuation, timeout: timer)
                    return (false, nil)
                }
                if immediate.resumeNow {
                    continuation.resume(returning: immediate.frame)
                }
            }
        } onCancel: {
            self.cancelWaiter(id: waiterID)
        }
    }

    private func cancelWaiter(id: UUID) {
        let removed = state.withLock { state in
            state.waiters.removeValue(forKey: id)
        }
        removed?.timeout.cancel()
        removed?.continuation.resume(returning: nil)
    }

    func conflicts(with probe: WindowPlanProbe) -> Bool {
        state.withLock {
            $0.stopped || generation != probe.generation || layoutRevision != probe.layoutRevision
                || ($0.lastSeen.isFinite && $0.observedSample.isEmpty)
                || probe.differs(sample: $0.observedSample, at: $0.lastSeen)
        }
    }

    /// Compare both the published frame and the latest observed sample under
    /// one lock. An AX hit test can outlast a frame or race JPEG compression.
    func matches(_ selection: VisualFrameBinding, now: Double, exactRevision: Bool = false) -> Bool {
        matchingSnapshot(selection, now: now, exactRevision: exactRevision).matches
    }

    /// A movement checkpoint must not pair an earlier pixel match with later motion.
    func matchingSnapshot(_ selection: VisualFrameBinding, now: Double, exactRevision: Bool = false,
                          goal: CGPoint? = nil, requireAppearance: Bool = true)
        -> (matches: Bool, signal: LocalMotionSignal?, targetMotion: Bool) {
        state.withLock {
            guard !$0.stopped, generation == selection.captureGeneration,
                  layoutRevision == selection.layoutRevision, scope == selection.scope else { return (false, nil, false) }
            if let goal {
                guard let moved = $0.motionHistory.targetMoved(goal, since: selection.timestamp) else {
                    return (false, nil, false)
                }
                if moved { return (false, $0.latestMotion, true) }
                // Refresh may retry a missing publication, never a motion veto.
                if !requireAppearance { return (true, $0.latestMotion, false) }
            }
            guard let latest = $0.latest, latest.timestamp >= selection.timestamp,
                  latest.timestamp <= now, now - latest.timestamp <= Self.maxAge else { return (false, nil, false) }
            // Pointing events belong to one publication, even when two samples look identical.
            // A live cache may start at generation zero. Match it directly under this lock.
            if exactRevision {
                guard selection.hasScopedImage, selection.seq != 0, selection.seq == latest.seq,
                      selection.timestamp == latest.timestamp, selection.imageSizePx == latest.imageSizePx,
                      latest.display == scope.display, latest.sample.count == 256,
                      latest.imageSizePx.width.isFinite, latest.imageSizePx.height.isFinite,
                      latest.imageSizePx.width > 0, latest.imageSizePx.height > 0 else { return (false, nil, false) }
            }
            guard latest.sample == selection.sample, $0.observedSample == selection.sample else { return (false, nil, false) }
            return (true, $0.latestMotion, false)
        }
    }

    func latestPixels(now: Double) -> (sample: [UInt8], timestamp: Double)? {
        state.withLock {
            guard !$0.stopped, !$0.observedSample.isEmpty, $0.lastSeen <= now,
                  now - $0.lastSeen <= Self.maxAge else { return nil }
            return ($0.observedSample, $0.lastSeen)
        }
    }

    func supersedes(_ frame: CapturedObservationFrame) -> Bool {
        state.withLock {
            $0.stopped || ($0.newest > frame.timestamp && $0.sample != frame.sample)
        }
    }
}

struct WindowSample: Sendable {
    let image: CGImage
    let hostTimestamp: Double
    let timestamp: Double
    let sample: [UInt8]
}

/// Only the serial SCStream output queue converts surfaces. Never enqueue one
/// task per callback or retain a sample buffer while AX or JPEG work runs.
final class WindowStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    let cache: WindowFrameCache
    let channel = AsyncStream.makeStream(of: WindowSample.self, bufferingPolicy: .bufferingNewest(1))
    /// Motion waiting for the main actor. Bounded here, where frames arrive, so a busy main
    /// actor never leaves more than this behind.
    let motion: AsyncStream<LocalMotionSignal>
    private let motionSource: AsyncStream<LocalMotionSignal>.Continuation
    private let onError: (@Sendable () -> Void)?

    init(
        cache: WindowFrameCache,
        motion: (stream: AsyncStream<LocalMotionSignal>, continuation: AsyncStream<LocalMotionSignal>.Continuation)
            = WindowStreamOutput.motionQueue(),
        onError: (@Sendable () -> Void)? = nil
    ) {
        self.cache = cache
        self.motion = motion.stream
        self.motionSource = motion.continuation
        self.onError = onError
    }

    static func motionQueue()
        -> (stream: AsyncStream<LocalMotionSignal>, continuation: AsyncStream<LocalMotionSignal>.Continuation) {
        AsyncStream.makeStream(of: LocalMotionSignal.self, bufferingPolicy: .bufferingNewest(8))
    }

    func finish() {
        cache.stop()
        channel.continuation.finish()
        motionSource.finish()
    }

    func interrupt() {
        finish()
        onError?()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        interrupt()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !cache.stopped else { return }
        guard buffer.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else {
            interrupt()
            return
        }
        let age = CMClockGetTime(CMClockGetHostTimeClock()).seconds - buffer.presentationTimeStamp.seconds
        receive(status: status, pixels: buffer.imageBuffer, age: age, now: Date().timeIntervalSince1970,
                hostTimestamp: buffer.presentationTimeStamp.seconds)
    }

    func receive(status: SCFrameStatus, pixels: CVPixelBuffer?, age: Double, now: Double,
                 hostTimestamp: Double? = nil) {
        let sourceTime = hostTimestamp ?? (CMClockGetTime(CMClockGetHostTimeClock()).seconds - age)
        guard !cache.stopped, status != .idle, status != .started else { return }
        guard status == .complete, let pixels, age.isFinite, age >= 0 else {
            interrupt()
            return
        }
        let timestamp = now - age
        // Fast path: extract 32x32 motion grid + 16x16 sample directly from 32BGRA CVPixelBuffer.
        // Static and noisy frames are dropped here without allocating a CGImage or JPEG buffer.
        if let grids = LocalMotionGridExtractor.extract(from: pixels) {
            guard cache.admit(
                timestamp: timestamp,
                sample: grids.sample16x16,
                motionGrid: grids.motionLuma,
                gridWidth: grids.gridWidth,
                gridHeight: grids.gridHeight,
                now: now
            ) else { return }
            var converted: CGImage?
            guard VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &converted) == noErr,
                  let image = converted else { interrupt(); return }
            channel.continuation.yield(WindowSample(image: image, hostTimestamp: sourceTime, timestamp: timestamp, sample: grids.sample16x16))
            return
        }
        // Fallback for non-32BGRA pixel formats.
        var converted: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &converted) == noErr,
              let image = converted else { interrupt(); return }
        let grids = LocalMotionGridExtractor.extract(from: image)
        guard cache.admit(
            timestamp: timestamp,
            sample: grids.sample16x16,
            motionGrid: grids.motionLuma,
            gridWidth: grids.gridWidth,
            gridHeight: grids.gridHeight,
            now: now
        ) else { return }
        channel.continuation.yield(WindowSample(image: image, hostTimestamp: sourceTime, timestamp: timestamp, sample: grids.sample16x16))
    }
}

private actor WindowJPEGEncoder {
    func encode(_ image: CGImage, config: CaptureEncodingConfig) -> Data? {
        ScreenFramePipeline.encodeJPEG(image, maxDimension: config.maxDimensionPx, quality: config.jpegQuality)
    }
}

/// A single opt-in owns exactly one AX window, and after resolution exactly
/// one WindowServer ID. Closing this object permanently retires that consent.
/// Recovers from same-window layout changes without ever broadening capture scope.
@MainActor
package final class WindowFrameStream {
    enum ScopeCheck {
        case unchanged(WindowCaptureScope)
        case layoutChanged(WindowCaptureScope)
        case invalid(CaptureInvalidationReason)
    }

    package let target: DesktopTarget
    private let config: CaptureEncodingConfig
    private let encoder = WindowJPEGEncoder()
    private var stream: SCStream?
    private var output: WindowStreamOutput?
    private var consumer: Task<Void, Never>?
    var motionDelivery: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var restart: Task<Void, Never>?
    private(set) var generation: UInt64 = 0
    private var layoutRevision: UInt64 = 0
    package private(set) var consentRevision: UInt64 = 0
    private var sequence: UInt32 = 0
    private var closed = false
    private let localObservation = LocalWindowObservation()
    private var discardedNotices: OSAllocatedUnfairLock<(latest: Double, external: Double)>?
    private var settledNoticeAt: OSAllocatedUnfairLock<Double>?
    private var lastAppliedDiscardedNoticeAt = -Double.infinity
    private var pendingNoticeRetiredPair = false
    private var externalNoticePending = false
    private var lastSettlingNoticeAt = -Double.infinity
    private var settlingNoticePending = false
    private var latestRead: (id: UUID, started: Double)?
    weak var localPinnedWatch: PinnedWindowWatch? {
        willSet {
            if localPinnedWatch !== newValue, localPinnedWatch?.hasUndeliveredNotice == true {
                pendingNoticeRetiredPair = true
                externalNoticePending = true
                localObservation.missedEvents(at: LocalWindowObservation.now)
            }
            applyDiscardedNotice()
        }
        didSet {
            discardedNotices = localPinnedWatch?.discardedNotices
            settledNoticeAt = localPinnedWatch?.settledNoticeAt
        }
    }

    private func applyDiscardedNotice() {
        let notices = discardedNotices?.withLock { $0 }
        let discarded = notices?.latest ?? -Double.infinity
        let settled = settledNoticeAt?.withLock({ $0 }) ?? -Double.infinity
        if discarded.isFinite, discarded > lastAppliedDiscardedNoticeAt {
            if let notices, notices.external > lastAppliedDiscardedNoticeAt { externalNoticePending = true }
            lastAppliedDiscardedNoticeAt = discarded
            pendingNoticeRetiredPair = true
            localObservation.discardEvidence(through: discarded)
        }
        if settled.isFinite, settled > lastSettlingNoticeAt {
            lastSettlingNoticeAt = settled
            settlingNoticePending = true
            localObservation.discardEvidence(through: settled)
        }
    }

    // Presentation only. An action consumes its plan probe, not the stream.
    // Never use this latch to authorize capture, planning or input.
    package private(set) var hasPublishedFrame = false
    package var publicationChanged: (@MainActor (Bool) -> Void)?

    private func setPublishedFrame(_ value: Bool) {
        guard value != hasPublishedFrame else { return }
        hasPublishedFrame = value
        publicationChanged?(value)
    }

    private func observePublication(_ frame: CapturedObservationFrame, time: Double) {
        applyDiscardedNotice()
        guard !closed, !Task.isCancelled, authorized(), windows.permitted(),
              frame.scope == pinned, frame.captureGeneration == generation else {
            if !Task.isCancelled, frame.captureGeneration == generation {
                setPublishedFrame(false)
            }
            localObservation.reset(.consentRevoked)
            return
        }
        setPublishedFrame(true)
        localObservation.publish(frame, time: time, revision: layoutRevision,
                                 consent: consentRevision, consentIsCurrent: true, privacyAllowed: true)
    }

    func noteLocalWindowChange(at timestamp: Double) {
        latestRead = nil
        localObservation.missedEvents(at: timestamp)
    }

    package func beginLocalAXRead() -> UUID {
        applyDiscardedNotice()
        guard !closed, !Task.isCancelled, authorized(), windows.permitted() else {
            localObservation.reset(.consentRevoked)
            return UUID()
        }
        let started = LocalWindowObservation.now
        let id = localObservation.beginRead(consent: consentRevision, consentIsCurrent: true, privacyAllowed: true)
        latestRead = (id, started)
        return id
    }

    package func discardLocalAXRead(_ read: UUID) {
        if latestRead?.id == read { latestRead = nil }
        localObservation.discardRead(read)
    }

    /// Called synchronously after the existing target, consent and cache checks.
    package func finishLocalAXRead(_ observation: DesktopObservation, read: UUID, frame: CapturedObservationFrame) {
        applyDiscardedNotice()
        guard !closed, authorized(), windows.permitted(), let pinned,
              frame.scope.pid == pinned.pid, frame.scope.bundle == pinned.bundle,
              frame.scope.windowID == pinned.windowID,
              frame.captureGeneration <= generation else {
            localObservation.reset(.consentRevoked)
            return
        }
        // A late read from a retired generation must neither enter nor wipe the current generation.
        guard frame.captureGeneration == generation else {
            localObservation.discardRead(read)
            return
        }
        guard frame.scope == pinned else {
            localObservation.reset(.consentRevoked)
            return
        }
        // A retired scan must never reset a newer publication or its pending read.
        guard output?.cache.supersedes(frame) != true else {
            localObservation.discardRead(read)
            return
        }
        localObservation.finishRead(observation, read: read, frame: frame, revision: layoutRevision,
                                    consent: consentRevision, consentIsCurrent: true, privacyAllowed: true)
        if localObservation.isFresh(sequence: frame.seq) {
            pendingNoticeRetiredPair = false
            externalNoticePending = false
            settlingNoticePending = false
        }
    }

    package var hasFreshLocalPair: Bool {
        applyDiscardedNotice()
        guard consentIsCurrent else {
            localObservation.reset(.consentRevoked)
            return false
        }
        guard let frame = latest(), output?.cache.supersedes(frame) == false else { return false }
        guard localPinnedWatch?.hasUndeliveredNotice != true else { return false }
        return localObservation.isFresh(sequence: frame.seq)
    }

    /// Only a notice already present before this post-action read can be advisory.
    /// This never clears the notice or makes a pre-notice frame eligible for input.
    package func hasPriorActionNotice(for read: UUID) -> Bool {
        applyDiscardedNotice()
        guard let latestRead, latestRead.id == read, !externalNoticePending,
              localPinnedWatch?.hasUndeliveredNotice != true else { return false }
        let cutoff = max(pendingNoticeRetiredPair ? lastAppliedDiscardedNoticeAt : -.infinity,
                         settlingNoticePending ? lastSettlingNoticeAt : -.infinity)
        return cutoff.isFinite && cutoff < latestRead.started
    }

    package var hasPendingLocalNotice: Bool {
        applyDiscardedNotice()
        return pendingNoticeRetiredPair || localPinnedWatch?.hasUndeliveredNotice == true
    }

    /// Delegates local selection decisions to `312`'s `AdaptiveFrameSelectionPolicy`
    /// without creating captures, provider traffic, authority, or movement.
    package func selectLocalFrame(_ frame: CapturedObservationFrame, backpressured: Bool = false,
                                  privacyAllowed: Bool = true) -> NativeObservationIdentity? {
        applyDiscardedNotice()
        guard !closed, authorized(), windows.permitted(), consentIsCurrent else {
            localObservation.reset(.consentRevoked)
            return nil
        }
        guard localPinnedWatch?.hasUndeliveredNotice != true,
              output?.cache.supersedes(frame) == false else { return nil }
        return localObservation.selectFrame(
            frame,
            backpressured: backpressured,
            consentRevision: consentRevision,
            consentIsCurrent: true,
            privacyAllowed: privacyAllowed
        )
    }

    package func allowsFreshUnsettledSingleFrame(_ frame: CapturedObservationFrame,
                                                   privacyAllowed: Bool = true) -> Bool {
        applyDiscardedNotice()
        guard !closed, authorized(), windows.permitted(), consentIsCurrent else {
            localObservation.reset(.consentRevoked)
            return false
        }
        guard !hasPendingLocalNotice,
              output?.cache.supersedes(frame) == false,
              isCurrent(frame) else { return false }
        return localObservation.allowFreshUnsettledSingleFrame(
            frame,
            revision: layoutRevision,
            consentRevision: consentRevision,
            consentIsCurrent: true,
            privacyAllowed: privacyAllowed
        )
    }

    package func markFreshUnsettledDelivered(_ frame: CapturedObservationFrame) {
        localObservation.markUnsettledDelivered(frame, revision: layoutRevision)
    }

    /// Non-consuming revalidation at the JPEG send boundary: enforces consent,
    /// pending/discarded notices, supersession, hard reset reasons, and either
    /// a fresh AX-paired frame or an unsettled single-frame change still within
    /// the 350 ms settle window. Never promotes settled/stale evidence by elapsed time.
    package func isAuthorizedForDelivery(_ frame: CapturedObservationFrame,
                                         privacyAllowed: Bool = true) -> Bool {
        applyDiscardedNotice()
        guard privacyAllowed, !closed, authorized(), windows.permitted(), consentIsCurrent else {
            localObservation.reset(.consentRevoked)
            return false
        }
        guard !hasPendingLocalNotice,
              output?.cache.supersedes(frame) == false,
              isCurrent(frame) else { return false }
        let freshness = localObservation.currentFreshness()
        if freshness.invalidationReason == .scopeRevoked
            || freshness.invalidationReason == .secureControlDetected
            || freshness.invalidationReason == .captureHeld {
            return false
        }
        if localObservation.isFresh(sequence: frame.seq) {
            return true
        }
        return localObservation.allowFreshUnsettledSingleFrame(
            frame,
            revision: layoutRevision,
            consentRevision: consentRevision,
            consentIsCurrent: true,
            privacyAllowed: privacyAllowed
        )
    }

    package var localObservationFreshness: ObservationFreshnessState {
        localObservation.currentFreshness()
    }

    @discardableResult
    package func trackLocalTarget(id: String, element: AXElementSnapshot,
                                  timestamp: Double = LocalWindowObservation.now) -> TargetMovementState {
        localObservation.trackTarget(id: id, element: element, timestamp: timestamp)
    }

    package func clearLocalTarget() {
        localObservation.clearTarget()
    }

    private var pinned: WindowCaptureScope?
    private var windowID: UInt32?
    private var recoveryBudget = LayoutRecoveryBudget()
    private var layoutRecoveryCount = 0
    private var externalWakeupCount = 0
    private var wakeupContinuations: [UUID: AsyncStream<ObservationWakeup>.Continuation] = [:]
    var motionContinuations: [UUID: AsyncStream<LocalMotionSignal>.Continuation] = [:]
    var isStreamClosed: Bool { closed }
    var activeMotionCache: WindowFrameCache? { output?.cache }
    package var isStreaming: Bool { output?.cache.stopped == false }
    package var currentScope: WindowCaptureScope? { pinned }
    package var currentTargetBounds: CGRect? { pinned?.bounds }
    package var currentGeneration: UInt64 { generation }
    package var currentLayoutRevision: UInt64 { layoutRevision }
    package var driverProvenance: String { windows.driverProvenance.rawValue }
    private let authorized: @MainActor () -> Bool
    private let lostConsent: @MainActor () -> Void
    let windows: WindowFacts

    package var metrics: FreshObservationMetrics {
        let cacheMetrics = output?.cache.metrics
        return FreshObservationMetrics(
            generation: generation,
            layoutRevision: layoutRevision,
            admittedCount: cacheMetrics?.admittedCount ?? 0,
            deduplicatedCount: cacheMetrics?.deduplicatedCount ?? 0,
            rateLimitedCount: cacheMetrics?.rateLimitedCount ?? 0,
            supersededCount: cacheMetrics?.supersededCount ?? 0,
            staleGenerationDroppedCount: cacheMetrics?.staleGenerationDroppedCount ?? 0,
            publishedCount: cacheMetrics?.publishedCount ?? 0,
            wakeupCount: (cacheMetrics?.wakeupCount ?? 0) + externalWakeupCount,
            layoutRecoveryCount: layoutRecoveryCount
        )
    }

    package init(
        target: DesktopTarget,
        config: CaptureEncodingConfig = CaptureEncodingConfig(minIntervalSeconds: 0.18),
        authorized: @escaping @MainActor () -> Bool,
        lostConsent: @escaping @MainActor () -> Void,
        windows: WindowFacts = .live
    ) {
        self.windows = windows
        self.target = target
        self.config = config
        self.authorized = authorized
        self.lostConsent = lostConsent
    }

    #if DEBUG
    /// Replaces the single-window screenshot in controller tests, which never capture the screen.
    var syntheticStill: (@MainActor () -> CGImage?)?

    private func publishSyntheticStill(_ image: CGImage?, scope: WindowCaptureScope) async -> FreshObservationOutcome {
        let hostTimestamp = LocalWindowObservation.now
        let request = generation, timestamp = Date().timeIntervalSince1970
        guard let image, let jpeg = await encoder.encode(image, config: config), let cache = output?.cache else {
            return makeOutcome(.unavailable, scope: scope, summary: "No synthetic still")
        }
        let still = CapturedObservationFrame(
            seq: nextSequence(), jpeg: jpeg, captureGeneration: request, scope: scope,
            sample: ScreenFramePipeline.lumaSample16x16(image), timestamp: timestamp,
            imageSizePx: ScreenFramePipeline.jpegPixelSize(image, maxDimension: config.maxDimensionPx))
        if cache.publishStill(still) {
            observePublication(still, time: hostTimestamp)
            emitWakeup(.freshSnapshot(still, layoutChanged: false))
        }
        guard isCurrent(still) else { return makeOutcome(.unavailable, scope: scope, summary: "Superseded") }
        return makeOutcome(.fresh, frame: still, summary: "Synthetic still")
    }
    #endif

    package func observationUpdates(checkStillEvery interval: Duration? = nil) -> AsyncStream<ObservationWakeup> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(4)) { continuation in
            if closed {
                continuation.finish()
                return
            }
            wakeupContinuations[id] = continuation
            // A quiet stream may never publish again. Wake only this subscriber,
            // without retaining a picture or capturing anything on the timer.
            let timer = interval.map { delay in
                Task { @MainActor [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: max(.milliseconds(500), delay)) } catch { return }
                        guard let sink = self?.wakeupContinuations[id] else { return }
                        sink.yield(.checkStill)
                    }
                }
            }
            continuation.onTermination = { [weak self] _ in
                timer?.cancel()
                Task { @MainActor [weak self] in
                    self?.wakeupContinuations.removeValue(forKey: id)
                }
            }
        }
    }

    private func emitWakeup(_ event: ObservationWakeup) {
        if case .invalidated = event {
            setPublishedFrame(false)
            localObservation.reset(.consentRevoked)
        }
        guard !wakeupContinuations.isEmpty else { return }
        externalWakeupCount += 1
        for continuation in wakeupContinuations.values {
            continuation.yield(event)
        }
    }

    package func close() {
        closed = true
        pause()
        for continuation in wakeupContinuations.values {
            continuation.finish()
        }
        wakeupContinuations.removeAll()
        finishMotionSubscribers()
    }

    package func pause() {
        consentRevision &+= 1
        disconnect()
    }

    /// A placement action may change the geometry, never the consented ID.
    package func prepareForPlacement() {
        pause()
        pinned = nil
    }

    private func disconnect() {
        setPublishedFrame(false)
        localObservation.reset(closed ? .stopRequested : .captureHeld(reason: .captureHeld))
        // A stopped cache must remain invalid even after its delegate is gone.
        generation &+= 1
        restart?.cancel()
        restart = nil
        output?.finish()
        output = nil
        consumer?.cancel()
        consumer = nil
        motionDelivery?.cancel()
        motionDelivery = nil
        watchdog?.cancel()
        watchdog = nil
        stream?.stopCapture(completionHandler: { _ in })
        stream = nil
    }

    /// Bind to one concrete window. Never replaces a window that is already bound.
    func pin(_ resolved: WindowCaptureScope) -> WindowCaptureScope? {
        guard resolved.windowID != 0, resolved.display != nil,
              windowID == nil || windowID == resolved.windowID,
              pinned == nil || pinned?.canRecoverLayout(to: resolved) == true else { return nil }
        windowID = resolved.windowID
        pinned = resolved
        guard case .unchanged = evaluateScope() else { return nil }
        return resolved
    }

    func evaluateScope() -> ScopeCheck {
        guard !closed, !Task.isCancelled, authorized(), windows.permitted(),
              let window = target.window else {
            return .invalid(.scopeRevoked)
        }
        guard let ax = windows.focused(target, window),
              ax.display != nil else {
            return .invalid(.windowAmbiguousOrMissing)
        }
        guard let pinned else {
            return .unchanged(ax)
        }
        guard let list = windows.listed(pinned.windowID),
              list.count == 1, let item = list.first,
              item[kCGWindowIsOnscreen as String] as? Bool == true,
              item[kCGWindowOwnerPID as String] as? Int32 == target.pid,
              item[kCGWindowNumber as String] as? UInt32 == pinned.windowID else {
            return .invalid(.windowAmbiguousOrMissing)
        }
        let title = item[kCGWindowName as String] as? String ?? ""
        guard WindowCaptureScope.allowsText(title) else {
            return .invalid(.secureControlDetected)
        }
        if ax.bounds == pinned.bounds && ax.display == pinned.display {
            return .unchanged(pinned)
        }
        let updated = WindowCaptureScope(
            pid: pinned.pid,
            bundle: pinned.bundle,
            windowID: pinned.windowID,
            bounds: ax.bounds,
            display: ax.display
        )
        guard pinned.canRecoverLayout(to: updated) else {
            return .invalid(.scopeRevoked)
        }
        return .layoutChanged(updated)
    }

    private func reviewedScope() -> WindowCaptureScope? {
        switch evaluateScope() {
        case .unchanged(let scope): return scope
        case .layoutChanged, .invalid: return nil
        }
    }

    package var consentIsCurrent: Bool {
        guard let pinned else { return false }
        return reviewedScope() == pinned
    }

    private func nextSequence() -> UInt32 {
        sequence &+= 1
        if sequence == 0 { sequence = 1 }
        return sequence
    }

    private func makeOutcome(
        _ status: FreshObservationOutcome.Status,
        frame: CapturedObservationFrame? = nil,
        scope: WindowCaptureScope? = nil,
        summary: String
    ) -> FreshObservationOutcome {
        FreshObservationOutcome(
            status: status,
            frame: frame,
            scope: scope ?? frame?.scope ?? pinned,
            generation: generation,
            layoutRevision: layoutRevision,
            freshness: frame?.freshness(layoutRevision: layoutRevision),
            metrics: metrics,
            evidenceSummary: summary
        )
    }

    private func recoverAndRestartStream(for updatedScope: WindowCaptureScope) {
        switch handleObservedLayoutChange(updatedScope).status {
        case .layoutRecovered:
            scheduleRestart(for: updatedScope)
        case .blocked(let reason):
            reject(reason: reason)
        default:
            reject(reason: .windowMoved)
        }
    }

    static func restartIsCurrent(expectedGeneration: UInt64, expectedConsent: UInt64,
                                 generation: UInt64, consent: UInt64, hasSource: Bool) -> Bool {
        expectedGeneration == generation && expectedConsent == consent && !hasSource
    }

    private func scheduleRestart(for scope: WindowCaptureScope) {
        let request = generation
        let consent = consentRevision
        // Consumer/watchdog callers have just been cancelled by disconnect().
        restart = Task { @MainActor [weak self] in
            let window = try? await LiveScreenCapturer.resolve(scope: scope, privacy: CapturePrivacyFilter())
            guard let self, !Task.isCancelled, !self.closed, self.pinned == scope,
                  Self.restartIsCurrent(expectedGeneration: request, expectedConsent: consent,
                                        generation: self.generation, consent: self.consentRevision,
                                        hasSource: self.output != nil || self.stream != nil) else { return }
            self.restart = nil
            switch self.evaluateScope() {
            case .unchanged(let current) where current == scope: break
            case .layoutChanged(let updated):
                self.recoverAndRestartStream(for: updated)
                return
            case .invalid(let reason):
                self.reject(reason: reason)
                return
            default: return
            }
            guard let window else {
                self.reject(reason: .windowAmbiguousOrMissing)
                return
            }
            do { try self.start(window: window, scope: scope) }
            catch { self.reject(reason: .windowAmbiguousOrMissing) }
        }
    }

    /// Transitions the stream to recovered geometry for the exact same consented window ID without broadening.
    /// Advances `generation` and `layoutRevision`, retires stale frames, and emits `.layoutRecovered`.
    @discardableResult
    package func handleObservedLayoutChange(
        _ updatedScope: WindowCaptureScope,
        now: Double = Date().timeIntervalSince1970
    ) -> FreshObservationOutcome {
        guard !closed else {
            return makeOutcome(.blocked(.scopeRevoked), scope: nil, summary: "Layout recovery rejected: stream is closed")
        }
        if let existing = pinned, !existing.canRecoverLayout(to: updatedScope) {
            emitWakeup(.invalidated(reason: .scopeRevoked, generation: generation))
            return makeOutcome(.blocked(.scopeRevoked), scope: existing, summary: "Layout recovery rejected: candidate broadened beyond consented window")
        }
        guard updatedScope.windowID != 0, updatedScope.display != nil else {
            return makeOutcome(.blocked(.windowAmbiguousOrMissing), summary: "Layout recovery rejected: missing concrete windowID or display")
        }
        guard recoveryBudget.consume(now: now) else {
            emitWakeup(.invalidated(reason: .windowMoved, generation: generation))
            return makeOutcome(.blocked(.windowMoved), summary: "Layout recovery budget exhausted")
        }

        disconnect()
        windowID = updatedScope.windowID
        pinned = updatedScope
        layoutRevision &+= 1
        layoutRecoveryCount += 1
        emitWakeup(.layoutRecovered(scope: updatedScope, generation: generation, layoutRevision: layoutRevision))

        return makeOutcome(
            .layoutRecovered,
            scope: updatedScope,
            summary: "Recovered same-window layout rev \(layoutRevision) gen \(generation) wid \(updatedScope.windowID)"
        )
    }

    package func recoverLayoutIfSameWindow() async -> FreshObservationOutcome {
        switch evaluateScope() {
        case .unchanged(let scope):
            return makeOutcome(.cached, frame: latest(), scope: scope, summary: "Layout unchanged for wid \(scope.windowID)")
        case .layoutChanged(let updated):
            let outcome = handleObservedLayoutChange(updated)
            guard case .layoutRecovered = outcome.status else {
                reject(reason: .windowMoved)
                return outcome
            }
            scheduleRestart(for: updated)
            return outcome
        case .invalid(let reason):
            reject(reason: reason)
            return makeOutcome(.blocked(reason), summary: "Layout invalidation: \(reason.rawValue)")
        }
    }

    /// Receives samples for the current generation, whatever produces them.
    func makeOutput(for scope: WindowCaptureScope) -> WindowStreamOutput {
        let sourceGeneration = generation
        let sourceConsent = consentRevision
        let motion = WindowStreamOutput.motionQueue()
        let cache = WindowFrameCache(
            scope: scope,
            generation: sourceGeneration,
            layoutRevision: layoutRevision,
            dedupThreshold: 0.008,
            localizedCellDeltaThreshold: 20,
            minLocalizedChangedCells: 4,
            onMotion: { motion.continuation.yield($0) }
        )
        return WindowStreamOutput(cache: cache, motion: motion) { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleStreamInterruption(generation: sourceGeneration, consent: sourceConsent)
            }
        }
    }

    private func start(window: SCWindow, scope: WindowCaptureScope) throws {
        let sink = makeOutput(for: scope)
        let settings = LiveScreenCapturer.configuration(scope: scope, maxDimension: config.maxDimensionPx)
        settings.pixelFormat = kCVPixelFormatType_32BGRA
        settings.queueDepth = 3
        settings.minimumFrameInterval = CMTime(seconds: config.minIntervalSeconds, preferredTimescale: 600)
        let source = SCStream(filter: SCContentFilter(desktopIndependentWindow: window),
                              configuration: settings, delegate: sink)
        try source.addStreamOutput(sink, type: .screen,
                                   sampleHandlerQueue: DispatchQueue(label: "canopy.window.frames", qos: .utility))
        stream = source
        deliver(from: sink, scope: scope)
        source.startCapture { error in
            if error != nil {
                sink.interrupt()
            } else if sink.cache.stopped {
                source.stopCapture(completionHandler: { _ in })
            }
        }
    }

    /// Encode and publish what the output receives, and keep checking consent and the window.
    func deliver(from sink: WindowStreamOutput, scope: WindowCaptureScope) {
        let cache = sink.cache
        output = sink
        localObservation.attach(generation: cache.generation, revision: layoutRevision)
        let expectedLayoutRevision = layoutRevision
        deliverMotion(sink.motion, from: cache)
        consumer = Task { [weak self] in
            for await sample in sink.channel.stream {
                guard let self, self.output === sink, !Task.isCancelled, !cache.stopped else { break }
                let scopeCheck = self.evaluateScope()
                switch scopeCheck {
                case .unchanged(let activeScope) where activeScope == scope:
                    break
                case .layoutChanged(let updatedScope):
                    self.recoverAndRestartStream(for: updatedScope)
                    return
                case .invalid(let reason):
                    self.reject(reason: reason)
                    return
                default:
                    self.reject(reason: .windowMoved)
                    return
                }
                guard let jpeg = await self.encoder.encode(sample.image, config: self.config) else {
                    sink.interrupt()
                    return
                }
                guard self.output === sink, !Task.isCancelled else { return }
                let frame = CapturedObservationFrame(
                    seq: self.nextSequence(),
                    jpeg: jpeg,
                    captureGeneration: cache.generation,
                    scope: scope,
                    sample: sample.sample,
                    timestamp: sample.timestamp,
                    imageSizePx: ScreenFramePipeline.jpegPixelSize(sample.image, maxDimension: self.config.maxDimensionPx)
                )
                if cache.publish(frame) {
                    self.observePublication(frame, time: sample.hostTimestamp)
                    self.emitWakeup(.freshSnapshot(frame, layoutChanged: self.layoutRevision != expectedLayoutRevision))
                }
            }
        }
        // Static windows may produce no further complete samples.
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.output === sink, !Task.isCancelled else { return }
                switch self.evaluateScope() {
                case .unchanged(let activeScope) where activeScope == scope:
                    continue
                case .layoutChanged(let updatedScope):
                    self.recoverAndRestartStream(for: updatedScope)
                    return
                case .invalid(let reason):
                    self.reject(reason: reason)
                    return
                default:
                    self.reject(reason: .windowMoved)
                    return
                }
            }
        }
    }

    private func handleStreamInterruption(generation source: UInt64, consent: UInt64) {
        guard !closed, !Task.isCancelled, source == generation, consent == consentRevision,
              output?.cache.generation == source else { return }
        switch evaluateScope() {
        case .unchanged(let current) where recoveryBudget.consume(now: Date().timeIntervalSince1970):
            disconnect()
            layoutRevision &+= 1
            layoutRecoveryCount += 1
            emitWakeup(.layoutRecovered(scope: current, generation: generation, layoutRevision: layoutRevision))
            scheduleRestart(for: current)
        case .layoutChanged(let updated):
            recoverAndRestartStream(for: updated)
        case .invalid(let reason):
            reject(reason: reason)
        default:
            reject(reason: .windowAmbiguousOrMissing)
        }
    }

    private func reject(reason: CaptureInvalidationReason = .scopeRevoked) {
        emitWakeup(.invalidated(reason: reason, generation: generation))
        close()
        lostConsent()
    }

    package func latest(since: Double = 0) -> CapturedObservationFrame? {
        output?.cache.latest(now: Date().timeIntervalSince1970, since: since)
    }

    /// A recovered source cannot validate the previous observation, even
    /// before the first JPEG from the new generation has been published.
    package func owns(_ probe: WindowPlanProbe) -> Bool {
        !closed && generation == probe.generation && layoutRevision == probe.layoutRevision && output?.cache.stopped != true
    }

    /// Drop the expired baseline before asking for a new pair. A later
    /// publication may already have arrived during the metadata send.
    package func retireExpiredFrame(_ frame: CapturedObservationFrame, read: UUID? = nil) {
        let age = frame.freshness()
        guard age.ageSeconds > age.maxAgeSeconds, frame.captureGeneration == generation,
              frame.scope == pinned, read == nil || latestRead?.id == read,
              localObservation.discardPublication(sequence: frame.seq,
                  expiredReadStarted: read == nil ? nil : latestRead?.started) else { return }
        latestRead = nil
    }

    package func takePreSettleRecovery(_ frame: CapturedObservationFrame) -> Bool {
        guard !closed, !hasPendingLocalNotice, isCurrent(frame), latest()?.seq == frame.seq else { return false }
        return localObservation.takePreSettleRecovery(sequence: frame.seq, consent: consentRevision)
    }

    package func confirmedLocalChange(_ frame: CapturedObservationFrame) -> Bool {
        isCurrent(frame) && !hasPendingLocalNotice && localObservation.confirmedChange(sequence: frame.seq)
    }

    /// The replacement must be captured after retirement and paired with its own AX read.
    package func retirePendingComparison(sequence: UInt32) {
        guard !closed, consentIsCurrent else { return }
        // An own-action notice predating the advisory read may still be pending.
        // Leave it pending until the replacement passes its own AX check.
        if hasPendingLocalNotice {
            guard let read = latestRead, hasPriorActionNotice(for: read.id) else { return }
        }
        if let frame = latest(), frame.seq >= sequence, isCurrent(frame),
           localObservation.takePreSettleRecovery(sequence: frame.seq, consent: consentRevision) {
            localObservation.discardEvidence(through: LocalWindowObservation.now)
        } else {
            guard localObservation.retirePendingComparison(sequence: sequence) else { return }
        }
        latestRead = nil
    }

    package func retireSupersededPlan(_ probe: WindowPlanProbe) {
        guard owns(probe), hasPixelConflict(with: probe) else { return }
        latestRead = nil
        localObservation.discardEvidence(through: LocalWindowObservation.now)
    }

    package func allowsPlan(_ probe: WindowPlanProbe) -> Bool {
        guard consentIsCurrent, owns(probe) else { return false }
        return !hasPixelConflict(with: probe)
    }

    package func hasPixelConflict(with probe: WindowPlanProbe) -> Bool {
        output?.cache.conflicts(with: probe) == true
    }

    /// The pixels seen most recently differ from the approved image.
    func hasNewerPixels(than selection: VisualFrameBinding) -> Bool {
        guard consentIsCurrent, let now = output?.cache.latestPixels(now: Date().timeIntervalSince1970) else { return false }
        return now.timestamp > selection.timestamp && now.sample != selection.sample
    }

    func matches(_ selection: VisualFrameBinding, exactRevision: Bool = false) -> Bool {
        guard consentIsCurrent, !closed, pinned == selection.scope,
              generation == selection.captureGeneration, layoutRevision == selection.layoutRevision,
              let cache = output?.cache else { return false }
        return cache.matches(selection, now: Date().timeIntervalSince1970, exactRevision: exactRevision)
    }

    package func inspectObservedPixels(_ probe: inout WindowPlanProbe,
                                       fallback: CapturedObservationFrame?) -> Bool {
        if let pixels = output?.cache.latestPixels(now: Date().timeIntervalSince1970) {
            return probe.inspect(sample: pixels.sample, at: pixels.timestamp)
        }
        return probe.inspect(fallback, currentLayoutRevision: layoutRevision)
    }

    package func isCurrent(_ frame: CapturedObservationFrame) -> Bool {
        // The AX walk can take hundreds of milliseconds. Read the clock and
        // the concurrent output queue only AFTER it completes.
        guard consentIsCurrent, frame.scope == pinned else { return false }
        return Self.isFresh(frame, generation: generation, cache: output?.cache,
                            now: Date().timeIntervalSince1970)
    }

    static func isFresh(_ frame: CapturedObservationFrame, generation: UInt64,
                        cache: WindowFrameCache?, now: Double) -> Bool {
        let age = now - frame.timestamp
        return generation == frame.captureGeneration && age >= 0 &&
            age <= WindowFrameCache.maxAge && cache?.supersedes(frame) != true
    }

    /// One post-consent still. No cache lookup, publication, encoding, restart or scope recovery.
    /// Only its validated window geometry reaches the synchronous accessibility check.
    package func checkMotionStill(until expiry: ContinuousClock.Instant, current: @MainActor () -> Bool,
                                  check: @MainActor (CGRect) -> Bool) async -> Bool {
        guard let scope = pinned, scope.windowID != 0, isStreaming else { return false }
        let settings = LiveScreenCapturer.configuration(scope: scope, maxDimension: config.maxDimensionPx)
        let deadline = min(expiry, ContinuousClock.now + .seconds(WindowFrameCache.maxAge))
        func valid() -> Bool {
            MotionComparison.bounded(until: deadline) {
                guard let limit = MotionComparison.deadline else { return false }
                return !Task.isCancelled && .now < limit && reviewedScope() == scope && current() && .now < limit
            }
        }
        guard valid() else { return false }
        func verify(_ image: CGImage?) -> Bool {
            guard let image, image.width == settings.width, image.height == settings.height else { return false }
            return MotionComparison.bounded(until: deadline) {
                valid() && check(scope.bounds) && valid()
            }
        }
        #if DEBUG
        if let syntheticStill { return verify(syntheticStill()) }
        #endif
        guard let resolved = try? await LiveScreenCapturer.resolveWithDisplay(scope: scope, privacy: CapturePrivacyFilter()),
              resolved.window.windowID == scope.windowID, resolved.window.frame == scope.bounds,
              resolved.display == scope.display, valid() else { return false }
        let image = try? await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: resolved.window), configuration: settings)
        return verify(image)
    }

    /// Event-driven fresh scoped snapshot acquisition: returns an already-fresh frame,
    /// awaits an immediate stream publication without sleep polling, or captures a
    /// verified single-window still fallback if the stream is cold or static.
    package func awaitFreshFrame(
        since: Double = 0,
        timeout: Duration = .milliseconds(450)
    ) async throws -> CapturedObservationFrame? {
        try await observeFreshFrame(since: since, timeout: timeout).frame
    }

    package func observeFreshFrame(
        since: Double = 0,
        timeout: Duration = .milliseconds(450)
    ) async throws -> FreshObservationOutcome {
        try await observeFreshFrame(since: since, timeout: timeout, canReacquire: true)
    }

    static func canReacquireAfterRestart(allowed: Bool, previousGeneration: UInt64, generation: UInt64,
                                         previousConsent: UInt64, consent: UInt64,
                                         sameScope: @autoclosure () -> Bool) -> Bool {
        allowed && previousGeneration != generation && previousConsent == consent && sameScope()
    }

    private func observeFreshFrame(since: Double, timeout: Duration, canReacquire: Bool) async throws
        -> FreshObservationOutcome {
        let scope: WindowCaptureScope
        var recoveredDuringCheck = false
        switch evaluateScope() {
        case .unchanged(let active):
            scope = active
        case .layoutChanged(let updated):
            let rec = handleObservedLayoutChange(updated)
            guard case .layoutRecovered = rec.status else { return rec }
            scope = updated
            recoveredDuringCheck = true
        case .invalid(let reason):
            // An individual cancelled read does not retire a healthy source.
            if !Task.isCancelled { setPublishedFrame(false) }
            return FreshObservationOutcome(
                status: .blocked(reason),
                frame: nil,
                scope: pinned,
                generation: generation,
                layoutRevision: layoutRevision,
                freshness: nil,
                metrics: metrics,
                evidenceSummary: "Observation blocked: \(reason.rawValue)"
            )
        }

        if !recoveredDuringCheck, let cached = latest(since: since), isCurrent(cached) {
            return FreshObservationOutcome(
                status: .cached,
                frame: cached,
                scope: cached.scope,
                generation: generation,
                layoutRevision: layoutRevision,
                freshness: cached.freshness(layoutRevision: layoutRevision),
                metrics: metrics,
                evidenceSummary: "Cached fresh frame seq=\(cached.seq) gen=\(generation) wid=\(cached.scope.windowID)"
            )
        }

        #if DEBUG
        if let syntheticStill { return await publishSyntheticStill(syntheticStill(), scope: scope) }
        #endif
        let consent = consentRevision
        let selectionGeneration = generation
        func restartAllowsReacquisition(for expectedScope: WindowCaptureScope) -> Bool {
            Self.canReacquireAfterRestart(allowed: canReacquire, previousGeneration: selectionGeneration,
                generation: generation, previousConsent: consent, consent: consentRevision,
                sameScope: expectedScope.windowID != 0 && reviewedScope() == expectedScope)
        }

        let lookup: (window: SCWindow, display: DisplayGeometry?)?
        do {
            lookup = try await LiveScreenCapturer.resolveWithDisplay(scope: scope, privacy: CapturePrivacyFilter())
        } catch {
            if restartAllowsReacquisition(for: scope) {
                return try await observeFreshFrame(since: since, timeout: .zero, canReacquire: false)
            }
            throw error
        }
        // A lookup suspended during source retirement belongs to the old generation.
        if restartAllowsReacquisition(for: scope) {
            return try await observeFreshFrame(since: since, timeout: .zero, canReacquire: false)
        }
        guard let resolvedWindow = lookup,
              !Task.isCancelled, consent == consentRevision, selectionGeneration == generation else {
            return FreshObservationOutcome(
                status: .unavailable,
                frame: nil,
                scope: scope,
                generation: generation,
                layoutRevision: layoutRevision,
                freshness: nil,
                metrics: metrics,
                evidenceSummary: "Window resolution cancelled or unavailable"
            )
        }
        let resolvedDisplay = resolvedWindow.display ?? scope.display
        let resolved = WindowCaptureScope(
            pid: scope.pid,
            bundle: scope.bundle,
            windowID: resolvedWindow.window.windowID,
            bounds: scope.bounds,
            display: resolvedDisplay
        )
        guard resolved.windowID != 0, resolved.display != nil else {
            return FreshObservationOutcome(
                status: .blocked(.windowAmbiguousOrMissing),
                frame: nil,
                scope: scope,
                generation: generation,
                layoutRevision: layoutRevision,
                freshness: nil,
                metrics: metrics,
                evidenceSummary: "Window missing concrete windowID or display"
            )
        }
        guard windowID == nil || windowID == resolved.windowID,
              pinned == nil || pinned?.canRecoverLayout(to: resolved) == true else {
            return FreshObservationOutcome(
                status: .blocked(.scopeRevoked),
                frame: nil,
                scope: pinned,
                generation: generation,
                layoutRevision: layoutRevision,
                freshness: nil,
                metrics: metrics,
                evidenceSummary: "Window identity drifted from pinned consent"
            )
        }
        windowID = resolved.windowID
        pinned = resolved
        guard case .unchanged = evaluateScope() else {
            return FreshObservationOutcome(
                status: .blocked(.windowMoved),
                frame: nil,
                scope: resolved,
                generation: generation,
                layoutRevision: layoutRevision,
                freshness: nil,
                metrics: metrics,
                evidenceSummary: "Scope changed during resolution"
            )
        }

        if stream == nil {
            try? start(window: resolvedWindow.window, scope: resolved)
        }
        if let cache = output?.cache {
            let now = Date().timeIntervalSince1970
            if let streamed = await cache.awaitFreshFrame(since: since, now: now, timeout: min(timeout, .milliseconds(160))),
               consent == consentRevision, isCurrent(streamed) {
                return FreshObservationOutcome(
                    status: recoveredDuringCheck ? .layoutRecovered : .fresh,
                    frame: streamed,
                    scope: streamed.scope,
                    generation: generation,
                    layoutRevision: layoutRevision,
                    freshness: streamed.freshness(layoutRevision: layoutRevision),
                    metrics: metrics,
                    evidenceSummary: "Streamed fresh frame seq=\(streamed.seq) gen=\(generation) wid=\(streamed.scope.windowID)"
                )
            }
        }

        if restartAllowsReacquisition(for: resolved) {
            // The retired source's waiter may resume after the replacement is
            // scheduled. Reacquire once without waiting on a second stream.
            return try await observeFreshFrame(since: since, timeout: .zero, canReacquire: false)
        }
        guard consentRevision == consent, selectionGeneration == generation, reviewedScope() == resolved else {
            return FreshObservationOutcome(
                status: .unavailable,
                frame: nil,
                scope: resolved,
                generation: generation,
                layoutRevision: layoutRevision,
                freshness: nil,
                metrics: metrics,
                evidenceSummary: "Consent invalidated before still fallback"
            )
        }

        let request = generation
        let hostTimestamp = LocalWindowObservation.now
        let timestamp = Date().timeIntervalSince1970
        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: resolvedWindow.window),
                configuration: LiveScreenCapturer.configuration(scope: resolved, maxDimension: config.maxDimensionPx)
            )
        } catch {
            if restartAllowsReacquisition(for: resolved) {
                return try await observeFreshFrame(since: since, timeout: .zero, canReacquire: false)
            }
            throw error
        }
        let jpeg = request == generation && consentRevision == consent && reviewedScope() == resolved
            ? await encoder.encode(image, config: config) : nil
        if restartAllowsReacquisition(for: resolved) {
            return try await observeFreshFrame(since: since, timeout: .zero, canReacquire: false)
        }
        guard let jpeg,
              request == generation, consentRevision == consent, reviewedScope() == resolved else {
            return FreshObservationOutcome(
                status: .blocked(.staleGeneration),
                frame: nil,
                scope: resolved,
                generation: generation,
                layoutRevision: layoutRevision,
                freshness: nil,
                metrics: metrics,
                evidenceSummary: "Still frame retired by generation change"
            )
        }
        if let streamed = latest(since: max(since, timestamp)), isCurrent(streamed) {
            return FreshObservationOutcome(
                status: .fresh,
                frame: streamed,
                scope: streamed.scope,
                generation: generation,
                layoutRevision: layoutRevision,
                freshness: streamed.freshness(layoutRevision: layoutRevision),
                metrics: metrics,
                evidenceSummary: "Streamed fresh frame seq=\(streamed.seq) gen=\(generation)"
            )
        }
        guard timestamp >= since else {
            return FreshObservationOutcome(
                status: .unavailable,
                frame: nil,
                scope: resolved,
                generation: generation,
                layoutRevision: layoutRevision,
                freshness: nil,
                metrics: metrics,
                evidenceSummary: "Frame timestamp precedes requested cutoff"
            )
        }
        let still = CapturedObservationFrame(
            seq: nextSequence(),
            jpeg: jpeg,
            captureGeneration: request,
            scope: resolved,
            sample: ScreenFramePipeline.lumaSample16x16(image),
            timestamp: timestamp,
            imageSizePx: ScreenFramePipeline.jpegPixelSize(image, maxDimension: config.maxDimensionPx)
        )
        guard let cache = output?.cache else {
            return FreshObservationOutcome(
                status: recoveredDuringCheck ? .layoutRecovered : .fresh,
                frame: still,
                scope: still.scope,
                generation: generation,
                layoutRevision: layoutRevision,
                freshness: still.freshness(layoutRevision: layoutRevision),
                metrics: metrics,
                evidenceSummary: "Still fresh frame seq=\(still.seq) gen=\(generation) wid=\(still.scope.windowID)"
            )
        }
        if cache.publishStill(still) {
            observePublication(still, time: hostTimestamp)
            emitWakeup(.freshSnapshot(still, layoutChanged: recoveredDuringCheck))
        }
        // A newer sample may already own the watermark while its JPEG is in
        // flight. Give that publication a short chance to satisfy this cutoff.
        let published = await cache.awaitFreshFrame(
            since: timestamp, now: Date().timeIntervalSince1970, timeout: .milliseconds(160)
        )
        if restartAllowsReacquisition(for: resolved) {
            return try await observeFreshFrame(since: since, timeout: .zero, canReacquire: false)
        }
        guard !Task.isCancelled, consentRevision == consent, request == generation,
              let published, isCurrent(published) else {
            return makeOutcome(.unavailable, scope: resolved, summary: "Still frame superseded before publication")
        }
        return FreshObservationOutcome(
            status: recoveredDuringCheck ? .layoutRecovered : .fresh,
            frame: published,
            scope: published.scope,
            generation: generation,
            layoutRevision: layoutRevision,
            freshness: published.freshness(layoutRevision: layoutRevision),
            metrics: metrics,
            evidenceSummary: "Still fresh frame seq=\(published.seq) gen=\(generation) wid=\(published.scope.windowID)"
        )
    }

    /// Select before crawling AX. A cold, expired or failed stream may use
    /// only the same reviewed single window, never a display or another match.
    package func frame(since: Double = 0) async throws -> CapturedObservationFrame? {
        try await awaitFreshFrame(since: since, timeout: .milliseconds(200))
    }
}
