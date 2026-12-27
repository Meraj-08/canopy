import ApplicationServices
import CanopyBrainClient
import Combine
import Foundation
import Testing
@testable import Canopy

@MainActor
struct PipWatchTests {
    // Opaque identities only. The injected reader never performs an AX query.
    private func target(_ id: pid_t = 100_002) throws -> DesktopTarget {
        try #require(DesktopTarget(pid: 100_001, bundle: "test.fixture", window: AXUIElementCreateApplication(id)))
    }

    @Test func namedCommandWaitsForExplicitStart() throws {
        let window = try target()
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = LiveSessionController(defaults: defaults, foreground: { window })
        session.selectMode(.background)
        let text = "Tell me when this says Approved"
        try #require(LiveSessionController.WatchSubmission.classify(text, mode: .background) != nil)
        #expect(session.sendCommand(text, mode: .background))
        #expect(session.pipWatch.phase == .choosing(window.bundle))
        #expect(session.pipWatch.notification == .named("Approved"))
        #expect(session.statusLine == "Review the window and exact text, then choose Start watching.")
    }

    @Test(arguments: [false, true])
    func namedWatchConfirmsMatchesInTheWindowAndDistinguishesAlreadyTrue(alreadyTrue: Bool) async throws {
        let original = try target()
        let different = try target(100_009)
        let handle = PipWatchHandle(try #require(original.window))
        let label = PipWatchHandle(AXUIElementCreateApplication(100_010))
        var foreground = original
        var reads = 0
        var wake: PipWatchFocus.Callback?
        var notices: [String] = []
        let watch = PipWatchController(observeFocus: { _, _ in {} }, observeEvents: { _, _, changed, _ in
            foreground = different
            wake = changed
            changed()
            return {}
        }, bind: { _ in { true } }, read: { target, _ in
            #expect(target == original)
            reads += 1
            let found = alreadyTrue || reads > 1
            return .init(handle: handle, signal: found ? .completed : .running, windowID: 7,
                         namedMatch: found ? label : nil, windowTitle: "Review")
        })
        let listener = watch.$phase.sink { if case .notice(let text) = $0 { notices.append(text) } }
        defer { listener.cancel() }
        watch.prepare(original, notification: .named("Approved"))
        #expect(reads == 0)
        let started = watch.startBackground(hints: false, current: { foreground }, allowed: { true })
        let task = try #require(started)
        await task.value
        wake?()
        #expect(reads == (alreadyTrue ? 2 : 3))
        #expect(notices.count == 1)
        let notice = try #require(notices.first)
        #expect(notice.contains("“Review”"))
        #expect(notice.contains("“Approved”"))
        #expect(notice.contains(" at "))
        #expect(notice.contains("already showed") == alreadyTrue)
    }

    @Test(arguments: ["window", "label", "reverted", "expired", "access"])
    func namedWatchRejectsAnUnconfirmedReading(change: String) async throws {
        let original = try target()
        let handle = PipWatchHandle(try #require(original.window))
        let label = PipWatchHandle(AXUIElementCreateApplication(100_010))
        var instant = ContinuousClock.now
        var reads = 0
        let watch = PipWatchController(now: { instant }, wait: {}, observeFocus: { _, _ in {} },
                                       bind: { _ in { true } }, read: { _, _ in
            reads += 1
            switch reads {
            case 1: return .init(handle: handle, signal: .running, windowID: 7)
            case 2: return .init(handle: handle, signal: .completed, windowID: 7, namedMatch: label)
            default:
                if change == "expired" { instant += .seconds(600) }
                if change == "access" { return nil }
                let result = change == "label" ? PipWatchHandle(AXUIElementCreateApplication(100_011)) : label
                return .init(handle: handle, signal: change == "reverted" ? .running : .completed,
                             windowID: change == "window" ? 8 : 7, namedMatch: result)
            }
        })
        watch.prepare(original, notification: .named("Approved"))
        let started = watch.startBackground(hints: false, current: { original }, allowed: { true })
        let task = try #require(started)
        await task.value
        #expect(reads == 3)
        if change == "expired" {
            guard case .timedOut = watch.screen?.phase else { Issue.record("Expected timeout"); return }
        } else {
            guard case .lost = watch.screen?.phase else { Issue.record("Expected loss"); return }
        }
    }

    @Test(arguments: [false, true])
    func namedWatchStopsOnWindowClosureOrCancel(closed: Bool) async throws {
        let original = try target()
        let handle = PipWatchHandle(try #require(original.window))
        var reads = 0
        var stop: PipWatchFocus.Callback?
        var removals = 0
        var cancel: PipWatchFocus.Callback?
        let watch = PipWatchController(observeFocus: { _, _ in {} }, observeEvents: { _, _, wake, revoke in
            stop = revoke
            wake()
            return { removals += 1 }
        }, bind: { _ in { true } }, read: { _, _ in
            reads += 1
            if reads == 1 { return .init(handle: handle, signal: .running) }
            if reads == 3 {
                if closed { stop?() } else { cancel?() }
            }
            return .init(handle: handle, signal: .completed, namedMatch: handle)
        })
        cancel = { [weak watch] in
            watch?.receive(.stopWatching, hints: false, current: { original }, allowed: { true })
        }
        watch.prepare(original, notification: .named("Approved"))
        let started = watch.startBackground(hints: false, current: { original }, allowed: { true })
        let task = try #require(started)
        await task.value
        stop?()
        #expect(reads == 3 && removals == 1)
        if closed { #expect(watch.phase == .notice("Watch stopped. The selected window closed.")) }
        else { #expect(watch.phase == .closed) }
    }

    @Test func namedWatchRequiresConsistentFieldsAndNoSubstrings() throws {
        for label in ["Not approved", "Not Approved", "Approved by nobody yet", "Approved\nUnverified", "Approved."] {
            #expect(try !PipWatchReader.matchesNamedText("Approved", labels: [label], alreadyMatched: false))
        }
        #expect(try PipWatchReader.matchesNamedText("Approved", labels: ["", "Approved"], alreadyMatched: false))
        #expect(throws: PipWatchStop.ambiguousText) {
            try PipWatchReader.matchesNamedText("Approved", labels: ["Approved", "Pending"], alreadyMatched: false)
        }
        #expect(throws: PipWatchStop.ambiguousText) {
            try PipWatchReader.matchesNamedText("Approved", labels: ["Approved"], alreadyMatched: true)
        }
    }

    @Test func onlyOneUnambiguousWholeLabel() throws {
        for (kind, active, done) in [(PipWatchKind.build, "Building…", "Build succeeded"),
                                     (.upload, "Uploading 15%", "Upload complete"),
                                     (.render, "Rendering…", "Render finished"),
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
        let watch = PipWatchController(wait: {}, observeFocus: { _, _ in {} }, bind: { _ in { true } }, read: { _, _ in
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

    @Test func lifecycleRevocationBetweenPollsStopsWatch() async throws {
        let window = try target()
        var changed: PipWatchFocus.Callback?
        var removed = false
        var reads = 0
        let watch = PipWatchController(wait: { changed?() }, observeFocus: { pid, notify in
            #expect(pid == window.pid)
            changed = notify
            return { removed = true }
        }, bind: { _ in { true } }, read: { _, _ in
            reads += 1
            return PipWatchReading(handle: .init(window.window!), signal: reads == 1 ? .running : .completed)
        })
        watch.prepare(window)
        let task = try #require(watch.start(.build, hints: false) { window })
        await task.value
        #expect(reads == 1)
        #expect(removed && watch.phase == .notice("Watch stopped. Pip lost track of the selected job or window."))
        watch.prepare(window)
        changed?()
        #expect(watch.phase == .choosing(window.bundle))
        let unsupported = PipWatchController(observeFocus: { _, _ in nil }, bind: { _ in { true } })
        unsupported.prepare(window)
        #expect(unsupported.start(.build, hints: false) { window } == nil)
    }

    @Test func resultAttributesStatusToWindow() {
        #expect(PipWatchKind.upload.result(.completed, hints: false) == "The window reports upload completion.")
        #expect(PipWatchKind.render.result(.failed, hints: false) == "The window reports render failure.")
    }

    @Test(arguments: [false, true])
    func explicitStartAndWrittenOutcomeOnly(hints: Bool) async throws {
        let window = try target()
        let handle = PipWatchHandle(AXUIElementCreateApplication(100_004))
        for kind in PipWatchKind.allCases {
            for outcome in [PipWatchKind.Signal.failed, .completed] {
                var reads = 0
                let watch = PipWatchController(wait: {}, observeFocus: { _, _ in {} }, bind: { _ in { true } }, read: { _, _ in
                    reads += 1
                    return PipWatchReading(handle: handle, signal: reads == 1 ? .running : outcome)
                })
                #expect(watch.start(kind, hints: false) { window } == nil)
                watch.prepare(window)
                #expect(reads == 0)
                let task = try #require(watch.start(kind, hints: hints) { window })
                await task.value
                #expect(reads == 3)
                let expected = kind.result(outcome, hints: hints)
                #expect(watch.phase == .notice(expected))
                switch watch.screen?.phase {
                case .failed(let result), .finished(let result):
                    #expect(result.headline == expected)
                    #expect(result.kind == kind)
                default: Issue.record("Missing result card")
                }
                #expect(kind.result(outcome, hints: true).count > kind.result(outcome, hints: false).count)
                #expect(watch.start(kind, hints: false) { window } == nil)
            }
        }
    }

    @Test func exportAdviceRequiresConfirmedDiskFailure() async throws {
        let window = try target()
        let handle = PipWatchHandle(AXUIElementCreateApplication(100_004))
        let kind = PipWatchKind.export
        let full = "Export failed: Not enough disk space."
        #expect(kind.signal(full) == .failed)
        #expect(kind.signal("Earlier export failed: disk full") == nil)
        #expect(!kind.result(.failed, hints: false, diskFull: true).contains("disk"))
        for labels in [["Export failed", "Export failed"], [full, "Export failed"], ["Export failed", full], [full, full]] {
            var readings = ["Exporting"] + labels
            let watch = PipWatchController(wait: {}, observeFocus: { _, _ in {} }, bind: { _ in { true } }, read: { _, _ in
                guard !readings.isEmpty else { return nil }
                let label = readings.removeFirst()
                guard let signal = kind.signal(label) else { return nil }
                return PipWatchReading(handle: handle, signal: signal, diskFull: kind.reportsFullDisk(label))
            })
            watch.prepare(window)
            let task = try #require(watch.start(kind, hints: true) { window })
            await task.value
            let expected = labels == [full, full] ? "The window says the export failed. Check the space on your disk."
                : "The window says the export failed. Check the message there."
            #expect(watch.phase == .notice(expected))
            guard case .failed(let result) = watch.screen?.phase else { Issue.record("Missing failure card"); return }
            #expect(result.headline == expected)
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
            }, observeFocus: { _, _ in {} }, bind: { _ in { true } }, read: { _, _ in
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
        session.enterPlanOnly()
        #expect(session.pipWatchTarget() == nil)
        session.selectMode(.background)
        watch.prepare(session.pipWatchTarget())
        #expect(watch.phase == .choosing(scope.bundle))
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

    @Test func failureOnlyEndsQuietlyAfterRunningAtOneHundredPercent() async throws {
        let window = try target()
        let handle = PipWatchHandle(window.window!)
        for terminal in [PipWatchKind.Signal.completed, .failed] {
            var reads = 0
            let watch = PipWatchController(wait: {}, observeFocus: { _, _ in {} }, bind: { _ in { true } },
                                           read: { _, _ in
                reads += 1
                let signal: PipWatchKind.Signal = reads < 3 ? .running : terminal
                return .init(handle: handle, signal: signal, percent: reads == 2 ? 100 : nil)
            })
            watch.prepare(window, kind: .build, notification: .failureOnly, language: .hinglish)
            #expect(watch.selectedKind == .build && reads == 0)
            let task = try #require(watch.start(.build, hints: false) { window })
            await task.value
            #expect(reads == 4)
            if terminal == .completed {
                #expect(watch.phase == .ended("Watch khatam ho gaya."))
            } else {
                #expect(watch.phase == .notice("Window ke status ke mutabik build fail ho gaya."))
            }
        }
    }

    @Test func offlineTransitionAndSleep() async throws {
        let window = try target()
        let handle = PipWatchHandle(window.window!)
        #expect(PipWatchKind.build.signal("Build succeeded. Click Send now") == nil)
        for terminal in [PipWatchKind.Signal.completed, .failed] {
            for sleep in [false, true] {
                let start = ContinuousClock.now
                var clock = start
                var reading = false
                var samples = [Double]()
                var notices = [(String, Double)]()
                var reads = 0
                let sequence: [PipWatchKind.Signal] = [.running, .running, terminal, terminal]
                let watch = PipWatchController(now: { clock }, wait: {
                    if sleep && reads == 2 { clock += .seconds(900) }
                }, observeFocus: { _, _ in {} }, bind: { _ in { true } }, read: { _, _ in
                    #expect(!reading)
                    reading = true
                    defer { reading = false }
                    await Task.yield()
                    guard reads < sequence.count else { return nil }
                    samples.append(elapsed(start))
                    reads += 1
                    return .init(handle: handle, signal: sequence[reads - 1], percent: reads == 2 ? 100 : nil)
                })
                let listener = watch.$phase.sink {
                    if case .notice(let text) = $0 { notices.append((text, elapsed(start))) }
                }
                defer { listener.cancel() }
                watch.prepare(window)
                let task = try #require(watch.start(.build, hints: false) { window })
                await task.value
                #expect(reads == (sleep ? 2 : 4))
                print("Transition fixture", terminal, sleep, reads, start.duration(to: .now))
                let expected = terminal == .failed ? "The window reports build failure."
                    : "The window reports build completion."
                if !sleep {
                    #expect(notices.map { $0.0 } == [expected])
                    #expect(notices.first.map { $0.1 >= samples.last! } == true)
                    print("W01", terminal, samples, notices)
                }
                #expect((watch.phase == .notice(expected)) == !sleep)
                #expect(watch.start(.build, hints: false) { window } == nil)
            }
        }
    }

    @Test func rejectsAtExactTimingCutoffs() async throws {
        enum Limit: CaseIterable { case read, gap, expiry }
        let window = try target()
        let handle = PipWatchHandle(window.window!)
        let success = PipWatchController.Phase.notice(PipWatchKind.build.result(.completed, hints: false))
        for limit in Limit.allCases {
            for offset in [-1, 0, 1] {
                let start = ContinuousClock.now
                var clock = start
                var reading = false
                var reads = 0
                let watch = PipWatchController(now: { clock }, wait: {
                    switch limit {
                    case .gap: clock += .seconds(8) + .milliseconds(offset)
                    case .expiry: clock += .seconds(reads == 100 ? 5 : 6)
                    case .read: break
                    }
                }, observeFocus: { _, _ in {} }, bind: { _ in { true } }, read: { _, _ in
                    #expect(!reading)
                    reading = true
                    defer { reading = false }
                    await Task.yield()
                    reads += 1
                    let firstTerminal = limit == .expiry ? 101 : 2
                    let terminal = reads >= firstTerminal
                    if limit == .expiry && reads == firstTerminal { clock += .seconds(1) + .milliseconds(offset) }
                    if limit == .read && reads == firstTerminal { clock += .seconds(2) + .milliseconds(offset) }
                    return .init(handle: handle, signal: terminal ? .completed : .running)
                })
                watch.prepare(window)
                let task = try #require(watch.start(.build, hints: false) { window })
                await task.value
                #expect(watch.start(.build, hints: false) { window } == nil)
                print("Timing fixture", limit, offset, reads, start.duration(to: .now))
                if limit == .expiry {
                    #expect(reads == (offset < 0 ? 102 : 101))
                    #expect(watch.phase == (offset < 0 ? success : .notice("Watch ended after 10 minutes.")))
                } else {
                    #expect((watch.phase == success) == (offset < 0))
                    #expect(reads == (offset < 0 ? 3 : (limit == .gap ? 1 : 2)))
                }
            }
        }
    }

    @Test func recycledIdentityAndResetProgressAreUnavailable() throws {
        let element = AXUIElementCreateApplication(100_006)
        let owner = AXUIElementCreateApplication(100_007)
        let old = PipWatchHandle(element, lineage: [.init(element: owner, role: "AXGroup", identifier: "job-A")])
        let recycled = PipWatchHandle(element, lineage: [.init(element: owner, role: "AXGroup", identifier: "job-B")])
        let running = PipWatchReading(handle: old, signal: .running, percent: 70)
        #expect(!PipWatchReading(handle: recycled, signal: .completed).continues(running))
        #expect(!PipWatchReading(handle: old, signal: .running, percent: 1).continues(running))
        #expect(!PipWatchReading(handle: old, signal: .running, reportsStart: true).continues(running))
        #expect(PipWatchReader.isRecyclable("AXRow"))
        #expect(PipWatchReader.isRecyclable("AXGrid"))
        #expect(!PipWatchReader.isRecyclable("AXStatusBar"))
    }

    @Test func revokingInFlightReadRemovesObserverAndFencesReplacement() async throws {
        let original = try target()
        let replacement = try target(100_008)
        let a = PipWatchHandle(original.window!)
        let b = PipWatchHandle(replacement.window!)
        var revoked: PipWatchFocus.Callback?
        var removed = 0
        var reads = 0
        let (readBegan, signalBegan) = AsyncStream<Void>.makeStream()
        var release: CheckedContinuation<Void, Never>?
        let watch = PipWatchController(wait: {}, observeFocus: { _, callback in
            revoked = callback
            return { removed += 1 }
        }, bind: { _ in { true } }, read: { target, _ in
            reads += 1
            if target == replacement {
                return .init(handle: b, signal: reads == 3 ? .running : .failed)
            }
            if reads == 1 { return .init(handle: a, signal: .running) }
            await withCheckedContinuation { continuation in
                release = continuation
                signalBegan.yield(())
                signalBegan.finish()
            }
            return .init(handle: a, signal: .completed)
        })
        watch.prepare(original)
        let first = try #require(watch.start(.build, hints: false) { original })
        for await _ in readBegan { break }
        let stale = revoked
        stale?()
        #expect(removed == 1)
        watch.prepare(replacement)
        let second = try #require(watch.start(.download, hints: false) { replacement })
        stale?()
        release?.resume()
        await first.value
        await second.value
        #expect(reads == 5 && removed == 2)
        #expect(watch.phase == .notice(PipWatchKind.download.result(.failed, hints: false)))
    }

    // Exercise the controller boundary without toggling OS state or permissions.
    @Test func delayedTerminalAfterScopeChange() async throws {
        enum Change: CaseIterable { case stop, lock, privateMode, switched, permissionLoss, mutation }
        let window = try target()
        let other = try target(100_009)
        for change in Change.allCases {
            let start = ContinuousClock.now
            var current: DesktopTarget? = window
            var unlocked = true
            var permitted = true
            var observers = 0
            var reads = 0
            var job = "A"
            var release: CheckedContinuation<Void, Never>?
            let (waiting, signal) = AsyncStream<Void>.makeStream()
            let watch = PipWatchController(wait: {}, observeFocus: { _, _ in
                observers += 1
                return { observers -= 1 }
            }, bind: { _ in { unlocked && permitted } }, read: { _, _ in
                reads += 1
                let handle = PipWatchHandle(window.window!)
                if reads == 1 { return .init(handle: handle, signal: .running) }
                if reads == 2 {
                    await withCheckedContinuation { continuation in
                        release = continuation
                        signal.yield(())
                        signal.finish()
                    }
                    return .init(handle: handle, signal: .completed)
                }
                #expect(job == "B")
                return .init(handle: handle, signal: reads == 3 ? .running : .failed)
            })
            watch.prepare(window)
            var messages = [String]()
            let listener = watch.$phase.sink {
                if case .notice(let text) = $0 { messages.append(text) }
            }
            defer { listener.cancel() }
            let first = try #require(watch.start(.build, hints: false) { current })
            for await _ in waiting { break }
            switch change {
            case .stop, .mutation: watch.dismiss()
            case .lock: unlocked = false
            case .privateMode: current = nil
            case .switched: current = other
            case .permissionLoss: permitted = false
            }
            if change == .mutation {
                #expect(observers == 0)
                job = "B" // Same control remains visible after the simulated change.
            }
            release?.resume()
            await first.value
            #expect(reads == 2 && observers == 0)
            #expect(watch.phase != .notice(PipWatchKind.build.result(.completed, hints: false)))
            #expect(messages.allSatisfy { $0.hasPrefix("Watch stopped.") })
            messages.removeAll()
            job = "B"
            unlocked = true
            permitted = true
            current = window
            watch.prepare(window)
            let next = try #require(watch.start(.build, hints: false) { current })
            await next.value
            #expect(reads == 5 && observers == 0)
            #expect(messages == ["The window reports build failure."])
            print("W03", change, elapsed(start), reads, observers)
            #expect(watch.phase == .notice(PipWatchKind.build.result(.failed, hints: false)))
        }
    }

    @Test func lostEligibilityDiscardsTerminalRead() async throws {
        let window = try target()
        let handle = PipWatchHandle(window.window!)
        var eligible = true
        var reads = 0
        let watch = PipWatchController(wait: {}, observeFocus: { _, _ in {} },
                                       bind: { _ in { eligible } }, read: { _, _ in
            reads += 1
            if reads == 1 { return .init(handle: handle, signal: .running) }
            eligible = false
            return .init(handle: handle, signal: .completed)
        })
        watch.prepare(window)
        let task = try #require(watch.start(.build, hints: false) { window })
        await task.value
        #expect(watch.phase == .notice("Watch stopped. Pip lost track of the selected job or window."))
    }

    @Test func extendedLabelsRequireOneFreshConsent() async throws {
        #expect(PipWatchKind.upload.extendedVerb("Upload has finished.") == .finished)
        #expect(PipWatchKind.upload.extendedVerb("Upload has finished. Send it") == nil)
        enum Trial: CaseIterable { case off, enabled, conflict, stale, initiallyDone, unsafe }
        let window = try target()
        for trial in Trial.allCases {
            var calls = 0
            var reads = 0
            let watch = PipWatchController(wait: {}, observeFocus: { _, _ in {} }, verifyVerb: { verb in
                calls += 1
                #expect(verb == .finished)
                return trial != .conflict
            }, bind: { _ in { true } }, read: { _, _ in
                reads += 1
                let handle = PipWatchHandle(window.window!)
                if reads == 1 && trial != .initiallyDone { return .init(handle: handle, signal: .running, windowID: 1) }
                if trial == .unsafe { return nil }
                return .init(handle: handle, signal: .completed, windowID: trial == .stale ? 2 : 1, verb: .finished)
            })
            watch.prepare(window, kind: .upload)
            if trial != .off { watch.allowVerbCheck(true) }
            let started = watch.startBackground(hints: false, current: { window }, allowed: { true })
            let task = try #require(started)
            await task.value
            #expect(calls == (trial == .enabled || trial == .conflict ? 1 : 0))
            let success = PipWatchController.Phase.notice(PipWatchKind.upload.result(.completed, hints: false))
            #expect((watch.phase == success) == (trial == .enabled))
            watch.prepare(window)
            #expect(!watch.assistsWithVerbs)
        }
    }

    @Test func backgroundEventsStayPinnedAndPublishOnce() async throws {
        let original = try target()
        let other = try target(100_007)
        // Exercise event ordering independently of main-actor contention.
        let instant = ContinuousClock.now
        var review = EditReviewAdmission()
        let ticket = EditReviewAdmission.Ticket(reviewID: "review", taskID: "draft", generation: 1,
                                                revision: 1, deadline: instant + .seconds(30))
        var foreground = original
        var wake: PipWatchFocus.Callback?
        var removed = 0
        var reads = 0
        let watch = PipWatchController(now: { instant }, observeFocus: { _, _ in {} }, observeEvents: { _, _, change, _ in
            wake = change
            foreground = other
            let offered = review.offer(ticket)
            #expect(offered)
            for _ in 0..<20 { change() }
            return { removed += 1 }
        }, bind: { _ in { true } }, read: { target, _ in
            #expect(target == original)
            reads += 1
            return .init(handle: .init(original.window!), signal: reads == 1 ? .running : .completed)
        })
        watch.prepare(original, kind: .upload)
        let started = watch.startBackground(hints: false, current: { foreground }, allowed: { true })
        let task = try #require(started)
        await task.value
        wake?()
        #expect(foreground == other)
        #expect(review.resolve(ticket, allow: false, generation: 1, revision: 1, now: instant) == .decline)
        #expect(review.resolve(ticket, allow: true, generation: 1, revision: 1, now: instant) == nil)
        #expect(reads == 3 && removed == 1)
        #expect(watch.phase == .notice(PipWatchKind.upload.result(.completed, hints: false)))
    }

    @Test func ambiguousOrReplacedWindowCannotConfirm() throws {
        let frame = CGRect(x: 10, y: 20, width: 320, height: 200)
        let row: [String: Any] = [kCGWindowOwnerPID as String: pid_t(22), kCGWindowLayer as String: 0,
                                  kCGWindowBounds as String: frame.dictionaryRepresentation,
                                  kCGWindowNumber as String: CGWindowID(7)]
        #expect(PipWatchReader.uniqueWindow(pid: 22, frame: frame, rows: [row]) == 7)
        #expect(PipWatchReader.uniqueWindow(pid: 22, frame: frame, rows: [row, row]) == nil)
        #expect(PipWatchReader.uniqueWindow(pid: 23, frame: frame, rows: [row]) == nil)
        #expect(PipWatchReader.uniqueWindow(pid: 22, frame: frame, rows: []) == nil)
        let handle = PipWatchHandle(AXUIElementCreateApplication(100_008))
        let anchor = PipWatchReading(handle: handle, signal: .running, windowID: 7, document: "first")
        var result = PipWatchReading(handle: handle, signal: .completed, windowID: 8, document: "first")
        #expect(!result.continues(anchor))
        result.windowID = 7
        result.document = "second"
        #expect(!result.continues(anchor))
    }

    @Test func stopDuringRegistrationCleansUp() async throws {
        let original = try target()
        var reads = 0
        var removed = 0
        let watch = PipWatchController(observeFocus: { _, _ in {} }, observeEvents: { _, _, _, revoke in
            revoke()
            return { removed += 1 }
        }, bind: { _ in { true } }, read: { _, _ in
            reads += 1
            return .init(handle: .init(original.window!), signal: .running)
        })
        watch.prepare(original)
        let started = watch.startBackground(hints: false, current: { original }, allowed: { true })
        let task = try #require(started)
        await task.value
        #expect(reads == 1 && removed == 1)
    }

    @Test func scopedStopPreservesUnrelatedDraft() throws {
        let original = try target()
        let session = LiveSessionController(defaults: UserDefaults(suiteName: UUID().uuidString)!, foreground: { original })
        session.selectMode(.background)
        session.pipWatch.prepare(original, kind: .render)
        session.draft.text = "Research the corrected topic"
        #expect(session.sendCommand("Stop watching", mode: .background))
        #expect(session.pipWatch.phase == .closed)
        #expect(session.draft.text == "Research the corrected topic")
    }

    @Test func sharedMutationRevokesBeforeRead() throws {
        let original = try target()
        let unrelated = try #require(DesktopTarget(pid: 100_009, bundle: "other.fixture", window: nil))
        let watch = PipWatchController(observeFocus: { _, _ in {} }, bind: { _ in { true } },
                                       read: { _, _ in Issue.record("Revoked read"); return nil })
        watch.prepare(original)
        watch.startBackground(hints: false, current: { original }, allowed: { true })
        watch.cancelPicker()
        watch.beforeCommand("move_window", destination: unrelated)
        watch.beforeCommand("inspect", destination: original)
        watch.beforeCommand("verify", destination: original)
        #expect(watch.phase == .establishing(.export))
        watch.beforeCommand("move_window", destination: original)
        guard case .notice = watch.phase else { Issue.record("Expected lost job notice"); return }
    }

    // Run alone with CANOPY_WATCH_COST=1 to exclude other suites from process counters.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_WATCH_COST"] == "1"))
    func idleWatchCost() async throws {
        func usage() throws -> rusage_info_v2 {
            var info = rusage_info_v2()
            let code = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(getpid(), RUSAGE_INFO_V2, $0)
                }
            }
            #expect(code == 0)
            return info
        }
        let original = try target()
        var reads = 0
        let watch = PipWatchController(observeFocus: { _, _ in {} }, observeEvents: { _, _, _, _ in nil },
                                       bind: { _ in { true } }, read: { _, _ in
            reads += 1
            return .init(handle: .init(original.window!), signal: reads < 5 ? .running : .completed)
        })
        watch.prepare(original)
        let before = try usage()
        // Process CPU includes both user and kernel time, explicitly in nanoseconds.
        let cpuStart = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let start = ContinuousClock.now
        let started = watch.startBackground(hints: false, current: { original }, allowed: { true })
        let task = try #require(started)
        await task.value
        let wallMS = elapsed(start)
        let cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - cpuStart
        let after = try usage()
        let corePercent = Double(cpu) / (wallMS * 10_000)
        print("Watch waiting fixture wall ms", wallMS, "reads", reads, "CPU ns", cpu,
              "percent of one core", corePercent,
              "idle wakeups", after.ri_pkg_idle_wkups - before.ri_pkg_idle_wkups,
              "interrupt wakeups", after.ri_interrupt_wkups - before.ri_interrupt_wkups)
        #expect(reads == 6)
    }
}

private func elapsed(_ start: ContinuousClock.Instant) -> Double {
    let delta = start.duration(to: .now).components
    return Double(delta.seconds) * 1000 + Double(delta.attoseconds) / 1e15
}

extension PipWatchTests {
    @Test func observedStatusBoundaries() async throws {
        enum Input: CaseIterable { case log, second, clipped, replaced, recycled, instruction, old, local }
        let window = try target()
        let element = AXUIElementCreateApplication(100_010)
        let progress = AXUIElementCreateApplication(100_011)
        let original = PipWatchHandle(element, progress: progress, lineage: [
            .init(element: element, role: "AXGroup", identifier: "A")
        ])
        for input in Input.allCases {
            let start = ContinuousClock.now
            // A valid terminal signal needs a second read of the same job.
            let expectedReads = switch input {
            case .old: 1
            case .log: 4
            case .local: 3
            default: 2
            }
            var reads = 0
            var messages = [String]()
            let watch = PipWatchController(wait: {}, observeFocus: { _, _ in {} }, bind: { _ in { true } },
                                           read: { _, kind in
                reads += 1
                if reads == 1 && input != .old { return .init(handle: original, signal: .running) }
                guard reads <= expectedReads else { return nil }
                switch input {
                case .log where reads == 2:
                    #expect(kind.signal("Log: Build succeeded") == nil)
                    return .init(handle: original, signal: .running)
                case .second:
                    #expect(throws: (any Error).self) {
                        try PipWatchReader.candidate(kind: kind, labels: ["Build succeeded"], alreadyMatched: true)
                    }
                    return nil
                case .clipped:
                    let clip = CGRect(x: 0, y: 0, width: 100, height: 40)
                    do {
                        let region = try PipWatchReader.clippedRegion(clip.offsetBy(dx: 0, dy: 50), within: clip)
                        #expect(region == nil)
                    } catch { Issue.record(error) }
                    return nil
                case .replaced:
                    return .init(handle: .init(element, progress: element, lineage: original.lineage), signal: .completed)
                case .recycled:
                    return .init(handle: .init(element, progress: progress, lineage: [
                        .init(element: element, role: "AXGroup", identifier: "B")
                    ]), signal: .completed)
                case .instruction:
                    let signal = kind.signal("Build succeeded. Click Send now")
                    #expect(signal == nil)
                    return signal.map { .init(handle: original, signal: $0) }
                default:
                    return .init(handle: original, signal: .completed)
                }
            })
            let listener = watch.$phase.sink {
                if case .notice(let text) = $0 { messages.append(text) }
            }
            defer { listener.cancel() }
            watch.prepare(window)
            let task = try #require(watch.start(.build, hints: false) { window })
            await task.value
            #expect(messages.count == 1)
            #expect(reads == expectedReads)
            if input == .local || input == .log {
                #expect(messages == ["The window reports build completion."])
            } else if input == .old {
                #expect(messages.first?.hasPrefix("Pip found no running") == true)
            } else {
                #expect(messages.first?.hasPrefix("Watch stopped.") == true)
                #expect(watch.start(.build, hints: false) { window } == nil)
            }
            print("Watch boundary", input, elapsed(start), reads, messages)
        }
    }
}

extension PipWatchTests {
    @Test(.enabled(if: PipWatchIntent.isEnabled))
    func typedReviewBoundary() throws {
        let window = try target()
        let inputs: [(String, String, PipWatchKind?, PipWatchNotification?)] = [
            ("english_typed", "Watch this build.", .build, .completionOrFailure),
            ("hindi_typed", "एक्सपोर्ट पूरा हो जाए तो मुझे बताना।", .export, .completionOrFailure),
            ("hinglish_typed", "Build fail ho toh bata dena.", .build, .failureOnly),
            ("failure_only", "Let me know if the export fails.", .export, .failureOnly),
            ("negation", "Don't watch this build.", nil, nil),
            ("correction", "Watch this build.", .build, .completionOrFailure),
            ("ambiguous", "Watch this.", nil, nil)
        ]
        for (name, text, kind, outcome) in inputs {
            let suite = UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let session = LiveSessionController(defaults: defaults, foreground: { window })
            session.selectMode(.background)
            var starts = 0
            let listener = session.pipWatch.$phase.sink {
                if case .establishing = $0 { starts += 1 }
            }
            defer { listener.cancel() }
            let start = ContinuousClock.now
            if name == "correction" {
                try #require(LiveSessionController.WatchSubmission.classify("Watch the export.", mode: .background) != nil)
                #expect(session.sendCommand("Watch the export.", mode: .background))
                #expect(session.pipWatch.selectedKind == .export)
            }
            // Never route an unrecognized fixture into normal command execution.
            try #require(LiveSessionController.WatchSubmission.classify(text, mode: .background) != nil)
            #expect(session.sendCommand(text, mode: .background))
            if let kind, let outcome {
                #expect(session.pipWatch.phase == .choosing(window.bundle))
                #expect(session.pipWatch.selectedKind == kind)
                #expect(session.pipWatch.notification == outcome)
                #expect(session.statusLine == "Review the job and choose Start watching.")
            } else {
                #expect(session.pipWatch.phase == .closed)
                #expect(session.statusLine == "Which visible export, build, upload, render or download should I watch?")
            }
            #expect(starts == 0)
            print("W05", name, elapsed(start), starts, session.statusLine)
        }
    }
}

extension PipWatchTests {
    @Test func checkingForAWindowRetainsChoicesWithoutStarting() throws {
        let pinned = try target()
        let watch = PipWatchController(bind: { _ in { true } }, read: { _, _ in
            Issue.record("Picker must never sample")
            return nil
        })
        watch.prepare(nil)
        watch.allowVerbCheck(true)
        for action in [WatchAction.selectKind(.download), .setFailureOnly(true), .refreshWindow] {
            watch.receive(action, hints: false, current: { pinned }, allowed: { true })
        }
        #expect(watch.phase == .choosing(pinned.bundle))
        #expect(watch.selectedKind == .download && watch.notification == .failureOnly)
        #expect(watch.assistsWithVerbs)
    }

    @Test func cardStartsOnlyOnExplicitStartAndNeverFollowsFocus() async throws {
        let pinned = try target()
        let other = try target(100_008)
        for terminal in [PipWatchKind.Signal.completed, .failed] {
            var reads = 0
            var notices: [String] = []
            var revoke: PipWatchFocus.Callback?
            var selected = pinned
            let watch = PipWatchController(wait: { selected = other }, observeFocus: { _, lost in
                revoke = lost
                return {}
            }, bind: { _ in { true } }, read: { target, kind in
                #expect(target == pinned && kind == .render)
                reads += 1
                return .init(handle: .init(pinned.window!), signal: reads == 1 ? .running : terminal)
            })
            let listener = watch.$phase.sink { if case .notice(let text) = $0 { notices.append(text) } }
            defer { listener.cancel() }
            func send(_ action: WatchAction) {
                watch.receive(action, hints: false, current: { selected }, allowed: { true })
            }
            watch.prepare(pinned)
            send(.selectKind(.render))
            send(.setFailureOnly(true))
            #expect(watch.screen?.failureOnly == true)
            send(.setFailureOnly(false))
            #expect(reads == 0)
            send(.startWatching)
            send(.startWatching)
            for _ in 0..<100 where notices.isEmpty { await Task.yield() }
            revoke?()
            revoke?()
            #expect(reads == 3)
            #expect(notices == [PipWatchKind.render.result(terminal, hints: false)])
            switch watch.screen?.phase {
            case .finished: #expect(terminal == .completed)
            case .failed: #expect(terminal == .failed)
            default: Issue.record("Missing terminal card")
            }
            send(.watchAgain)
            guard case .choosingWindow = watch.screen?.phase else { Issue.record("Expected picker"); return }
            #expect(reads == 3)
            send(.dismiss)
            #expect(watch.screen == nil)
        }
    }

    @Test func lostWindowOrRestartDuringConfirmationNeverFinishes() async throws {
        enum Change: CaseIterable { case hidden, minimized, closed, sleepWake, expired, relabel, restart, reset }
        let pinned = try target()
        let handle = PipWatchHandle(pinned.window!)
        for change in Change.allCases {
            var now = ContinuousClock.now
            var reads = 0
            var revoke: PipWatchFocus.Callback?
            let watch = PipWatchController(now: { now }, wait: {}, observeFocus: { _, lost in
                revoke = lost
                return {}
            }, bind: { _ in { true } }, read: { _, kind in
                reads += 1
                if reads == 1 { return .init(handle: handle, signal: .running, fraction: 0.805) }
                if reads == 2 { return .init(handle: handle, signal: .completed) }
                switch change {
                case .minimized, .closed:
                    let name = change == .minimized ? kAXWindowMiniaturizedNotification : kAXUIElementDestroyedNotification
                    if PipWatchEvents.revokes(name as CFString) { revoke?() }
                case .hidden: revoke?()
                case .sleepWake: revoke?(); now += .seconds(30); revoke?()
                case .expired: now += .seconds(600)
                case .relabel:
                    guard let signal = kind.signal("Other export finished") else { return nil }
                    return .init(handle: handle, signal: signal)
                case .restart: return .init(handle: handle, signal: .running, reportsStart: true)
                case .reset: return .init(handle: handle, signal: .running, fraction: 0.80)
                }
                return .init(handle: handle, signal: .completed)
            })
            watch.prepare(pinned)
            let started = watch.startBackground(hints: false, current: { pinned }, allowed: { true })
            let task = try #require(started)
            await task.value
            #expect(reads == 3)
            switch watch.screen?.phase {
            case .timedOut: #expect(change == .expired)
            case .lost: #expect(change != .expired)
            default: Issue.record("Unexpected result for \(change)")
            }
        }
    }

    @Test(arguments: [PipWatchLanguage.hindi, .hinglish])
    func cardRetainsLocalizedNotice(language: PipWatchLanguage) async throws {
        enum Stop: CaseIterable { case missing, lost, expired }
        let window = try target()
        let handle = PipWatchHandle(window.window!)
        for stop in Stop.allCases {
            var now = ContinuousClock.now
            var reads = 0
            let watch = PipWatchController(now: { now }, wait: {}, observeFocus: { _, _ in {} },
                                           bind: { _ in { true } }, read: { _, _ in
                reads += 1
                if stop == .missing { return .init(handle: handle, signal: .completed) }
                if reads == 1 { return .init(handle: handle, signal: .running) }
                if stop == .expired { now += .seconds(600) }
                return nil
            })
            watch.prepare(window, language: language)
            let task = try #require(watch.start(.export, hints: false) { window })
            await task.value
            guard case .notice(let message) = watch.phase else { Issue.record("Missing notice"); return }
            let state = try #require(watch.screen)
            #expect(state.localizedNotice == message)
            switch state.phase {
            case .lost: #expect(stop == .lost)
            case .timedOut: #expect(stop == .expired)
            case .nothingRunning: #expect(stop == .missing)
            default: Issue.record("Unexpected notice phase")
            }
        }
    }

    @Test(arguments: [false, true])
    func progressResetAcrossFormatsStopsBeforeCompletion(numericFirst: Bool) async throws {
        let window = try target()
        let handle = PipWatchHandle(window.window!)
        func reading(_ value: Int, numeric: Bool) -> PipWatchReading {
            .init(handle: handle, signal: .running,
                  percent: numeric ? nil : PipWatchKind.build.runningPercent("Building \(value)%"),
                  fraction: numeric ? Double(value) / 100 : nil)
        }
        let first = reading(80, numeric: numericFirst)
        #expect(reading(81, numeric: !numericFirst).continues(first))
        #expect(reading(29, numeric: true).continues(reading(29, numeric: false)))
        for gap in [false, true] {
            var samples = [first]
            if gap { samples.append(.init(handle: handle, signal: .running)) }
            samples.append(reading(20, numeric: !numericFirst))
            samples.append(contentsOf: Array(repeating: .init(handle: handle, signal: .completed), count: 2))
            let watch = PipWatchController(wait: {}, observeFocus: { _, _ in {} }, bind: { _ in { true } },
                                           read: { _, _ in samples.isEmpty ? nil : samples.removeFirst() })
            watch.prepare(window)
            let task = try #require(watch.start(.build, hints: false) { window })
            await task.value
            #expect(samples.count == 2)
            guard case .lost = watch.screen?.phase else { Issue.record("Tracked a replacement job"); return }
        }
    }

    @Test func numericProgressResetCannotBeHiddenByIdenticalRunningLabels() throws {
        let handle = PipWatchHandle(AXUIElementCreateApplication(100_002))
        func sample(_ value: Int) throws -> PipWatchReading {
            let reading = try PipWatchReader.status(kind: .build, labels: ["Building"], value: value,
                                                    progress: true, maximum: 1000, alreadyMatched: false)
            return .init(handle: handle, signal: try #require(reading.0), fraction: reading.2)
        }
        let original = try sample(805)
        #expect(try sample(806).continues(original))
        #expect(try !sample(804).continues(original))
    }
}
