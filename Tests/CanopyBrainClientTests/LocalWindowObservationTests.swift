import CoreVideo
import Foundation
import ScreenCaptureKit
import Testing
@testable import CanopyBrainClient

@MainActor
@Suite("Local stream observation", .serialized)
struct LocalWindowObservationTests {
    private func start(_ window: SuppliedWindow, _ stream: WindowFrameStream) throws -> WindowStreamOutput {
        let scope = WindowCaptureScope(pid: 42, bundle: window.target.bundle, windowID: window.id,
                                       bounds: window.bounds, display: SuppliedWindow.display)
        let pinned = try #require(stream.pin(scope))
        let output = stream.makeOutput(for: pinned)
        stream.deliver(from: output, scope: pinned)
        return output
    }

    private func pixels(_ level: Int32 = 255) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &buffer)
        let result = try #require(buffer)
        CVPixelBufferLockBaseAddress(result, [])
        memset(CVPixelBufferGetBaseAddress(result), level, CVPixelBufferGetDataSize(result))
        CVPixelBufferUnlockBaseAddress(result, [])
        return result
    }

    private func publish(_ output: WindowStreamOutput, _ buffer: CVPixelBuffer,
                         time: Double = LocalWindowObservation.now) async throws -> CapturedObservationFrame {
        let wall = Date().timeIntervalSince1970
        output.receive(status: .complete, pixels: buffer, age: 0, now: wall, hostTimestamp: time)
        return try #require(await output.cache.awaitFreshFrame(since: wall, now: wall, timeout: .seconds(2)))
    }

    @Test(arguments: [false, true])
    func lateAXCompletionPreservesNewPublication(readAlreadyPending: Bool) async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let a = try await publish(output, pixels(0))
        let old = stream.beginLocalAXRead()
        let b = try await publish(output, pixels())
        let pending = readAlreadyPending ? stream.beginLocalAXRead() : nil
        stream.finishLocalAXRead(scan, read: old, frame: a)
        #expect(!stream.hasFreshLocalPair)
        stream.finishLocalAXRead(scan, read: pending ?? stream.beginLocalAXRead(), frame: b)
        #expect(stream.hasFreshLocalPair)
        #expect(output.cache.metrics.publishedCount == 2)
    }

    @Test(arguments: [false, true])
    func pendingNoticeBlocksWithoutConsuming(ownAction: Bool) async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let watch = PinnedWindowWatch(pinnedPID: 42, overlayPIDs: [], ownAction: { ownAction })
        stream.localPinnedWatch = watch
        let output = try start(window, stream)
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let first = try await publish(output, pixels())
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: first)
        try #require(stream.hasFreshLocalPair)
        watch.note(.layout, sourcePID: 42)
        #expect(!stream.hasFreshLocalPair)
        #expect(!stream.hasFreshLocalPair)
        #expect(watch.takeStaleTimestamp(ownAction: true) == nil)
        let notice = try #require(watch.takeStaleTimestamp(ownAction: false))
        stream.noteLocalWindowChange(at: notice)
        #expect(!stream.hasFreshLocalPair)
        let next = try await publish(output, pixels(0))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: next)
        #expect(stream.hasFreshLocalPair)
    }

    @Test(arguments: [false, true])
    func rearmCannotEraseNoticeAcrossRead(noticeDuringRead: Bool) async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let watch = PinnedWindowWatch(pinnedPID: 42, overlayPIDs: [], ownAction: { true })
        stream.localPinnedWatch = watch
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let frame = try await publish(output, pixels())
        if !noticeDuringRead { watch.note(.layout, sourcePID: 42) }
        let read = stream.beginLocalAXRead()
        if noticeDuringRead { watch.note(.layout, sourcePID: 42) }
        watch.rearm()
        stream.finishLocalAXRead(scan, read: read, frame: frame)
        #expect(!stream.hasFreshLocalPair)
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: frame)
        #expect(!stream.hasFreshLocalPair)
        watch.endSettlingForTesting()
        let next = try await publish(output, pixels(0))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: next)
        #expect(stream.hasFreshLocalPair)
        #expect(!stream.hasPendingLocalNotice)
    }

    @Test(arguments: [false, true])
    func stoppedWatchCannotReviveEarlierPair(replace: Bool) async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        var watch: PinnedWindowWatch? = PinnedWindowWatch(pinnedPID: 42, overlayPIDs: [], ownAction: { true })
        stream.localPinnedWatch = watch
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let frame = try await publish(output, pixels())
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: frame)
        try #require(stream.hasFreshLocalPair)
        watch?.note(.layout, sourcePID: 42)
        watch?.stop()
        watch = nil
        let replacement = PinnedWindowWatch(pinnedPID: 42, overlayPIDs: [], ownAction: { false })
        if replace { stream.localPinnedWatch = replacement }
        #expect(!stream.hasFreshLocalPair)
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: frame)
        #expect(!stream.hasFreshLocalPair)
        let next = try await publish(output, pixels(0))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: next)
        #expect(stream.hasFreshLocalPair)
    }

    @Test(arguments: [false, true])
    func replacementIsolatesLateReadAndOtherWindow(cancelled: Bool) async throws {
        let window = SuppliedWindow(), other = SuppliedWindow()
        other.id = window.id + 1
        let stream = window.stream(), independent = other.stream()
        defer { stream.close(); independent.close() }
        let output = try start(window, stream)
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let otherFrame = try await publish(start(other, independent), pixels())
        independent.finishLocalAXRead(scan, read: independent.beginLocalAXRead(), frame: otherFrame)
        try #require(independent.hasFreshLocalPair)

        let watch = PinnedWindowWatch(pinnedPID: 42, overlayPIDs: [], ownAction: { true })
        stream.localPinnedWatch = watch
        let a = try await publish(output, pixels())
        let old = stream.beginLocalAXRead()
        watch.note(.layout, sourcePID: 42)
        watch.stop()
        stream.localPinnedWatch = nil
        let replacement = PinnedWindowWatch(pinnedPID: 42, overlayPIDs: [], ownAction: { true })
        stream.localPinnedWatch = replacement
        defer { replacement.stop() }
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: a)
        #expect(!stream.hasFreshLocalPair)

        let b = try await publish(output, pixels(0))
        let current = stream.beginLocalAXRead()
        await Task { @MainActor in
            if cancelled { withUnsafeCurrentTask { $0?.cancel() } }
            stream.finishLocalAXRead(scan, read: old, frame: a)
        }.value
        #expect(!stream.hasFreshLocalPair)
        stream.finishLocalAXRead(scan, read: current, frame: b)
        #expect(stream.hasFreshLocalPair)
        #expect(independent.hasFreshLocalPair)
    }

    @Test func cancellingCurrentReadRequiresFreshEvidence() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let frame = try await publish(output, pixels())
        let read = stream.beginLocalAXRead()
        await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            stream.finishLocalAXRead(scan, read: read, frame: frame)
        }.value
        #expect(!stream.hasFreshLocalPair)
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: frame)
        #expect(!stream.hasFreshLocalPair)
        let next = try await publish(output, pixels(0))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: next)
        #expect(stream.hasFreshLocalPair)
    }

    @Test func cleanRearmPreservesPairButDetachingPendingWatchDoesNot() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let watch = PinnedWindowWatch(pinnedPID: 42, overlayPIDs: [], ownAction: { true })
        stream.localPinnedWatch = watch
        let output = try start(window, stream)
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let frame = try await publish(output, pixels())
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: frame)
        watch.rearm()
        #expect(stream.hasFreshLocalPair)
        watch.note(.layout, sourcePID: 42)
        stream.localPinnedWatch = nil
        #expect(!stream.hasFreshLocalPair)
        watch.endSettlingForTesting()
        #expect(watch.takeStale(ownAction: false))
    }

    @Test func permissionMissingAtStartCannotBeRestoredForSameRead() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let frame = try await publish(output, pixels())
        window.permitted = false
        let read = stream.beginLocalAXRead()
        window.permitted = true
        stream.finishLocalAXRead(scan, read: read, frame: frame)
        #expect(!stream.hasFreshLocalPair)
        let next = try await publish(output, pixels(0))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: next)
        #expect(stream.hasFreshLocalPair)
    }

    @Test func changedConsentRevisionRequiresReplacementEvidence() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let frame = try await publish(start(window, stream), pixels())
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let owner = LocalWindowObservation()
        owner.attach(generation: frame.captureGeneration, revision: 0)
        owner.publish(frame, time: LocalWindowObservation.now, revision: 0)
        let read = owner.beginRead(consent: 1)
        owner.finishRead(scan, read: read, frame: frame, revision: 0, consent: 2)
        #expect(!owner.isFresh(sequence: frame.seq))
        owner.finishRead(scan, read: owner.beginRead(consent: 2), frame: frame, revision: 0, consent: 2)
        #expect(!owner.isFresh(sequence: frame.seq))
        let pending = stream.beginLocalAXRead()
        let prior = stream.consentRevision
        window.permitted = false
        stream.pause()
        window.permitted = true
        #expect(stream.consentRevision != prior)
        let replacement = try await publish(start(window, stream), pixels())
        stream.finishLocalAXRead(scan, read: pending, frame: replacement)
        #expect(!stream.hasFreshLocalPair)
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: replacement)
        #expect(stream.hasFreshLocalPair)
    }

    @Test func streamLifecycle() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let buffer = try pixels()
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let first = try await publish(start(window, stream), buffer)
        #expect(!stream.hasFreshLocalPair)
        let old = stream.beginLocalAXRead()
        let current = stream.beginLocalAXRead()
        stream.finishLocalAXRead(scan, read: old, frame: first)
        #expect(!stream.hasFreshLocalPair)
        stream.finishLocalAXRead(scan, read: current, frame: first)
        #expect(stream.hasFreshLocalPair)
        stream.finishLocalAXRead(.init(bundleID: scan.bundleID, elements: [], scanStatus: "partial"), read: stream.beginLocalAXRead(), frame: first)
        #expect(!stream.hasFreshLocalPair)
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: first)
        #expect(stream.hasFreshLocalPair)
        let interrupted = stream.beginLocalAXRead()
        stream.pause()
        stream.finishLocalAXRead(scan, read: interrupted, frame: first)
        #expect(!stream.hasFreshLocalPair)

        let second = try await publish(start(window, stream), buffer)
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: second)
        #expect(stream.hasFreshLocalPair)
        let secret = AXElementSnapshot(ref: 1, role: "AXTextField", label: "", frame: [], secure: true)
        stream.finishLocalAXRead(.init(bundleID: scan.bundleID, elements: [secret]), read: stream.beginLocalAXRead(), frame: second)
        #expect(!stream.hasFreshLocalPair)
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: second)
        #expect(!stream.hasFreshLocalPair)

        window.bounds.origin.x += 20
        let moved = WindowCaptureScope(pid: 42, bundle: scan.bundleID, windowID: window.id,
                                       bounds: window.bounds, display: SuppliedWindow.display)
        stream.handleObservedLayoutChange(moved)
        let third = try await publish(start(window, stream), buffer)
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: third)
        #expect(stream.hasFreshLocalPair)
        window.permitted = false
        #expect(!stream.hasFreshLocalPair)
        window.permitted = true
        #expect(!stream.hasFreshLocalPair)
        stream.close()
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: third)
        #expect(!stream.hasFreshLocalPair)
        #expect(window.lookups == 0)
    }

    @Test func delayedAndRepeatedSamplesCannotCrossSourceBoundary() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let initial = try start(window, stream)
        let prior = LocalWindowObservation.now
        let old = try await publish(initial, pixels(), time: prior)
        let pending = stream.beginLocalAXRead()
        stream.pause()
        let beforeAttach = LocalWindowObservation.now
        let output = try start(window, stream)
        for (time, level) in [(prior, Int32(0)), (beforeAttach, 255)] {
            let delayed = try await publish(output, pixels(level), time: time)
            #expect(delayed.captureGeneration != old.captureGeneration)
            stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: delayed)
            #expect(!stream.hasFreshLocalPair)
        }
        let stamp = LocalWindowObservation.now
        let fresh = try await publish(output, pixels(0), time: stamp)
        stream.finishLocalAXRead(scan, read: pending, frame: fresh)
        #expect(!stream.hasFreshLocalPair)
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: fresh)
        #expect(stream.hasFreshLocalPair)
        for level: Int32 in [255, 128] {
            let repeated = try await publish(output, pixels(level), time: stamp)
            stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: repeated)
            #expect(!stream.hasFreshLocalPair)
        }
        // Recover on the accepted baseline. A changed scene needs a separate visual reread.
        let newer = try await publish(output, pixels(0))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: newer)
        #expect(stream.hasFreshLocalPair)
    }

    @Test func noticeRequiresBothReplacementReads() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let first = try await publish(output, pixels())
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: first)
        #expect(stream.hasFreshLocalPair)
        let watch = PinnedWindowWatch(pinnedPID: 42, overlayPIDs: [], ownAction: { false })
        watch.endSettlingForTesting()
        let before = LocalWindowObservation.now
        watch.note(.layout, sourcePID: 42)
        #expect(watch.takeStaleTimestamp(ownAction: true) == nil)
        let notice = try #require(watch.takeStaleTimestamp(ownAction: false))
        #expect(notice >= before)
        stream.noteLocalWindowChange(at: notice)
        #expect(!stream.hasFreshLocalPair)
        let delayed = try await publish(output, pixels(0), time: before)
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: delayed)
        #expect(!stream.hasFreshLocalPair)
        let replacement = try await publish(output, pixels())
        #expect(!stream.hasFreshLocalPair)
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: replacement)
        #expect(stream.hasFreshLocalPair)
    }

    #if DEBUG
    @Test func fourCellChangesReachTrackerInBothDirections() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let cells = [68, 69, 84, 85]

        // Start at the luma boundary, avoiding device-dependent BGRA color conversion.
        func image(_ level: UInt8) throws -> CGImage {
            var grid = [UInt8](repeating: 40, count: 256)
            for i in cells { grid[i] = level }
            let provider = try #require(CGDataProvider(data: Data(grid) as CFData))
            let image = try #require(CGImage(width: 16, height: 16, bitsPerComponent: 8,
                bitsPerPixel: 8, bytesPerRow: 16, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
            #expect(ScreenFramePipeline.lumaSample16x16(image) == grid)
            return image
        }

        func enqueue(_ image: CGImage) throws -> Double {
            let sample = ScreenFramePipeline.lumaSample16x16(image)
            let host = LocalWindowObservation.now
            let wall = Date().timeIntervalSince1970
            try #require(output.cache.admit(timestamp: wall, sample: sample, now: wall))
            output.channel.continuation.yield(WindowSample(image: image, hostTimestamp: host,
                                                          timestamp: wall, sample: sample))
            return wall
        }

        // Read only the test snapshot. A pending visual change can pause freshness
        // even when the correct sequence has already reached the tracker.
        func trackedSequence() throws -> UInt32 {
            let owner = try #require(Mirror(reflecting: stream).descendant("localObservation") as? LocalWindowObservation)
            let tracker = try #require(Mirror(reflecting: owner).descendant("tracker") as? LocalObservationTracker)
            return try #require(tracker.lastFrameIdentity?.frameSeq)
        }

        let startTime = try enqueue(image(40))
        var current = try #require(await output.cache.awaitFreshFrame(since: startTime, now: startTime, timeout: .seconds(2)))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: current)
        try #require(stream.hasFreshLocalPair)
        for level: UInt8 in [80, 40] {
            let noise = try image(level == 80 ? 59 : 61)
            let stamp = Date().timeIntervalSince1970
            let drops = output.cache.metrics.deduplicatedCount
            #expect(!output.cache.admit(timestamp: stamp, sample: ScreenFramePipeline.lumaSample16x16(noise), now: stamp))
            #expect(output.cache.metrics.deduplicatedCount == drops + 1)
            #expect(try trackedSequence() == current.seq)

            let interrupted = stream.beginLocalAXRead()
            let patch = try image(level)
            let time = try enqueue(patch)
            #expect(output.cache.supersedes(current))
            #expect(stream.latest() == nil)
            let changed = try #require(await output.cache.awaitFreshFrame(since: time, now: time, timeout: .seconds(2)))
            #expect(changed.seq == current.seq + 1)
            #expect(changed.sample == ScreenFramePipeline.lumaSample16x16(patch))
            #expect(try trackedSequence() == changed.seq)
            stream.finishLocalAXRead(scan, read: interrupted, frame: changed)
            #expect(!stream.hasFreshLocalPair)

            // Confirm the stable patch, then obtain post-confirmation evidence.
            stream.syntheticStill = { patch }
            let confirmed = try #require(try await stream.frame(since: changed.timestamp.nextUp))
            #expect(confirmed.seq == changed.seq + 1)
            current = try #require(try await stream.frame(since: confirmed.timestamp.nextUp))
            #expect(current.seq == confirmed.seq + 1)
            #expect(current.sample == changed.sample)
            stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: current)
            #expect(try trackedSequence() == current.seq)
            #expect(stream.hasFreshLocalPair)
        }
        #expect(output.cache.metrics.admittedCount == 3)
        #expect(window.lookups == 0)
    }

    @Test(arguments: [false, true])
    func expiryRetiresOnlyTheOriginalPublication(newerAlreadyPublished: Bool) async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let first = try await publish(output, pixels(0))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: first)
        try #require(stream.hasFreshLocalPair)
        try await Task.sleep(for: .milliseconds(1650))
        if !newerAlreadyPublished { stream.retireExpiredFrame(first) }
        let next: CapturedObservationFrame
        if newerAlreadyPublished {
            let context = try #require(CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8,
                                                 bytesPerRow: 256, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let image = try #require(context.makeImage())
            stream.syntheticStill = { image }
            next = try #require(try await stream.frame())
            #expect(next.sample == first.sample)
        } else {
            next = try await publish(output, pixels(255))
        }
        let read = stream.beginLocalAXRead()
        stream.retireExpiredFrame(first)
        stream.finishLocalAXRead(scan, read: read, frame: next)
        #expect(stream.hasFreshLocalPair)
        #expect(stream.localObservationFreshness.frameIdentity?.frameSeq == next.seq)
    }

    @Test func changedPublicationDuringAXSendKeepsPendingChangeUntilFreshRead() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let first = try await publish(output, pixels(0))
        let expiredRead = stream.beginLocalAXRead()
        stream.finishLocalAXRead(scan, read: expiredRead, frame: first)
        try #require(stream.hasFreshLocalPair)
        try await Task.sleep(for: .milliseconds(1650))
        let changed = try await publish(output, pixels(255))
        stream.retireExpiredFrame(first, read: expiredRead)
        #expect(!stream.isCurrent(first))
        #expect(stream.isCurrent(changed))
        #expect(!stream.hasFreshLocalPair)
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: changed)
        #expect(stream.localObservationFreshness.frameIdentity?.frameSeq == changed.seq)
        #expect(stream.hasFreshLocalPair)
        #expect(stream.selectLocalFrame(changed)?.frameSeq == changed.seq)
        #expect(stream.selectLocalFrame(changed) == nil)
    }

    @Test func existingStillCanPairWithoutAnotherCapture() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        _ = try start(window, stream)
        let context = try #require(CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8,
                                             bytesPerRow: 256, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        var calls = 0
        stream.syntheticStill = { calls += 1; return image }
        let frame = try #require(try await stream.frame())
        stream.finishLocalAXRead(.init(bundleID: window.target.bundle, elements: []), read: stream.beginLocalAXRead(), frame: frame)
        #expect(stream.hasFreshLocalPair)
        #expect(calls == 1)
        #expect(window.lookups == 0)
    }
    #endif

    @Test func syntheticFirstPair() async throws {
        let window = SuppliedWindow()
        let buffer = try pixels()
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        var times: [Double] = []
        var staleAccepted = 0
        for index in 0..<40 {
            let stream = window.stream()
            defer { stream.close() }
            let output = try start(window, stream)
            let start = LocalWindowObservation.now
            let stale = index.isMultiple(of: 2)
            let frame = try await publish(output, buffer, time: start - (stale ? 5 : 0))
            stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: frame)
            let accepted = stream.hasFreshLocalPair
            if stale {
                if accepted { staleAccepted += 1 }
            } else if accepted {
                times.append((LocalWindowObservation.now - start) * 1000)
            }
        }
        #expect(staleAccepted == 0)
        try #require(times.count == 20)
        print("M1 synthetic only, output callback to first local pair, n=20 p95_ms=\(times.sorted()[18]) stale_accepted=\(staleAccepted)/20")
    }

    @Test func lateOldGenerationReadPreservesCurrentGenerationAndFutureResets() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let oldOutput = try start(window, stream)
        let oldFrame = try await publish(oldOutput, pixels(0))
        let oldRead = stream.beginLocalAXRead()

        window.bounds.origin.x += 12
        let moved = WindowCaptureScope(pid: 42, bundle: scan.bundleID, windowID: window.id,
                                       bounds: window.bounds, display: SuppliedWindow.display)
        stream.handleObservedLayoutChange(moved)
        let newOutput = try start(window, stream)
        let newFrame = try await publish(newOutput, pixels(255))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: newFrame)
        try #require(stream.hasFreshLocalPair)

        // Late read from retired generation must neither enter nor wipe current generation.
        stream.finishLocalAXRead(scan, read: oldRead, frame: oldFrame)
        #expect(stream.hasFreshLocalPair)
        #expect(stream.selectLocalFrame(newFrame) != nil)
        #expect(stream.selectLocalFrame(oldFrame) == nil)

        // A bogus future generation still forces a reset.
        let bogus = CapturedObservationFrame(seq: newFrame.seq + 1, jpeg: newFrame.jpeg,
                                             captureGeneration: newFrame.captureGeneration + 9,
                                             scope: newFrame.scope, sample: newFrame.sample,
                                             timestamp: newFrame.timestamp)
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: bogus)
        #expect(!stream.hasFreshLocalPair)
    }

    @Test func noticeInsideSettlingWindowBlocksUntilFreshPostWindowPair() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let watch = PinnedWindowWatch(pinnedPID: 42, overlayPIDs: [], ownAction: { false })
        stream.localPinnedWatch = watch
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])

        let first = try await publish(output, pixels(0))
        let read = stream.beginLocalAXRead()
        watch.rearm()
        watch.note(.layout, sourcePID: 42)
        // Executor still coalesces install burst during settling.
        #expect(watch.takeStale(ownAction: false) == false)
        stream.finishLocalAXRead(scan, read: read, frame: first)
        #expect(!stream.hasFreshLocalPair)
        #expect(stream.selectLocalFrame(first) == nil)

        // Fresh post-notice frame + AX recovers cleanly without starvation.
        let recovery = try await publish(output, pixels(255))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: recovery)
        #expect(stream.hasFreshLocalPair)
        #expect(stream.selectLocalFrame(recovery)?.frameSeq == recovery.seq)
        #expect(stream.selectLocalFrame(recovery) == nil)
    }

    @Test(arguments: [false, true])
    func latePublicationRecoveryIsFreshAndSingleUse(beforeSettle: Bool) async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let first = try await publish(output, pixels(40))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: first)
        try #require(stream.hasFreshLocalPair)
        let second = try await publish(output, pixels(140))
        try await Task.sleep(for: .milliseconds(420))
        let captured = LocalWindowObservation.now
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: second)
        let third = try await publish(output, pixels(230), time: beforeSettle ? captured : LocalWindowObservation.now)
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: third)
        let stale = CapturedObservationFrame(seq: third.seq, jpeg: third.jpeg,
                                             captureGeneration: third.captureGeneration, scope: third.scope,
                                             sample: third.sample, timestamp: third.timestamp - 10)
        #expect(!stream.takePreSettleRecovery(stale))
        #expect(!stream.isAuthorizedForDelivery(stale))
        #expect(stream.takePreSettleRecovery(third) == beforeSettle)
        #expect(!stream.takePreSettleRecovery(third))
        if beforeSettle {
            #expect(!stream.isAuthorizedForDelivery(third))
            #expect(stream.selectLocalFrame(third) == nil)
            #expect(stream.localObservationFreshness.frameIdentity?.frameSeq == second.seq)
        } else {
            #expect(stream.localObservationFreshness.frameIdentity?.frameSeq == third.seq)
        }
    }

    @Test(arguments: ["none", "own", "external", "undelivered"])
    func o1LatePictureNoticeGate(_ mode: String) async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let base = try await publish(output, pixels(0))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: base)
        try #require(stream.hasFreshLocalPair)
        let watch = PinnedWindowWatch(pinnedPID: 42, overlayPIDs: [], ownAction: { mode != "external" })
        defer { watch.stop() }
        stream.localPinnedWatch = watch
        if mode != "none" { watch.note(.document, sourcePID: 42) }
        let changed = try await publish(output, pixels(255))
        if mode == "external" || mode == "own" { watch.rearm() }
        try await Task.sleep(for: .milliseconds(420))
        let captured = LocalWindowObservation.now
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: changed)
        let late = try await publish(output, pixels(120), time: captured)
        try #require(stream.localObservationFreshness.frameIdentity?.frameSeq == changed.seq)
        #expect(stream.hasPendingLocalNotice == (mode != "none"))
        stream.retirePendingComparison(sequence: changed.seq)
        let retired = stream.localObservationFreshness.frameIdentity == nil
        print("O1G \(mode) retired=\(retired)")
        #expect(retired == (mode == "none" || mode == "own"))
        #expect(stream.hasPendingLocalNotice == (mode != "none"))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: late)
        #expect(!stream.hasFreshLocalPair && !stream.isAuthorizedForDelivery(late))
    }

    @Test func policyDeliversFirstFreshPairOnceAndRejectsDuplicates() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])

        let first = try await publish(output, pixels(0))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: first)
        try #require(stream.hasFreshLocalPair)

        // Backpressured first check retains the frame; unblocked check delivers exactly once.
        #expect(stream.selectLocalFrame(first, backpressured: true) == nil)
        let selected = try #require(stream.selectLocalFrame(first, backpressured: false))
        #expect(selected.frameSeq == first.seq)
        #expect(stream.selectLocalFrame(first, backpressured: false) == nil)

        // Equal-timestamp duplicate at stream boundary stays rejected.
        let dup = try await publish(output, pixels(255), time: stream.localObservationFreshness.frameIdentity?.timestamp ?? LocalWindowObservation.now)
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: dup)
        #expect(!stream.hasFreshLocalPair)
        #expect(stream.selectLocalFrame(dup) == nil)
    }

    #if DEBUG
    @Test func confirmedChangeInvalidationBlocksSameFrameAndSelectsPostCutoffFrameOnce() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])

        func solid(_ level: UInt8) throws -> CGImage {
            let grid = [UInt8](repeating: level, count: 256)
            let provider = try #require(CGDataProvider(data: Data(grid) as CFData))
            return try #require(CGImage(width: 16, height: 16, bitsPerComponent: 8,
                bitsPerPixel: 8, bytesPerRow: 16, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        }

        func enqueue(_ image: CGImage) throws -> Double {
            let sample = ScreenFramePipeline.lumaSample16x16(image)
            let host = LocalWindowObservation.now
            let wall = Date().timeIntervalSince1970
            try #require(output.cache.admit(timestamp: wall, sample: sample, now: wall))
            output.channel.continuation.yield(WindowSample(image: image, hostTimestamp: host,
                                                          timestamp: wall, sample: sample))
            return wall
        }

        let t0 = try enqueue(solid(40))
        let baseline = try #require(await output.cache.awaitFreshFrame(since: t0, now: t0, timeout: .seconds(2)))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: baseline)
        try #require(stream.hasFreshLocalPair)
        #expect(stream.selectLocalFrame(baseline)?.frameSeq == baseline.seq)
        #expect(stream.selectLocalFrame(baseline) == nil)

        // Single changed frame triggers pendingVisualChange; wait past visualSettleSeconds (0.35s)
        // with no second publication so checkPendingVisualChange settles it on beginLocalAXRead.
        let changedImage = try solid(200)
        let t1 = try enqueue(changedImage)
        let changed = try #require(await output.cache.awaitFreshFrame(since: t1, now: t1, timeout: .seconds(2)))
        try await Task.sleep(for: .milliseconds(420))

        // Fresh AX alone against the pre-cutoff frame N must stay blocked.
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: changed)
        #expect(!stream.hasFreshLocalPair)
        #expect(stream.selectLocalFrame(changed) == nil)

        // Genuinely post-cutoff frame N+1 + fresh AX recovers and selects once.
        stream.syntheticStill = { changedImage }
        let recovery = try #require(try await stream.frame(since: changed.timestamp.nextUp))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: recovery)
        #expect(stream.hasFreshLocalPair)
        #expect(stream.selectLocalFrame(recovery, backpressured: true) == nil)
        #expect(stream.selectLocalFrame(recovery, backpressured: false)?.frameSeq == recovery.seq)
        #expect(stream.selectLocalFrame(recovery, backpressured: false) == nil)
    }
    #endif

    @Test func stopAndPrivacyLossAreTerminalForPolicySelection() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])

        let first = try await publish(output, pixels(0))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: first)
        try #require(stream.hasFreshLocalPair)

        // Privacy denial terminates selection and resets evidence.
        #expect(stream.selectLocalFrame(first, backpressured: false, privacyAllowed: false) == nil)
        #expect(!stream.hasFreshLocalPair)
        #expect(stream.selectLocalFrame(first, backpressured: false, privacyAllowed: true) == nil)

        // Fresh post-denial pair works on a new policy instance, then close() is terminal.
        let second = try await publish(output, pixels(255))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: second)
        #expect(stream.selectLocalFrame(second)?.frameSeq == second.seq)
        stream.close()
        #expect(!stream.hasFreshLocalPair)
        #expect(stream.selectLocalFrame(second) == nil)
    }

    @Test func resetPreservesHardReasonUntilReauthorized() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let owner = LocalWindowObservation()
        let frame = try await publish(start(window, stream), pixels(0))
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        owner.attach(generation: frame.captureGeneration, revision: 0)
        owner.publish(frame, time: LocalWindowObservation.now, revision: 0)
        owner.finishRead(scan, read: owner.beginRead(consent: 1), frame: frame, revision: 0, consent: 1)
        #expect(owner.currentFreshness().invalidationReason == nil)

        owner.reset(.secureContentDetected(detail: "AX"))
        #expect(owner.currentFreshness().invalidationReason == .secureControlDetected)
        // A softer hold reset must never downgrade a harder security reason.
        owner.reset(.captureHeld(reason: .captureHeld))
        #expect(owner.currentFreshness().invalidationReason == .secureControlDetected)

        owner.reset(.stopRequested)
        #expect(owner.currentFreshness().invalidationReason == .scopeRevoked)

        // Fresh post-cutoff pair on a new authorized generation clears the reset reason.
        owner.attach(generation: frame.captureGeneration + 1, revision: 1)
        let recovery = CapturedObservationFrame(seq: frame.seq + 1, jpeg: frame.jpeg,
                                                captureGeneration: frame.captureGeneration + 1,
                                                scope: frame.scope, sample: frame.sample,
                                                timestamp: frame.timestamp + 0.1)
        owner.publish(recovery, time: LocalWindowObservation.now, revision: 1)
        owner.finishRead(scan, read: owner.beginRead(consent: 2), frame: recovery, revision: 1, consent: 2)
        #expect(owner.isFresh(sequence: recovery.seq))
        #expect(owner.currentFreshness().invalidationReason == nil)
    }

    #if DEBUG
    @Test func trackLocalTargetDetectsTargetOnlyTransition() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        _ = try start(window, stream)
        let grid = [UInt8](repeating: 40, count: 256)
        let provider = try #require(CGDataProvider(data: Data(grid) as CFData))
        let image = try #require(CGImage(width: 16, height: 16, bitsPerComponent: 8,
            bitsPerPixel: 8, bytesPerRow: 16, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        stream.syntheticStill = { image }
        let button = AXElementSnapshot(ref: 7, role: "AXButton", label: "Save", frame: [20, 20, 80, 30])
        let movedButton = AXElementSnapshot(ref: 7, role: "AXButton", label: "Save", frame: [60, 20, 80, 30])
        let f1 = try #require(try await stream.frame())
        stream.finishLocalAXRead(.init(bundleID: window.target.bundle, elements: [button]),
                                 read: stream.beginLocalAXRead(), frame: f1)
        try #require(stream.hasFreshLocalPair)
        #expect(stream.trackLocalTarget(id: "save", element: button) == .stationary)
        #expect(stream.selectLocalFrame(f1)?.frameSeq == f1.seq)

        // Same pixels via still refresh, moved target AX frame triggers a target-only transition.
        let f2 = try #require(try await stream.frame(since: f1.timestamp.nextUp))
        stream.finishLocalAXRead(.init(bundleID: window.target.bundle, elements: [movedButton]),
                                 read: stream.beginLocalAXRead(), frame: f2)
        let state = stream.localObservationFreshness
        #expect(state.frameIdentity?.frameSeq == f2.seq)
        #expect(stream.selectLocalFrame(f2)?.frameSeq == f2.seq)
        #expect(stream.selectLocalFrame(f2) == nil)
        stream.clearLocalTarget()
        #expect(stream.localObservationFreshness.frameIdentity?.frameSeq == f2.seq)
    }
    #endif

    @Test func noticeBetweenFinishReadAndScreenSendInvalidatesPair() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let watch = PinnedWindowWatch(pinnedPID: 42, overlayPIDs: [], ownAction: { false })
        watch.endSettlingForTesting()
        stream.localPinnedWatch = watch
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let f1 = try await publish(output, pixels(0))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: f1)
        try #require(stream.hasFreshLocalPair && !stream.hasPendingLocalNotice)

        // Notice arrives during suspended AX/voice send await, before sendScreenFrame.
        watch.note(.layout, sourcePID: 42)
        #expect(stream.hasPendingLocalNotice)
        #expect(!stream.hasFreshLocalPair)
        #expect(!stream.isAuthorizedForDelivery(f1))
    }

    @Test func transientFrameSettlingDuringMetadataAwaitBlocksJPEGDelivery() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])

        let f1 = try await publish(output, pixels(0))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: f1)
        try #require(stream.hasFreshLocalPair)
        #expect(stream.selectLocalFrame(f1)?.frameSeq == f1.seq)
        #expect(stream.isAuthorizedForDelivery(f1))

        // Transient single-frame change is eligible before metadata await (< 0.35s).
        let f2 = try await publish(output, pixels(255))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: f2)
        #expect(stream.isAuthorizedForDelivery(f2))
        // Non-consuming check remains true while still within settle window.
        #expect(stream.isAuthorizedForDelivery(f2))

        // Simulate metadata suspension crossing the 350ms settle cutoff (410ms).
        try await Task.sleep(for: .milliseconds(410))
        #expect(!stream.isAuthorizedForDelivery(f2))
        #expect(!stream.hasFreshLocalPair)

        // Window change retirement during metadata await also blocks JPEG delivery.
        let f3 = try await publish(output, pixels(0))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: f3)
        #expect(stream.isAuthorizedForDelivery(f3))
        stream.noteLocalWindowChange(at: LocalWindowObservation.now)
        #expect(!stream.isAuthorizedForDelivery(f3))
        #expect(!stream.hasFreshLocalPair)
    }

    @Test func privacyDeniedRejectsEvenFreshFrameDelivery() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let f1 = try await publish(output, pixels(0))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: f1)
        try #require(stream.hasFreshLocalPair)
        #expect(stream.isAuthorizedForDelivery(f1, privacyAllowed: true))
        #expect(!stream.isAuthorizedForDelivery(f1, privacyAllowed: false))
        #expect(!stream.hasFreshLocalPair)
        #expect(stream.localObservationFreshness.invalidationReason == .scopeRevoked)
    }

    @Test func retiringSupersededPlanRequiresNewPictureAndRead() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let base = try await publish(output, pixels(0))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: base)
        try #require(stream.hasFreshLocalPair)
        let probe = WindowPlanProbe(base, layoutRevision: stream.currentLayoutRevision)
        let change = try await publish(output, pixels(200))
        let priorRead = stream.beginLocalAXRead()
        stream.retireSupersededPlan(probe)
        stream.finishLocalAXRead(scan, read: priorRead, frame: change)
        #expect(!stream.isAuthorizedForDelivery(base))
        #expect(!stream.isAuthorizedForDelivery(change))
        let fresh = try await publish(output, pixels(255))
        #expect(!stream.hasFreshLocalPair)
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: fresh)
        #expect(stream.selectLocalFrame(fresh)?.frameSeq == fresh.seq)
        #expect(stream.selectLocalFrame(fresh) == nil)
    }

    @Test func advisoryNoticeCannotCoverLaterOrExternalChanges() throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        _ = try start(window, stream)
        let own = PinnedWindowWatch(pinnedPID: 42, overlayPIDs: [], ownAction: { true })
        stream.localPinnedWatch = own
        own.note(.layout, sourcePID: 42)
        own.rearm()
        let read = stream.beginLocalAXRead()
        #expect(stream.hasPriorActionNotice(for: read))
        own.note(.layout, sourcePID: 42)
        own.rearm()
        #expect(!stream.hasPriorActionNotice(for: read))
        let external = PinnedWindowWatch(pinnedPID: 42, overlayPIDs: [], ownAction: { false })
        stream.localPinnedWatch = external
        external.note(.document, sourcePID: 42)
        external.rearm()
        stream.localPinnedWatch = own
        own.note(.layout, sourcePID: 42)
        own.rearm()
        let mixed = stream.beginLocalAXRead()
        #expect(stream.hasPendingLocalNotice)
        #expect(!stream.hasPriorActionNotice(for: mixed))
    }

    @Test(arguments: ["external", "undelivered"])
    func pendingComparisonSurvivesUnresolvedNotice(_ mode: String) async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])
        let base = try await publish(output, pixels(0))
        stream.finishLocalAXRead(scan, read: stream.beginLocalAXRead(), frame: base)
        try #require(stream.hasFreshLocalPair)

        let watch = PinnedWindowWatch(pinnedPID: 42, overlayPIDs: [], ownAction: { mode == "undelivered" })
        defer { watch.stop() }
        stream.localPinnedWatch = watch
        watch.note(.document, sourcePID: 42)
        let changed = try await publish(output, pixels(255))
        if mode == "external" { watch.rearm() }
        let read = stream.beginLocalAXRead()
        stream.finishLocalAXRead(scan, read: read, frame: changed)
        try #require(stream.hasPendingLocalNotice)
        try #require(stream.localObservationFreshness.frameIdentity?.frameSeq == changed.seq)
        stream.retirePendingComparison(sequence: changed.seq)
        #expect(stream.localObservationFreshness.frameIdentity?.frameSeq == changed.seq)
        #expect(stream.hasPendingLocalNotice)
        #expect(!stream.hasFreshLocalPair)
        #expect(!stream.isAuthorizedForDelivery(changed))
    }

    @Test func postActionOwnNoticePreservesFrameCapturedAfterNotice() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        defer { stream.close() }
        let output = try start(window, stream)
        let watch = PinnedWindowWatch(pinnedPID: 42, overlayPIDs: [], ownAction: { true })
        watch.endSettlingForTesting()
        stream.localPinnedWatch = watch
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [])

        // Own action leaves a deferred notice, then a newer frame is captured 50 ms later.
        watch.note(.layout, sourcePID: 42)
        try await Task.sleep(for: .milliseconds(50))
        let postNotice = try await publish(output, pixels(0))
        let read = stream.beginLocalAXRead()
        watch.rearm()
        stream.finishLocalAXRead(scan, read: read, frame: postNotice)
        #expect(stream.hasFreshLocalPair)
        #expect(stream.isAuthorizedForDelivery(postNotice))

        // Two notices before discard must retain the latest notice timestamp, blocking an in-between frame.
        watch.endSettlingForTesting()
        watch.note(.layout, sourcePID: 42)
        try await Task.sleep(for: .milliseconds(25))
        let between = try await publish(output, pixels(255))
        try await Task.sleep(for: .milliseconds(25))
        watch.note(.layout, sourcePID: 42)
        let r2 = stream.beginLocalAXRead()
        watch.rearm()
        stream.finishLocalAXRead(scan, read: r2, frame: between)
        #expect(!stream.hasFreshLocalPair)
        #expect(!stream.isAuthorizedForDelivery(between))
    }
}
