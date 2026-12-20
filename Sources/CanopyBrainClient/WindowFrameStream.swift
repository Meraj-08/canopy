import Foundation
import VideoToolbox
import os
@preconcurrency import ScreenCaptureKit

/// One stream lifetime. The output queue can invalidate a selection even while
/// the main actor is scanning AX. No lock spans AX, compression or socket I/O.
final class WindowFrameCache: Sendable {
    private struct State {
        var stopped = false
        var newest = -Double.infinity
        var sample: [UInt8] = []
        var latest: CapturedObservationFrame?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    let scope: WindowCaptureScope
    let generation: UInt64
    static let maxAge = 1.5

    init(scope: WindowCaptureScope, generation: UInt64) {
        self.scope = scope
        self.generation = generation
    }

    var stopped: Bool { state.withLock { $0.stopped } }

    func stop() {
        state.withLock {
            $0.stopped = true
            $0.sample = []
            $0.latest = nil
        }
    }

    /// Retire old pixels at admission, before asynchronous compression.
    func admit(timestamp: Double, sample: [UInt8], now: Double) -> Bool {
        state.withLock {
            guard !$0.stopped, timestamp.isFinite, timestamp > $0.newest,
                  timestamp <= now, sample.count == 256 else { return false }
            $0.newest = timestamp
            $0.sample = sample
            if let previous = $0.latest, previous.sample == sample,
               now - previous.timestamp <= Self.maxAge { return false }
            $0.latest = nil
            return now - timestamp <= Self.maxAge
        }
    }

    func publish(_ frame: CapturedObservationFrame) {
        state.withLock {
            guard !$0.stopped, frame.timestamp == $0.newest,
                  frame.scope == scope, frame.captureGeneration == generation,
                  frame.seq != 0, !frame.jpeg.isEmpty else { return }
            $0.latest = frame
        }
    }

    /// A verification still advances the same watermark as the stream.
    /// Never restore a pre-write JPEG on a subsequent turn with no cutoff.
    func publishStill(_ frame: CapturedObservationFrame) {
        state.withLock {
            guard !$0.stopped, frame.scope == scope, frame.captureGeneration == generation,
                  frame.seq != 0, !frame.jpeg.isEmpty, frame.sample.count == 256,
                  frame.timestamp.isFinite, frame.timestamp > ($0.latest?.timestamp ?? -.infinity),
                  frame.timestamp > $0.newest || $0.sample == frame.sample else { return }
            $0.newest = max($0.newest, frame.timestamp)
            $0.sample = frame.sample
            $0.latest = frame
        }
    }

    func latest(now: Double, since: Double = 0) -> CapturedObservationFrame? {
        state.withLock {
            guard let frame = $0.latest, frame.timestamp >= since, frame.timestamp <= now,
                  now - frame.timestamp <= Self.maxAge else { return nil }
            return frame
        }
    }

