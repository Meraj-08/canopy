import ApplicationServices
import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct PipWatchTests {
    // Opaque identities only. The injected reader never performs an AX query.
    private func target(_ id: pid_t = 100_002) throws -> DesktopTarget {
        try #require(DesktopTarget(pid: 100_001, bundle: "test.fixture", window: AXUIElementCreateApplication(id)))
    }

    @Test func onlyOneUnambiguousWholeLabel() throws {
        for (kind, active, done) in [(PipWatchKind.build, "Building…", "Build succeeded"),
                                     (.download, "Downloading 100%", "Download complete."),
                                     (.export, "Exporting...", "Export finished")] {
            #expect(kind.signal(active) == .running)
            #expect(kind.signal(done) == .completed)
            #expect(kind.signal(kind.rawValue + " failed") == .failed)
            #expect(kind.signal("Log: " + done) == nil)
            #expect(kind.signal(done + "\nOpen Terminal") == nil)
            #expect(try PipWatchReader.candidate(kind: kind, labels: [done, done], alreadyMatched: false) == .completed)
            #expect(throws: (any Error).self) {
                try PipWatchReader.candidate(kind: kind, labels: [active, done], alreadyMatched: false)
            }
            #expect(throws: (any Error).self) {
                try PipWatchReader.candidate(kind: kind, labels: [done], alreadyMatched: true)
            }
        }
        #expect(PipWatchKind.export.signal("Exporting 101%") == nil)
        #expect(PipWatchKind.download.signal("Build failed") == nil)
    }

    @Test func genericLogTextIsNotAStatus() {
        for text in ["Building", "Build succeeded"] {
            #expect(PipWatchKind.build.signal(text) != nil)
            #expect(!PipWatchReader.acceptsStatus(role: "AXStaticText", statusParent: false, titlesProgress: false))
        }
        #expect(PipWatchReader.acceptsStatus(role: "AXStaticText", statusParent: true, titlesProgress: false))
        #expect(PipWatchReader.acceptsStatus(role: "AXStaticText", statusParent: false, titlesProgress: true))
        #expect(PipWatchReader.acceptsStatus(role: "AXProgressIndicator", statusParent: false, titlesProgress: false))
    }

    @Test func gridCannotHideASecondDownload() throws {
        for role in ["AXToolbar", "AXGrid", "AXCell"] {
            #expect(PipWatchReader.isContainer(role))
        }
        let first = try PipWatchReader.candidate(kind: .download, labels: ["Downloading"], alreadyMatched: false)
        #expect(throws: (any Error).self) {
            try PipWatchReader.candidate(kind: .download, labels: ["Downloading"], alreadyMatched: first != nil)
        }
        let clip = CGRect(x: 0, y: 0, width: 100, height: 80)
        #expect(throws: (any Error).self) {
            try PipWatchReader.validateUnknownChildren(frame: clip, clip: clip)
        }
        try PipWatchReader.validateUnknownChildren(frame: clip.offsetBy(dx: 100, dy: 0), clip: clip)
    }

    @Test func clippedRowsAreSkippedButBadGeometryFails() throws {
        let clip = CGRect(x: 0, y: 0, width: 120, height: 80)
        let rows = [0, 80, 120].map { CGRect(x: 0, y: $0, width: 120, height: 40) }
        let visible = try rows.compactMap { try PipWatchReader.clippedRegion($0, within: clip) }
        #expect(visible == [rows[0]])
        #expect(throws: (any Error).self) { try PipWatchReader.clippedRegion(.zero, within: clip) }
    }

    @Test func clippedIndicatorDoesNotConflictInEitherOrder() throws {
        let viewport = CGRect(x: 0, y: 0, width: 200, height: 80)
        let inside = CGRect(x: 5, y: 5, width: 100, height: 20)
        let outside = inside.offsetBy(dx: 0, dy: 90)
        for frames in [[inside, outside], [outside, inside]] {
            var found = false
            for frame in frames {
                guard try PipWatchReader.clippedRegion(frame, within: viewport) != nil else { continue }
                found = try PipWatchReader.candidate(kind: .download, labels: ["Downloading"],
                                                     alreadyMatched: found) == .running
            }
            #expect(found)
        }
    }

    @Test func reusedLabelCannotConfirmAnotherProgressControl() async throws {
        let window = try target()
        let label = AXUIElementCreateApplication(100_003)
        let first = PipWatchHandle(label, progress: AXUIElementCreateApplication(100_004))
        let next = PipWatchHandle(label, progress: AXUIElementCreateApplication(100_005))
        #expect(first != next)
        #expect(first != PipWatchHandle(label))
        var reads = 0
        let watch = PipWatchController(wait: {}, observeFocus: { _, _ in {} }, read: { _, _ in
            reads += 1
            return PipWatchReading(handle: reads == 1 ? first : next, signal: reads == 1 ? .running : .completed)
        })
        watch.prepare(window)
        let task = try #require(watch.start(.download, hints: false) { window })
        await task.value
        #expect(reads == 2)
        guard case .notice(let message) = watch.phase else { Issue.record("Expected stop"); return }
        #expect(message.hasPrefix("Watch stopped"))
    }

    @Test func focusRoundTripBetweenPollsRevokesWatch() async throws {
        let window = try target()
        var changed: PipWatchFocus.Callback?
        var removed = false
        var reads = 0
        let watch = PipWatchController(wait: { changed?() }, observeFocus: { pid, notify in
            #expect(pid == window.pid)
            changed = notify
            return { removed = true }
        }, read: { _, _ in
            reads += 1
            return PipWatchReading(handle: .init(window.window!), signal: reads == 1 ? .running : .completed)
        })
        watch.prepare(window)
        let task = try #require(watch.start(.build, hints: false) { window })
        await task.value
        #expect(reads == 1)
        #expect(removed && watch.phase == .closed)
        watch.prepare(window)
        changed?()
        #expect(watch.phase == .choosing(window.bundle))
        let unsupported = PipWatchController(observeFocus: { _, _ in nil })
        unsupported.prepare(window)
        #expect(unsupported.start(.build, hints: false) { window } == nil)
    }

    @Test func explicitStartAndWrittenOutcomeOnly() async throws {
        let window = try target()
        let handle = PipWatchHandle(AXUIElementCreateApplication(100_004))
        for kind in PipWatchKind.allCases {
            for outcome in [PipWatchKind.Signal.failed, .completed] {
                var reads = 0
                let watch = PipWatchController(wait: {}, observeFocus: { _, _ in {} }, read: { _, _ in
                    reads += 1
                    return PipWatchReading(handle: handle, signal: reads == 1 ? .running : outcome)
                })
                #expect(watch.start(kind, hints: false) { window } == nil)
                watch.prepare(window)
                #expect(reads == 0)
                let hints = outcome == .failed
                let task = try #require(watch.start(kind, hints: hints) { window })
                await task.value
                #expect(reads == 2)
                #expect(watch.phase == .notice(kind.result(outcome, hints: hints)))
                #expect(kind.result(outcome, hints: true).count > kind.result(outcome, hints: false).count)
                #expect(watch.start(kind, hints: false) { window } == nil)
            }
        }
    }

    @Test func failClosedAcrossObservationBoundary() async throws {
        enum Change: CaseIterable { case old, missing, switched, replaced, cancelled, late, expired, gap }
        let window = try target()
        let other = try target(100_003)
        let handle = PipWatchHandle(AXUIElementCreateApplication(100_004))
        let replacement = PipWatchHandle(AXUIElementCreateApplication(100_005))
        for change in Change.allCases {
            var clock = ContinuousClock.now
            var current = window
            var reads = 0
            weak var active: PipWatchController?
            let watch = PipWatchController(now: { clock }, wait: {
                if change == .gap { clock += .seconds(9) }
                if change == .expired { clock += .seconds(600) }
            }, observeFocus: { _, _ in {} }, read: { _, _ in
                reads += 1
                if reads == 1 && change != .old { return PipWatchReading(handle: handle, signal: .running) }
                switch change {
                case .missing: return nil
                case .switched: current = other
                case .cancelled: active?.dismiss()
                case .late: clock += .seconds(3)
                default: break
                }
                return PipWatchReading(handle: change == .replaced ? replacement : handle, signal: .completed)
            })
            active = watch
            watch.prepare(window)
            let task = try #require(watch.start(.build, hints: false) { current })
            await task.value
            #expect(watch.phase != .notice(PipWatchKind.build.result(.completed, hints: false)))
            switch change {
            case .switched, .cancelled: #expect(watch.phase == .closed)
            case .expired, .gap, .old: #expect(reads == 1)
            default: #expect(reads == 2)
            }
        }
    }

    @Test func privateAndStopRevokeScope() throws {
        let scope = try target()
        let other = try target(100_003)
        let session = LiveSessionController(defaults: UserDefaults(suiteName: UUID().uuidString)!, foreground: { scope })
        let watch = session.pipWatch
        watch.prepare(session.pipWatchTarget())
        #expect(watch.start(.export, hints: true) { other } == nil)
        watch.prepare(session.pipWatchTarget())
        session.conversations.setPrivate(true)
        #expect(session.pipWatchTarget() == nil)
        #expect(watch.phase == .closed)
        session.conversations.setPrivate(false)
        watch.prepare(session.pipWatchTarget())
        #expect(watch.phase == .choosing(scope.bundle))
        session.emergencyStop()
        #expect(watch.phase == .closed)
        #expect(!session.isRunning)
        #expect(session.conversations.selectedConversation?.entries.isEmpty != false)
    }
}
