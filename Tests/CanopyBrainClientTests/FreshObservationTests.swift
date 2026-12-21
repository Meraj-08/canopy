import ApplicationServices
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import Testing
@testable import CanopyBrainClient

@Suite("Fresh observation, deduplication, backpressure, and Photoshop layout recovery")
struct FreshObservationTests {
    private let retinaDisplay = DisplayGeometry(id: 1, widthPt: 1512, heightPt: 982, scale: 2.0, originX: 0, originY: 0)
    private let externalDisplay = DisplayGeometry(id: 2, widthPt: 2560, heightPt: 1440, scale: 1.5, originX: 1512, originY: -458)
    private let photoshopBundle = "com.adobe.Photoshop"

    private var photoshopScope: WindowCaptureScope {
        WindowCaptureScope(
            pid: 707,
            bundle: photoshopBundle,
            windowID: 8801,
            bounds: CGRect(x: 40, y: 60, width: 1280, height: 800),
            display: retinaDisplay
        )
    }

    private func makeImage(width: Int = 32, height: Int = 32, luma: UInt8) throws -> CGImage {
        var bytes = [UInt8](repeating: luma, count: width * height * 4)
        for i in stride(from: 3, to: bytes.count, by: 4) { bytes[i] = 255 }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let image = bytes.withUnsafeMutableBytes { ptr -> CGImage? in
            guard let ctx = CGContext(
                data: ptr.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            return ctx.makeImage()
        }
        return try #require(image)
    }

    @Test func frameGatePhotoshopUICatchesLocalizedChangesAndDeduplicatesNoise() {
        var gate = FrameGate.photoshopUI
        let base = Array(repeating: UInt8(60), count: 256)

        let first = gate.evaluateDetailed(sample: base, timestamp: 1.0)
        #expect(first.accepted && first.sequence == 1)

        // Within minIntervalSeconds (0.18s) -> rate-limited
        var changed = base
        for i in 0..<10 { changed[i] = 200 }
        let rateLimited = gate.evaluateDetailed(sample: changed, timestamp: 1.1)
        #expect(!rateLimited.accepted && rateLimited.dropReason == .rateLimited)
        #expect(gate.rateLimitedCount == 1)

        // 1-bit pixel noise across whole frame after interval -> deduplicated
        let noisy = base.map { $0 &+ 1 }
        let dedup = gate.evaluateDetailed(sample: noisy, timestamp: 1.5)
        #expect(!dedup.accepted && dedup.dropReason == .deduplicated)
        #expect(gate.deduplicatedCount == 1)

        // Localized Photoshop toolbar/layer-eye toggle (only 4 cells shift by >= 20 luma, global diff < 0.012)
        var localized = base
        for i in 0..<4 { localized[i] = 140 }
        let accepted = gate.evaluateDetailed(sample: localized, timestamp: 2.0)
        #expect(accepted.accepted && accepted.sequence == 2)
        #expect(accepted.changedCellCount == 4)
        #expect(gate.acceptedCount == 2)
    }

    @Test func frameChangeProbeLocalizedUISensitivityDetectsSmallPanelsAndIgnoresBanners() {
        let baseline = Array(repeating: UInt8(50), count: 256)
        var probe = FrameChangeProbe(baseline: baseline, sensitivity: .localizedUI)

        // Animated banner changing every frame -> must not trigger
        var banner1 = baseline
        var banner2 = baseline
        for i in 0..<8 {
            banner1[i] = 110
            banner2[i] = 140
        }
        #expect(probe.inspect(sample: banner1) == false)
        #expect(probe.inspect(sample: banner2) == false)

        // Persistent 4-cell Photoshop popover / toolbar highlight
        var popover = baseline
        for i in 20..<24 { popover[i] = 180 }
        #expect(probe.inspect(sample: popover) == false)
        #expect(probe.inspect(sample: popover) == true)
    }

    @Test func cacheWaiterWakesImmediatelyWithoutPollingAndDropsStaleFrames() async throws {
        let cache = WindowFrameCache(
            scope: photoshopScope,
            generation: 4,
            layoutRevision: 1,
            dedupThreshold: 0.008
        )
        let baseSample = Array(repeating: UInt8(40), count: 256)
        #expect(cache.admit(timestamp: 10.0, sample: baseSample, now: 10.0))

        // Low-noise duplicates are rejected before JPEG encoding.
        var changedSample = baseSample
        for i in 0..<6 { changedSample[i] = 190 }
        #expect(!cache.admit(timestamp: 10.2, sample: baseSample.map { $0 &+ 1 }, now: 10.2))

        // Stale generation frame cannot be published or wake waiter
        let stale = CapturedObservationFrame(
            seq: 1,
            jpeg: Data([0xFF, 0xD8, 0x01]),
            captureGeneration: 3,
            scope: photoshopScope,
            sample: baseSample,
            timestamp: 10.0
        )
        cache.publish(stale)
        #expect(cache.metrics.staleGenerationDroppedCount == 1)

        // Start async waiter expecting frame >= 10.3, then publish a changed frame
        let waiter = Task {
            await cache.awaitFreshFrame(since: 10.3, now: 10.3, timeout: .seconds(2))
        }
        try await Task.sleep(for: .milliseconds(25))

        #expect(cache.admit(timestamp: 10.35, sample: changedSample, now: 10.35))
        let fresh = CapturedObservationFrame(
            seq: 2,
            jpeg: Data([0xFF, 0xD8, 0x02]),
            captureGeneration: 4,
            scope: photoshopScope,
            sample: changedSample,
            timestamp: 10.35,
            imageSizePx: CGSize(width: 1440, height: 900)
        )
        cache.publish(fresh)

        let woken = try #require(await waiter.value)
        #expect(woken == fresh)
        #expect(woken.scope.windowID == 8801)
        #expect(woken.scope.display == retinaDisplay)
        #expect(cache.metrics.wakeupCount == 1)
        #expect(cache.metrics.publishedCount == 1)

        // Stop drains any future waiters cleanly with nil
        let stoppedWaiter = Task {
            await cache.awaitFreshFrame(since: 11.0, now: 11.0, timeout: .seconds(2))
        }
        try await Task.sleep(for: .milliseconds(15))
        cache.stop()
        #expect(await stoppedWaiter.value == nil)
    }

    @Test func equivalentFramesKeepTheirJPEGWhileChangedBurstsRetireIt() {
        let cache = WindowFrameCache(scope: photoshopScope, generation: 4, dedupThreshold: 0.008)
        func frame(_ timestamp: Double, _ luma: UInt8, seq: UInt32) -> CapturedObservationFrame {
            .init(seq: seq, jpeg: Data([1]), captureGeneration: 4, scope: photoshopScope,
                  sample: Array(repeating: luma, count: 256), timestamp: timestamp)
        }
        let initial = frame(10, 40, seq: 1)
        let equivalent = frame(10.02, 41, seq: 2)
        #expect(cache.admit(timestamp: initial.timestamp, sample: initial.sample, now: 10))
        #expect(!cache.admit(timestamp: equivalent.timestamp, sample: equivalent.sample, now: 10.02))
        #expect(cache.publish(initial))
        #expect(cache.latest(now: 10.02) == initial)
        #expect(!cache.supersedes(initial))
        let changed = frame(10.04, 190, seq: 3)
        #expect(cache.admit(timestamp: changed.timestamp, sample: changed.sample, now: 10.04))
        #expect(cache.supersedes(initial))
        #expect(cache.latest(now: 10.04) == nil)
        #expect(!cache.publishStill(equivalent))
        #expect(!cache.publish(initial))
        #expect(cache.publish(changed))
        #expect(cache.latest(now: 10.04) == changed)
    }

    @Test func staticWindowWaiterReturnsForZeroAndShortTimeouts() async {
        let cache = WindowFrameCache(scope: photoshopScope, generation: 4)
        #expect(await cache.awaitFreshFrame(since: 10, now: 10, timeout: .zero) == nil)
        #expect(await cache.awaitFreshFrame(since: 10, now: 10, timeout: .nanoseconds(1)) == nil)
    }

    @Test func freshStillMustMatchTheLatestPixelsWhenAStreamSampleArrivesDuringEncoding() {
        let cache = WindowFrameCache(scope: photoshopScope, generation: 4, dedupThreshold: 0.008)
        func frame(_ timestamp: Double, _ luma: UInt8, seq: UInt32) -> CapturedObservationFrame {
            .init(seq: seq, jpeg: Data([1]), captureGeneration: 4, scope: photoshopScope,
                  sample: Array(repeating: luma, count: 256), timestamp: timestamp)
        }
        let preWrite = frame(10, 40, seq: 1)
        #expect(cache.admit(timestamp: 10, sample: preWrite.sample, now: 10))
        #expect(cache.publish(preWrite))
        let matchingStill = frame(10.4, 41, seq: 2)
        #expect(!cache.admit(timestamp: 10.5, sample: matchingStill.sample, now: 10.5))
        #expect(cache.latest(now: 10.5, since: 10.1) == nil)
        #expect(!cache.publishStill(frame(10.4, 40, seq: 3)))
        #expect(cache.publishStill(matchingStill))
        #expect(cache.latest(now: 10.5, since: 10.1) == matchingStill)
    }

    @Test func aNewerStreamPublicationCanSatisfyTheStillCutoff() async {
        let cache = WindowFrameCache(scope: photoshopScope, generation: 4)
        let sample = Array(repeating: UInt8(41), count: 256)
        let still = CapturedObservationFrame(seq: 1, jpeg: Data([1]), captureGeneration: 4,
                                             scope: photoshopScope, sample: sample, timestamp: 10.4)
        let streamed = CapturedObservationFrame(seq: 2, jpeg: Data([2]), captureGeneration: 4,
                                                scope: photoshopScope, sample: sample, timestamp: 10.5)
        #expect(cache.admit(timestamp: streamed.timestamp, sample: sample, now: 10.5))
        #expect(!cache.publishStill(still))
        #expect(cache.latest(now: 10.5, since: still.timestamp) == nil)
        async let pending = cache.awaitFreshFrame(since: still.timestamp, now: 10.5, timeout: .seconds(2))
        #expect(cache.publish(streamed))
        let published = await pending
        #expect(published == streamed)
    }

    @Test func aDroppedFrameStillReportsCumulativeChangeAgainstThePlan() {
        let cache = WindowFrameCache(scope: photoshopScope, generation: 4, dedupThreshold: 0.008)
        let sample = Array(repeating: UInt8(40), count: 256)
        let frame = CapturedObservationFrame(seq: 1, jpeg: Data([1]), captureGeneration: 4,
                                             scope: photoshopScope, sample: sample, timestamp: 10)
        #expect(cache.admit(timestamp: 10, sample: sample, now: 10))
        #expect(cache.publish(frame))
        var probe = WindowPlanProbe(frame)
        var changed = sample
        for i in 0..<7 { changed[i] = 140 }
        #expect(cache.admit(timestamp: 10.1, sample: changed, now: 10.1))
        #expect(!cache.conflicts(with: probe))
        changed[7] = 140
        #expect(!cache.admit(timestamp: 10.2, sample: changed, now: 10.2))
        #expect(cache.conflicts(with: probe))
        let pixels = cache.latestPixels(now: 10.2)
        #expect(pixels?.sample == changed)
        let firstChange = probe.inspect(sample: changed, at: 10.2)
        let reset = probe.inspect(sample: sample, at: 10.3)
        let firstAfterReset = probe.inspect(sample: changed, at: 10.4)
        let confirmedChange = probe.inspect(sample: changed, at: 10.4)
        #expect(!firstChange)
        #expect(!reset)
        #expect(!firstAfterReset)
        #expect(confirmedChange)
    }

    @MainActor @Test func restartRequiresUnchangedConsentGenerationAndNoReplacementSource() {
        func eligible(generation: UInt64 = 4, consent: UInt64 = 2, hasSource: Bool = false) -> Bool {
            WindowFrameStream.restartIsCurrent(expectedGeneration: 4, expectedConsent: 2,
                                               generation: generation, consent: consent, hasSource: hasSource)
        }
        #expect(eligible())
        #expect(!eligible(consent: 3))
        #expect(!eligible(generation: 5))
        #expect(!eligible(hasSource: true))
    }

    @MainActor @Test func sourceInterruptionAllowsOnlyOneSameScopeReacquisition() {
        func retry(allowed: Bool = true, generation: UInt64 = 5, consent: UInt64 = 2,
                   sameScope: Bool = true) -> Bool {
            WindowFrameStream.canReacquireAfterRestart(allowed: allowed, previousGeneration: 4,
                generation: generation, previousConsent: 2, consent: consent, sameScope: sameScope)
        }
        #expect(retry())
        #expect(!retry(allowed: false))
        #expect(!retry(generation: 4))
        #expect(!retry(consent: 3))
        #expect(!retry(sameScope: false))
    }

    @Test func visualClickMapsScaledWindowImagePixelsToGlobalAXPoints() throws {
        // 1280x800 @ 2.0x Retina window at origin (40, 60) -> maxDimension 1440 encodes as 1440x900
        let imageSize = LiveScreenCapturer.pixelSize(for: photoshopScope, maxDimension: 1440)
        #expect(imageSize == CGSize(width: 1440, height: 900))

        let centerGlobal = try #require(
            photoshopScope.axPoint(fromImagePixel: CGPoint(x: 720, y: 450), imageSizePx: imageSize)
        )
        #expect(abs(centerGlobal.x - (40 + 640)) < 0.001)
        #expect(abs(centerGlobal.y - (60 + 400)) < 0.001)

        // Out-of-bounds or negative pixels fail closed
        #expect(photoshopScope.axPoint(fromImagePixel: CGPoint(x: -1, y: 10), imageSizePx: imageSize) == nil)
        #expect(photoshopScope.axPoint(fromImagePixel: CGPoint(x: 1440, y: 10), imageSizePx: imageSize) == nil)
        #expect(photoshopScope.axPoint(fromImagePixel: CGPoint(x: 100, y: 900), imageSizePx: imageSize) == nil)
    }

