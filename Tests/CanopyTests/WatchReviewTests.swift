import ApplicationServices
import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

/// Only opaque handles and injected observations. No native monitor or live AX read.
@MainActor
struct WatchReviewTests {
    @Test func rawStatusValuesCannotHideConflicts() throws {
        func signal(_ value: Any?, max: Any? = 1, label: String = "Upload complete",
                    progress: Bool = true) throws -> PipWatchKind.Signal? {
            try PipWatchReader.status(kind: .upload, labels: [label, ""], value: value,
                                      progress: progress, maximum: max, alreadyMatched: false).0
        }
        let quarter = NSNumber(value: 0.25)
        #expect(throws: (any Error).self) { try signal(quarter) }
        #expect(throws: (any Error).self) { try signal(quarter, label: "Upload has finished") }
        #expect(throws: (any Error).self) { try signal(1, max: nil) }
        #expect(throws: (any Error).self) { try signal(NSNumber(value: true)) }
        #expect(throws: (any Error).self) { try signal(1, max: true) }
        #expect(throws: (any Error).self) { try signal(1, progress: false) }
        #expect(throws: (any Error).self) { try signal(NSNull()) }
        #expect(throws: (any Error).self) { try signal(Double.nan) }
        #expect(throws: (any Error).self) { try signal(2) }
        #expect(throws: (any Error).self) { try signal(NSAttributedString(string: "Upload cancelled")) }
        #expect(try signal(NSAttributedString(string: "Upload complete")) == .completed)
        #expect(try signal(quarter, label: "Uploading") == .running)
        #expect(try signal(quarter, label: "Upload failed") == .failed)
        #expect(try signal(25, max: 25) == .completed)
        #expect(try signal(1, label: "") == nil)
        #expect(try signal(1, label: "Uploading") == .running)
    }

    @Test func cancellationContradictsStaleCompletionOnSameControl() throws {
        // A title left over from a prior upload and a fresh AX value.
        let labels = ["Upload complete", "", "Upload cancelled"]
        let verdict = try? PipWatchReader.candidate(kind: .upload, labels: labels, alreadyMatched: false)
        #expect(verdict != .completed)
        #expect(throws: (any Error).self) {
            try PipWatchReader.candidate(kind: .upload, labels: ["Upload has finished", "Cancelled"],
                                         alreadyMatched: false)
        }
    }

    @Test(arguments: [false, true])
    func changeDuringTerminalReadRequiresFreshSample(changeAgain: Bool) async throws {
        let window = AXUIElementCreateApplication(100_002)
        let target = try #require(DesktopTarget(pid: 100_001, bundle: "test.fixture", window: window))
        var wake: PipWatchFocus.Callback?
        var reads = 0
        let instant = ContinuousClock.now
        let watch = PipWatchController(
            now: { instant },
            observeFocus: { _, _ in {} },
            observeEvents: { _, _, change, _ in
                wake = change
                change() // Start the second sample immediately.
                return {}
            },
            bind: { _ in { true } },
            read: { _, _ in
                reads += 1
                let handle = PipWatchHandle(window)
                if reads == 1 { return .init(handle: handle, signal: .running) }
                if reads == 2 {
                    // The status leaf was sampled, then changed before the scan returned.
                    wake?()
                    return .init(handle: handle, signal: .completed)
                }
                if changeAgain {
                    wake?()
                    return .init(handle: handle, signal: .completed)
                }
                return .init(handle: handle, signal: .failed)
            })
        watch.prepare(target, kind: .upload)
        let started = watch.startBackground(hints: false, current: { target }, allowed: { true })
        let task = try #require(started)
        await task.value
        #expect(watch.phase != .notice(PipWatchKind.upload.result(.completed, hints: false)))
        #expect(reads == 3)
        if changeAgain {
            guard case .notice(let message) = watch.phase else { Issue.record("Missing notice"); return }
            #expect(message.hasPrefix("Watch stopped"))
        } else {
            #expect(watch.phase == .notice(PipWatchKind.upload.result(.failed, hints: false)))
        }
    }
}
