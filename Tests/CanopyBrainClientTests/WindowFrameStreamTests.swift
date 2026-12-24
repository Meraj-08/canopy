import ApplicationServices
import Foundation
import ScreenCaptureKit
import Testing
@testable import CanopyBrainClient

@Suite("Continuous window observations")
struct WindowFrameStreamTests {
    private let scope = WindowCaptureScope(
        pid: 42, bundle: "example.editor", windowID: 15,
        bounds: CGRect(x: -740, y: 100, width: 640, height: 480),
        display: .init(id: 3, widthPt: 1440, heightPt: 900, scale: 2, originX: -1440))
    private var cache: WindowFrameCache { WindowFrameCache(scope: scope, generation: 8) }

    private func frame(_ seq: UInt32, luma: UInt8, generation: UInt64 = 8,
                       scope: WindowCaptureScope? = nil) -> CapturedObservationFrame {
        CapturedObservationFrame(seq: seq, jpeg: Data([luma]), captureGeneration: generation,
                                 scope: scope ?? self.scope, sample: Array(repeating: luma, count: 256),
                                 timestamp: Double(seq))
    }

    private func pixels(_ level: UInt8) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &result)
        try #require(status == kCVReturnSuccess)
        let buffer = try #require(result)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let address = try #require(CVPixelBufferGetBaseAddress(buffer))
        for row in 0..<48 {
            let bytes = address.advanced(by: row * CVPixelBufferGetBytesPerRow(buffer))
                .assumingMemoryBound(to: UInt8.self)
            for i in stride(from: 0, to: 256, by: 4) {
                bytes[i] = level
                bytes[i + 1] = level
                bytes[i + 2] = level
                bytes[i + 3] = 255
            }
        }
        return buffer
    }

    @Test func completeSurfacesCoalesceBeforeCompressionAndBlankStopsDelivery() async throws {
        let sink = WindowStreamOutput(cache: cache)
        sink.receive(status: .started, pixels: nil, age: 0, now: 9)
        sink.receive(status: .complete, pixels: try pixels(10), age: 0.25, now: 10)
        sink.receive(status: .idle, pixels: nil, age: 0, now: 11)
        sink.receive(status: .complete, pixels: try pixels(230), age: 0.25, now: 12)
        sink.receive(status: .complete, pixels: try pixels(50), age: 2, now: 12)
        sink.receive(status: .blank, pixels: nil, age: 0, now: 13)
        sink.receive(status: .complete, pixels: try pixels(20), age: 0, now: 14)
        var samples: [WindowSample] = []
        for await sample in sink.channel.stream { samples.append(sample) }
        try #require(samples.count == 1)
        let sample = samples[0]
        #expect(sample.timestamp == 11.75)
        #expect(sample.sample.count == 256 && sample.sample.allSatisfy { $0 > 160 })
        let jpeg = try #require(ScreenFramePipeline.encodeJPEG(sample.image, maxDimension: 64, quality: 0.72))
        #expect(jpeg.starts(with: [0xff, 0xd8]))
        #expect(sink.cache.stopped)
        #expect(sink.cache.latest(now: 14) == nil)
    }

    @Test func latestOnlyEvenWhenEncodesCompleteOutOfOrder() throws {
        let buffer = cache
        let frames = (1...100).map { frame(UInt32($0), luma: UInt8($0)) }
        for item in frames {
            #expect(buffer.admit(timestamp: item.timestamp, sample: item.sample, now: item.timestamp))
        }
        for item in frames.reversed() { buffer.publish(item) }
        let current = try #require(buffer.latest(now: 100.2))
        #expect(current == frames.last)
        #expect(!buffer.admit(timestamp: 99, sample: current.sample, now: 100))
        #expect(!buffer.admit(timestamp: 101, sample: current.sample, now: 101))
        #expect(buffer.latest(now: 101) == current)
        #expect(buffer.latest(now: 101, since: 100.1) == nil)
        #expect(buffer.latest(now: 102) == nil)
        #expect(buffer.latest(now: 99) == nil)
    }

    @Test func changeDuringAXScanRetiresSelectionBeforeJPEGIsReady() throws {
        let buffer = cache
        let first = frame(1, luma: 32)
        #expect(buffer.admit(timestamp: 1, sample: first.sample, now: 1))
        buffer.publish(first)
        let frozen = try #require(buffer.latest(now: 1))
        #expect(!buffer.supersedes(frozen))
        let second = frame(2, luma: 165)
        #expect(buffer.admit(timestamp: 2, sample: second.sample, now: 2))
        #expect(buffer.supersedes(frozen))
        #expect(buffer.latest(now: 2) == nil)
        buffer.publish(first)
        #expect(buffer.latest(now: 2) == nil)
        buffer.publish(second)
        #expect(buffer.latest(now: 2) == second)
        #expect(buffer.supersedes(frozen))
        #expect(!buffer.admit(timestamp: 3, sample: first.sample, now: 10))
        #expect(buffer.latest(now: 10) == nil)
    }

    @Test func visualPressRechecksSampleAfterHitTest() {
        let buffer = cache
        let first = frame(1, luma: 12)
        let selected = VisualFrameBinding(first, layoutRevision: 0)
        buffer.publishStill(first)
        #expect(buffer.matches(selected, now: 1))
        #expect(!buffer.matches(VisualFrameBinding(first, layoutRevision: 1), now: 1))
        #expect(!buffer.matches(selected, now: 2.6))

        // A new sample arrives during AX reads, before its JPEG is available.
        let changed = frame(2, luma: 160)
        #expect(buffer.admit(timestamp: 2, sample: changed.sample, now: 2))
        #expect(!buffer.matches(selected, now: 2))
        buffer.publish(changed)
        #expect(!buffer.matches(selected, now: 2))
        let next = VisualFrameBinding(changed, layoutRevision: 0)
        #expect(buffer.matches(next, now: 2))
        buffer.stop()
        #expect(!buffer.matches(next, now: 2))
    }

    @Test func liveApprovalMayOutlastTheOriginalFrameOnlyAfterUnchangedRefresh() throws {
        let buffer = cache
        let first = frame(1, luma: 12)
        let selected = VisualFrameBinding(first, layoutRevision: 0)
        try #require(buffer.publishStill(first))
        #expect(!buffer.matches(selected, now: 3))
        let refreshed = frame(3, luma: 12)
        try #require(buffer.publishStill(refreshed))
        #expect(buffer.matches(selected, now: 3))
        #expect(!selected.isCurrent(generation: 8, layoutRevision: 0, sequence: refreshed.seq, now: 3))
        try #require(buffer.publishStill(frame(4, luma: 180)))
        #expect(!buffer.matches(selected, now: 4))
        let swapped = WindowCaptureScope(pid: scope.pid, bundle: scope.bundle, windowID: 16,
                                         bounds: scope.bounds, display: scope.display)
        let other = WindowFrameCache(scope: swapped, generation: 8)
        try #require(other.publishStill(frame(4, luma: 12, scope: swapped)))
        #expect(!other.matches(selected, now: 4))
    }

    @Test func delayedJPEGFollowedByBurstCannotAuthorizeAnOldButton() {
        let buffer = cache
        let first = frame(1, luma: 12)
        let selected = VisualFrameBinding(first, layoutRevision: 0)
        #expect(buffer.admit(timestamp: 1, sample: first.sample, now: 1.98))
        buffer.publish(first)
        #expect(buffer.matches(selected, now: 1.98))

        // Only 20 ms between callbacks, even though the captured frames are a second apart.
        let changed = frame(2, luma: 180)
        _ = buffer.admit(timestamp: 2, sample: changed.sample, now: 2)
        #expect(buffer.conflicts(with: WindowPlanProbe(first)))
        #expect(!buffer.matches(selected, now: 2))
    }

    @Test func visuallySimilarSampleStillRetiresExactButtonSelection() {
        let buffer = WindowFrameCache(scope: scope, generation: 8, dedupThreshold: 0.01)
        let first = frame(1, luma: 12)
        buffer.publishStill(first)
        let selected = VisualFrameBinding(first, layoutRevision: 0)
        #expect(!buffer.admit(timestamp: 2, sample: frame(2, luma: 13).sample, now: 2))
        #expect(buffer.latest(now: 2) == first)
        #expect(!buffer.matches(selected, now: 2))
    }

    @MainActor @Test func dispatchAndSendFenceChangesBeforeJPEGPublication() {
        let buffer = cache
        let frozen = frame(1, luma: 12)
        let probe = WindowPlanProbe(frozen)
        #expect(buffer.admit(timestamp: 1, sample: frozen.sample, now: 1))
        buffer.publish(frozen)
        #expect(!buffer.conflicts(with: probe))
        #expect(WindowFrameStream.isFresh(frozen, generation: 8, cache: buffer, now: 2.4))
        // The same selection can expire while an AX walk runs.
        #expect(!WindowFrameStream.isFresh(frozen, generation: 8, cache: buffer, now: 2.6))
        let changed = frame(2, luma: 184)
        #expect(buffer.admit(timestamp: 2, sample: changed.sample, now: 2))
        #expect(buffer.latest(now: 2) == nil)
        #expect(buffer.conflicts(with: probe))
        #expect(!WindowFrameStream.isFresh(frozen, generation: 8, cache: buffer, now: 2))
        buffer.publish(changed)
        #expect(buffer.conflicts(with: probe))
        #expect(!buffer.conflicts(with: WindowPlanProbe(changed)))
        buffer.stop()
        #expect(!WindowFrameStream.isFresh(changed, generation: 8, cache: buffer, now: 2))
        // After delegate teardown the old cache no longer exists.
        #expect(!WindowFrameStream.isFresh(changed, generation: 9, cache: nil, now: 2))
        let fallback = frame(3, luma: 184, generation: 9)
        #expect(WindowFrameStream.isFresh(fallback, generation: 9, cache: nil, now: 3))
    }

    @Test func frameFromPermitValidationCannotVerifyALaterWrite() throws {
        let authority = LiveExecutionAuthority(mode: .background)
        try #require(authority.admit(detector: nil))
        #expect(authority.lastWriteTimestamp == nil)
        let buffer = cache
        let before = Date().timeIntervalSince1970 - 0.1
        let old = CapturedObservationFrame(seq: 1, jpeg: Data([1]), captureGeneration: 8,
                                           scope: scope, sample: Array(repeating: 42, count: 256), timestamp: before)
        try #require(buffer.admit(timestamp: before, sample: old.sample, now: before))
        try #require(authority.commitWrite())
        let cutoff = try #require(authority.lastWriteTimestamp)
        authority.verified()
        buffer.publish(old)
        #expect(buffer.latest(now: cutoff, since: cutoff) == nil)
        let fresh = CapturedObservationFrame(seq: 2, jpeg: Data([2]), captureGeneration: 8,
                                             scope: scope, sample: Array(repeating: 75, count: 256),
                                             timestamp: cutoff + 0.1)
        try #require(buffer.admit(timestamp: fresh.timestamp, sample: fresh.sample, now: fresh.timestamp))
        buffer.publish(fresh)
        #expect(buffer.latest(now: fresh.timestamp, since: cutoff) == fresh)
        authority.revoke()
        #expect(!authority.commitWrite())
        #expect(authority.lastWriteTimestamp == cutoff)
    }

    @Test func verificationStillRetiresPreWritePixelsForImmediateFollowUp() {
        let buffer = cache
        let original = frame(1, luma: 40)
        #expect(buffer.admit(timestamp: 1, sample: original.sample, now: 1))
        buffer.publish(original)
        #expect(buffer.latest(now: 2, since: 1.5) == nil)
        let still = frame(2, luma: 190)
        buffer.publishStill(still)
        #expect(buffer.latest(now: 2) == still)
        #expect(!buffer.admit(timestamp: 1.4, sample: original.sample, now: 2.1))
        buffer.publish(original)
        #expect(buffer.latest(now: 2.2) == still)

        // An older still finishing during a newer stream encode cannot win.
        let next = frame(4, luma: 70)
        #expect(buffer.admit(timestamp: 4, sample: next.sample, now: 4))
        buffer.publishStill(frame(3, luma: 120))
        #expect(buffer.latest(now: 4) == nil)
        buffer.publish(next)
        #expect(buffer.latest(now: 4) == next)
        buffer.stop()
        buffer.publishStill(frame(5, luma: 100))
        #expect(buffer.latest(now: 5) == nil)
    }

    @Test func shutdownRejectsLateCallbacksAndReplacementWindows() {
        let buffer = cache
        let first = frame(1, luma: 32)
        #expect(buffer.admit(timestamp: 1, sample: first.sample, now: 1))
        buffer.publish(frame(1, luma: 32, generation: 7))
        let other = WindowCaptureScope(pid: scope.pid, bundle: scope.bundle, windowID: 16,
                                       bounds: scope.bounds, display: scope.display)
        buffer.publish(frame(1, luma: 32, scope: other))
        #expect(buffer.latest(now: 1) == nil)
        buffer.publish(first)
        #expect(buffer.latest(now: 1) == first)
        buffer.stop()
        buffer.stop()
        buffer.publish(first)
        #expect(buffer.latest(now: 1) == nil)
        #expect(buffer.supersedes(first))
        #expect(!buffer.admit(timestamp: 2, sample: first.sample, now: 2))
    }

    @Test func changeProbeIgnoresOwnFrameAndPreviousActionThenConfirmsStablePatch() {
        let submitted = frame(4, luma: 80)
        var probe = WindowPlanProbe(submitted)
        #expect(probe.inspect(submitted) == false)
        #expect(probe.inspect(frame(3, luma: 190)) == false)
        #expect(probe.inspect(frame(5, luma: 190, generation: 7)) == false)
        #expect(probe.inspect(frame(5, luma: 81)) == false)
        #expect(probe.inspect(frame(6, luma: 195)) == false)
        #expect(probe.inspect(frame(7, luma: 80)) == false)
        let changed = frame(8, luma: 195)
        #expect(probe.differs(sample: changed.sample, at: changed.timestamp))
        #expect(probe.inspect(changed) == false)
        #expect(probe.inspect(changed) == true)
        var afterAction = WindowPlanProbe(changed)
        #expect(afterAction.inspect(changed) == false)
        #expect(afterAction.inspect(submitted) == false)
    }

    @MainActor @Test func recoveryRetiresGuideEvenBeforeFirstReplacementJPEG() throws {
        let target = try #require(DesktopTarget(pid: 42, bundle: scope.bundle, window: AXUIElementCreateApplication(42)))
        let stream = WindowFrameStream(target: target, authorized: { false }, lostConsent: {})
        var probe = WindowPlanProbe(frame(1, luma: 12, generation: 0))
        #expect(stream.owns(probe))
        stream.pause()
        #expect(stream.latest() == nil)
        #expect(!stream.owns(probe))
        #expect(probe.inspect(frame(2, luma: 12, generation: 1)) == true)
        #expect(probe.inspect(frame(3, luma: 160, generation: 1)) == true)
        let replacement = WindowPlanProbe(frame(4, luma: 160, generation: 1))
        #expect(stream.owns(replacement))
        stream.close()
        #expect(!stream.owns(replacement))
    }

    @MainActor @Test func deniedOrEndedConsentNeverInvokesCapture() async throws {
        let target = try #require(DesktopTarget(pid: 42, bundle: scope.bundle, window: AXUIElementCreateApplication(42)))
        var checks = 0
        let stream = WindowFrameStream(target: target, authorized: { checks += 1; return false },
                                       lostConsent: { Issue.record("Inactive stream should have no callbacks") })
        #expect(try await stream.frame() == nil)
        #expect(checks == 1)
        stream.pause()
        #expect(!stream.isStreaming)
        #expect(!stream.isCurrent(frame(1, luma: 32)))
        stream.close()
        #expect(try await stream.frame() == nil)
        #expect(checks == 1)
        #expect(stream.latest() == nil)
    }

    @Test func cannotDisambiguateIdenticalWindowsByExcludingASecureCandidate() {
        let unresolved = WindowCaptureScope(pid: scope.pid, bundle: scope.bundle, bounds: scope.bounds)
        let choices: [WindowCaptureScope.Candidate] = [
            .init(pid: scope.pid, bundle: scope.bundle, bounds: scope.bounds, layer: 0, windowID: 15),
            .init(pid: scope.pid, bundle: scope.bundle, bounds: scope.bounds,
                  layer: 0, windowID: 16, hasSecureContent: true)
        ]
        #expect(unresolved.match(choices, filter: CapturePrivacyFilter()) == nil)
    }

    @Test func retinaDimensionsAreBoundedAndExcludeExtraContent() {
        let full = LiveScreenCapturer.configuration(scope: scope, maxDimension: 1440)
        #expect(full.width == 1280 && full.height == 960)
        let scaled = LiveScreenCapturer.configuration(scope: scope, maxDimension: 800)
        #expect(scaled.width == 800 && scaled.height == 600)
        #expect(!scaled.showsCursor && !scaled.capturesAudio && scaled.ignoreShadowsSingleWindow)
        if #available(macOS 14.2, *) { #expect(!scaled.includeChildWindows) }
    }
}