    @MainActor @Test func sameWindowLayoutRecoveryRefusesBroadeningAndBoundsThrashing() async throws {
        let target = try #require(
            DesktopTarget(pid: 707, bundle: photoshopBundle, window: AXUIElementCreateApplication(707))
        )
        let stream = WindowFrameStream(target: target, authorized: { false }, lostConsent: {})
        var wakeups = stream.observationUpdates().makeAsyncIterator()

        // 1. Seed initial scope via handleObservedLayoutChange
        let initialOutcome = stream.handleObservedLayoutChange(photoshopScope, now: 100.0)
        #expect(initialOutcome.status == .layoutRecovered)
        #expect(stream.currentScope == photoshopScope)
        #expect(stream.currentTargetBounds == photoshopScope.bounds)
        #expect(stream.currentLayoutRevision == 1)

        let wakeup1 = await wakeups.next()
        #expect(wakeup1 == .layoutRecovered(
            scope: photoshopScope,
            generation: stream.currentGeneration,
            layoutRevision: 1
        ))

        // 2. Old probe from generation 0 / layoutRevision 0 is retired immediately
        let oldFrame = CapturedObservationFrame(
            seq: 1,
            jpeg: Data([1]),
            captureGeneration: 0,
            scope: photoshopScope,
            sample: Array(repeating: 20, count: 256),
            timestamp: 99.0
        )
        var oldProbe = WindowPlanProbe(oldFrame, layoutRevision: 0)
        #expect(!stream.owns(oldProbe))
        #expect(oldProbe.inspect(oldFrame, currentLayoutRevision: stream.currentLayoutRevision) == true)

        // 3. Recover when Photoshop resizes / moves onto mixed-DPI external display with SAME windowID
        let relocated = WindowCaptureScope(
            pid: 707,
            bundle: photoshopBundle,
            windowID: 8801,
            bounds: CGRect(x: 1600, y: -320, width: 1600, height: 1000),
            display: externalDisplay
        )
        let recoveredOutcome = stream.handleObservedLayoutChange(relocated, now: 100.5)
        #expect(recoveredOutcome.status == .layoutRecovered)
        #expect(stream.currentScope == relocated)
        #expect(stream.currentLayoutRevision == 2)
        #expect(stream.metrics.layoutRecoveryCount == 2)
        let recoveredFrame = CapturedObservationFrame(seq: 2, jpeg: Data([2]),
            captureGeneration: stream.currentGeneration, scope: relocated)
        #expect(stream.owns(WindowPlanProbe(recoveredFrame, layoutRevision: stream.currentLayoutRevision)))
        #expect(!stream.owns(WindowPlanProbe(recoveredFrame)))

        // 4. Reject broadening to a different windowID, zero windowID, or different app
        let otherWindow = WindowCaptureScope(
            pid: 707,
            bundle: photoshopBundle,
            windowID: 9999,
            bounds: relocated.bounds,
            display: externalDisplay
        )
        let broadened = stream.handleObservedLayoutChange(otherWindow, now: 100.8)
        #expect(broadened.status == .blocked(.scopeRevoked))
        #expect(stream.currentScope == relocated)

        let zeroWindow = WindowCaptureScope(
            pid: 707,
            bundle: photoshopBundle,
            windowID: 0,
            bounds: relocated.bounds,
            display: externalDisplay
        )
        #expect(stream.handleObservedLayoutChange(zeroWindow, now: 100.9).status == .blocked(.scopeRevoked))

        // 5. Recovery budget bounds rapid thrashing inside 2.5s window
        let third = stream.handleObservedLayoutChange(photoshopScope, now: 101.0)
        let fourth = stream.handleObservedLayoutChange(relocated, now: 101.2)
        let throttled = stream.handleObservedLayoutChange(photoshopScope, now: 101.4)
        #expect(third.status == .layoutRecovered)
        #expect(fourth.status == .layoutRecovered)
        #expect(throttled.status == .blocked(.windowMoved))

        stream.close()
    }

    @Test func capturerLayoutRecoveryAdvancesGenerationAndEnforcesSingleWindowMatch() async throws {
        let capturer = LiveScreenCapturer()
        let initial = photoshopScope
        let gen1 = await capturer.authorizeScope(initial)
        let img = try makeImage(luma: 150)

        let relocated = WindowCaptureScope(
            pid: 707,
            bundle: photoshopBundle,
            windowID: 8801,
            bounds: CGRect(x: 1620, y: -300, width: 1400, height: 900),
            display: externalDisplay
        )
        let candidates = [
            WindowCaptureScope.Candidate(
                pid: 707,
                bundle: photoshopBundle,
                bounds: relocated.bounds,
                layer: 0,
                windowID: 8801,
                display: externalDisplay,
                title: "Poster.psd @ 100%"
            ),
            WindowCaptureScope.Candidate(
                pid: 707,
                bundle: photoshopBundle,
                bounds: CGRect(x: 20, y: 20, width: 300, height: 400),
                layer: 0,
                windowID: 8802,
                display: retinaDisplay,
                title: "Layers"
            )
        ]

        let outcome = try await capturer.recoverLayoutIfSameWindow(
            candidateScope: relocated,
            candidates: candidates,
            hasScreenAccess: true,
            imageProvider: { img }
        )
        guard case .captured(let frame) = outcome else {
            Issue.record("Expected captured frame after same-window layout recovery")
            return
        }
        #expect(frame.captureGeneration > gen1)
        #expect(frame.scope == relocated)
        #expect(frame.scope.windowID == 8801)
        #expect(frame.scope.display == externalDisplay)
        let jpegSource = try #require(CGImageSourceCreateWithData(frame.jpeg as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(jpegSource, 0, nil))
        #expect(frame.imageSizePx == CGSize(width: decoded.width, height: decoded.height))
        #expect(frame.imageSizePx == CGSize(width: 32, height: 32))

        // Attempting to recover onto a different windowID fails closed
        let wrongWindow = WindowCaptureScope(
            pid: 707,
            bundle: photoshopBundle,
            windowID: 8802,
            bounds: CGRect(x: 20, y: 20, width: 300, height: 400),
            display: retinaDisplay
        )
        let rejected = try await capturer.recoverLayoutIfSameWindow(
            candidateScope: wrongWindow,
            candidates: candidates,
            hasScreenAccess: true,
            imageProvider: { img }
        )
        #expect(rejected == .blocked(.scopeRevoked))
    }

    @Test func recoveryCannotPublishThroughAConcurrentHoldOrStop() async throws {
        let image = try makeImage(luma: 120)
        let scope = photoshopScope
        let candidate = WindowCaptureScope.Candidate(
            pid: scope.pid, bundle: scope.bundle, bounds: scope.bounds, layer: 0,
            windowID: scope.windowID, display: scope.display, title: "Poster"
        )
        for stop in [false, true] {
            let capturer = LiveScreenCapturer()
            await capturer.authorizeScope(scope)
            let result = try await capturer.recoverLayoutIfSameWindow(
                candidateScope: scope, candidates: [candidate], hasScreenAccess: true,
                imageProvider: {
                    if stop { await capturer.stop() }
                    else { await capturer.beginHold() }
                    return image
                }
            )
            guard case .blocked = result else {
                Issue.record("Recovery published after consent changed")
                continue
            }
            #expect(await capturer.isRevoked == stop)
            #expect(await capturer.isHeld == !stop)
        }
    }

    @Test func layoutRecoveryCannotResumeARevokedEncodingPipeline() async throws {
        let pipeline = ScreenFramePipeline()
        let capturer = LiveScreenCapturer(pipeline: pipeline)
        let scope = photoshopScope
        let candidate = WindowCaptureScope.Candidate(
            pid: scope.pid, bundle: scope.bundle, bounds: scope.bounds, layer: 0,
            windowID: scope.windowID, display: scope.display, title: "Poster"
        )
        let image = try makeImage(luma: 140)
        await capturer.authorizeScope(scope)
        let revocation = await pipeline.revokeAndPurge()
        let result = try await capturer.recoverLayoutIfSameWindow(
            candidateScope: scope, candidates: [candidate], hasScreenAccess: true, imageProvider: { image }
        )
        #expect(result == .blocked(.scopeRevoked))
        #expect(await pipeline.isRevoked)
        #expect(await pipeline.generation == revocation.generation)
        #expect(await pipeline.drainLatestFrame() == nil)
    }
}