    func conflicts(with probe: WindowPlanProbe) -> Bool {
        state.withLock {
            $0.stopped || generation != probe.generation || probe.differs(sample: $0.sample, at: $0.newest)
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
    let timestamp: Double
    let sample: [UInt8]
}

/// Only the serial SCStream output queue converts surfaces. Never enqueue one
/// task per callback or retain a sample buffer while AX or JPEG work runs.
final class WindowStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    let cache: WindowFrameCache
    let channel = AsyncStream.makeStream(of: WindowSample.self, bufferingPolicy: .bufferingNewest(1))

    init(cache: WindowFrameCache) { self.cache = cache }

    func finish() {
        cache.stop()
        channel.continuation.finish()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { finish() }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !cache.stopped else { return }
        guard buffer.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else {
            finish()
            return
        }
        let age = CMClockGetTime(CMClockGetHostTimeClock()).seconds - buffer.presentationTimeStamp.seconds
        receive(status: status, pixels: buffer.imageBuffer, age: age, now: Date().timeIntervalSince1970)
    }

    func receive(status: SCFrameStatus, pixels: CVPixelBuffer?, age: Double, now: Double) {
        guard !cache.stopped, status != .idle, status != .started else { return }
        guard status == .complete, let pixels, age.isFinite, age >= 0 else { finish(); return }
        var converted: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &converted) == noErr,
              let image = converted else { finish(); return }
        let sample = ScreenFramePipeline.lumaSample16x16(image)
        let timestamp = now - age
        guard cache.admit(timestamp: timestamp, sample: sample, now: now) else { return }
        channel.continuation.yield(WindowSample(image: image, timestamp: timestamp, sample: sample))
    }
}

private actor WindowJPEGEncoder {
    func encode(_ image: CGImage, config: CaptureEncodingConfig) -> Data? {
        ScreenFramePipeline.encodeJPEG(image, maxDimension: config.maxDimensionPx, quality: config.jpegQuality)
    }
}

/// A single opt-in owns exactly one AX window, and after resolution exactly
/// one WindowServer ID. Closing this object permanently retires that consent.
@MainActor
package final class WindowFrameStream {
    package let target: DesktopTarget
    private let config = CaptureEncodingConfig()
    private let encoder = WindowJPEGEncoder()
    private var stream: SCStream?
    private var output: WindowStreamOutput?
    private var consumer: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var consentRevision: UInt64 = 0
    private var sequence: UInt32 = 0
    private var closed = false
    private var pinned: WindowCaptureScope?
    private var windowID: UInt32?
    package var isStreaming: Bool { output?.cache.stopped == false }
    private let authorized: @MainActor () -> Bool
    private let lostConsent: @MainActor () -> Void

    package init(target: DesktopTarget, authorized: @escaping @MainActor () -> Bool,
                 lostConsent: @escaping @MainActor () -> Void) {
        self.target = target
        self.authorized = authorized
        self.lostConsent = lostConsent
    }

    package func close() {
        closed = true
        pause()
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
        // A stopped cache must remain invalid even after its delegate is gone.
        generation &+= 1
        output?.finish()
        output = nil
        consumer?.cancel()
        consumer = nil
        watchdog?.cancel()
        watchdog = nil
        stream?.stopCapture(completionHandler: { _ in })
        stream = nil
    }

    private func reviewedScope() -> WindowCaptureScope? {
        guard !closed, !Task.isCancelled, authorized(), CGPreflightScreenCaptureAccess(), let window = target.window,
              let ax = WindowCaptureScope.focused(pid: target.pid, bundle: target.bundle, observedWindow: window),
              ax.display != nil else { return nil }
        guard let pinned else { return ax }
        guard ax.bounds == pinned.bounds, ax.display == pinned.display,
              let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, pinned.windowID) as? [[String: Any]],
              list.count == 1, let item = list.first,
              item[kCGWindowIsOnscreen as String] as? Bool == true,
              item[kCGWindowOwnerPID as String] as? Int32 == target.pid,
              item[kCGWindowNumber as String] as? UInt32 == pinned.windowID,
              WindowCaptureScope.allowsText(item[kCGWindowName as String] as? String ?? "") else { return nil }
        return pinned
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

    private func start(window: SCWindow, scope: WindowCaptureScope) throws {
        let cache = WindowFrameCache(scope: scope, generation: generation)
        let sink = WindowStreamOutput(cache: cache)
        let settings = LiveScreenCapturer.configuration(scope: scope, maxDimension: config.maxDimensionPx)
        settings.pixelFormat = kCVPixelFormatType_32BGRA
        settings.queueDepth = 3
        settings.minimumFrameInterval = CMTime(seconds: config.minIntervalSeconds, preferredTimescale: 600)
        let source = SCStream(filter: SCContentFilter(desktopIndependentWindow: window),
                              configuration: settings, delegate: sink)
        try source.addStreamOutput(sink, type: .screen,
                                   sampleHandlerQueue: DispatchQueue(label: "canopy.window.frames", qos: .utility))
        stream = source
        output = sink
        consumer = Task { [weak self] in
            for await sample in sink.channel.stream {
                guard let self, self.output === sink, !Task.isCancelled, !cache.stopped else { break }
                guard self.reviewedScope() == scope else { self.reject(); return }
                guard let jpeg = await self.encoder.encode(sample.image, config: self.config) else {
                    sink.finish()
                    break
                }
                guard self.output === sink, !Task.isCancelled else { return }
                cache.publish(.init(seq: self.nextSequence(), jpeg: jpeg, captureGeneration: cache.generation,
                                    scope: scope, sample: sample.sample, timestamp: sample.timestamp))
            }
            if let self, self.output === sink { self.disconnect() }
        }
        // Static windows may produce no further complete samples.
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.output === sink, !Task.isCancelled else { return }
                guard self.reviewedScope() == scope else { self.reject(); return }
            }
        }
        source.startCapture { error in
            if error != nil { sink.finish() }
            else if cache.stopped { source.stopCapture(completionHandler: { _ in }) }
        }
    }

    private func reject() {
        close()
        lostConsent()
    }

    package func latest(since: Double = 0) -> CapturedObservationFrame? {
        output?.cache.latest(now: Date().timeIntervalSince1970, since: since)
    }

    /// A recovered source cannot validate the previous observation, even
    /// before the first JPEG from the new generation has been published.
    package func owns(_ probe: WindowPlanProbe) -> Bool {
        !closed && generation == probe.generation && output?.cache.stopped != true
    }

    package func allowsPlan(_ probe: WindowPlanProbe) -> Bool {
        guard consentIsCurrent, owns(probe) else { return false }
        return output?.cache.conflicts(with: probe) != true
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

    /// Select before crawling AX. A cold, expired or failed stream may use
    /// only the same reviewed single window, never a display or another match.
    package func frame(since: Double = 0) async throws -> CapturedObservationFrame? {
        guard let scope = reviewedScope() else { return nil }
        if let frame = latest(since: since) { return frame }
        let consent = consentRevision
        guard let window = try await LiveScreenCapturer.resolve(scope: scope, privacy: CapturePrivacyFilter()),
              !Task.isCancelled, consent == consentRevision, reviewedScope() == scope else { return nil }
        let resolved = WindowCaptureScope(pid: scope.pid, bundle: scope.bundle, windowID: window.windowID,
                                          bounds: scope.bounds, display: scope.display)
        guard windowID == nil || windowID == resolved.windowID,
              pinned == nil || pinned == resolved else { return nil }
        windowID = resolved.windowID
        pinned = resolved
        guard reviewedScope() == resolved else { return nil }
        if stream == nil {
            try? start(window: window, scope: resolved)
            // Bounded cold start only. A failed start can still use a reviewed still.
            for _ in 0..<10 where isStreaming {
                if let frame = latest(since: since) { return frame }
                try await Task.sleep(for: .milliseconds(20))
                guard consentRevision == consent else { return nil }
            }
        }
        if let frame = latest(since: since) { return frame }
        guard consentRevision == consent, reviewedScope() == resolved else { return nil }
        let request = generation
        let timestamp = Date().timeIntervalSince1970
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: window),
            configuration: LiveScreenCapturer.configuration(scope: resolved, maxDimension: config.maxDimensionPx))
        guard request == generation, !Task.isCancelled, reviewedScope() == resolved,
              let jpeg = await encoder.encode(image, config: config),
              request == generation, !Task.isCancelled else { return nil }
        if let frame = latest(since: max(since, timestamp)) { return frame }
        guard timestamp >= since else { return nil }
        let still = CapturedObservationFrame(seq: nextSequence(), jpeg: jpeg, captureGeneration: request,
                                             scope: resolved, sample: ScreenFramePipeline.lumaSample16x16(image),
                                             timestamp: timestamp)
        guard let cache = output?.cache else { return still }
        cache.publishStill(still)
        return latest(since: timestamp)
    }
}
