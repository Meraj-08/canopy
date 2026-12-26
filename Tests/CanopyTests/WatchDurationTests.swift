import ApplicationServices
import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

/// Opaque identities only. All reads and event sources are injected.
@MainActor
struct WatchDurationTests {
    private func fixture() throws -> DesktopTarget {
        try #require(DesktopTarget(pid: 100_001, bundle: "test.fixture",
                                   window: AXUIElementCreateApplication(100_002)))
    }

    @Test(arguments: [WatchLimit.oneHour, .fourHours, .eightHours])
    func expiresOnceAtSelectedLimit(limit: WatchLimit) async throws {
        let target = try fixture()
        let handle = PipWatchHandle(target.window!)
        let start = ContinuousClock.now
        var seconds = 0
        var reads = 0
        var removals = 0
        weak var active: PipWatchController?
        let watch = PipWatchController(now: { start + .seconds(seconds) }, wait: {
            if seconds == limit.seconds - 5 {
                guard case .watching(let progress) = active?.screen?.phase else {
                    Issue.record("Missing live progress")
                    throw CancellationError()
                }
                #expect(progress.elapsedSeconds == seconds && progress.limitSeconds == limit.seconds)
            }
            seconds += 5
        }, observeFocus: { _, _ in { removals += 1 } }, bind: { _ in { true } }, read: { _, _ in
            reads += 1
            guard seconds <= limit.seconds else { return nil }
            return .init(handle: handle, signal: .running)
        })
        active = watch
        func send(_ action: WatchAction) {
            watch.receive(action, hints: false, current: { target }, allowed: { true })
        }
        watch.prepare(target)
        #expect(watch.screen?.limit == .tenMinutes)
        send(.selectLimit(limit))
        #expect(reads == 0 && watch.screen?.limit == limit)
        let started = watch.startBackground(hints: false, current: { target }, allowed: { true })
        let task = try #require(started)
        send(.selectLimit(.tenMinutes))
        await task.value
        #expect(seconds == limit.seconds)
        #expect(reads == limit.seconds / 5)
        #expect(watch.tally.checks == reads && watch.tally.watched == .seconds(seconds))
        #expect(removals == 1 && watch.tally.endings == [.timedOut: 1])
        guard case .timedOut(_, _, let elapsed) = watch.screen?.phase else {
            Issue.record("Missing timeout")
            return
        }
        #expect(elapsed == limit.seconds)
        #expect(watch.phase == .notice("Watch ended after \(limit.title)."))
        send(.watchAgain)
        #expect(watch.limit == .tenMinutes && watch.phase == .choosing(target.bundle))
    }

    enum End: CaseIterable { case success, failure, quiet, conflict, expired, sleepWake, gap, revoked }

    @Test(arguments: End.allCases)
    func lateConditionRequiresFreshAuthority(end: End) async throws {
        let target = try fixture()
        let handle = PipWatchHandle(target.window!)
        let start = ContinuousClock.now
        var seconds = 0
        var revoke: PipWatchFocus.Callback?
        var allowed = true
        var terminalReads = 0
        var removed = 0
        let watch = PipWatchController(now: { start + .seconds(seconds) }, wait: {
            seconds += seconds == 3590 && end == .gap ? 8 : 5
        }, observeFocus: { _, callback in
            revoke = callback
            return { removed += 1 }
        }, bind: { _ in { true } }, read: { _, _ in
            if seconds < 3595 { return .init(handle: handle, signal: .running) }
            terminalReads += 1
            if terminalReads == 2 {
                switch end {
                case .expired: seconds = 3600
                case .sleepWake: revoke?(); seconds += 30; revoke?()
                case .revoked: allowed = false
                case .conflict: return .init(handle: handle, signal: .failed)
                default: break
                }
            }
            return .init(handle: handle, signal: end == .failure ? .failed : .completed)
        })
        watch.prepare(target, kind: .build, notification: end == .quiet || end == .failure ? .failureOnly : .completionOrFailure)
        watch.receive(.selectLimit(.oneHour), hints: false, current: { target }, allowed: { allowed })
        let started = watch.startBackground(hints: false, current: { target }, allowed: { allowed })
        let task = try #require(started)
        await task.value
        revoke?()
        #expect(removed == 1 && watch.tally.watches == 1)
        #expect(terminalReads == (end == .gap ? 0 : 2))
        switch (end, watch.screen?.phase) {
        case (.success, .finished(let result)), (.failure, .failed(let result)):
            #expect(result.elapsedSeconds == 3595)
            #expect(watch.tally.endings == [.alerted: 1])
        case (.quiet, nil): #expect(watch.tally.endings == [.quiet: 1])
        case (.revoked, nil): #expect(watch.phase == .closed)
        case (.expired, .timedOut), (.gap, .lost), (.sleepWake, .lost), (.conflict, .lost):
            #expect(watch.tally.endings[.alerted] == nil)
        default: Issue.record("Unexpected outcome for \(end)")
        }
    }

    @Test func stopWhileWaitingFencesBothEventSources() async throws {
        let target = try fixture()
        let handle = PipWatchHandle(target.window!)
        let (registered, ready) = AsyncStream<Void>.makeStream()
        var callbacks: [PipWatchFocus.Callback] = []
        var removed = 0
        var reads = 0
        let watch = PipWatchController(observeFocus: { _, revoke in
            callbacks.append(revoke)
            return { removed += 1 }
        }, observeEvents: { _, _, change, revoke in
            callbacks += [change, revoke]
            ready.yield(())
            ready.finish()
            return { removed += 1 }
        }, bind: { _ in { true } }, read: { _, _ in
            reads += 1
            return .init(handle: handle, signal: .running)
        })
        watch.prepare(target)
        watch.receive(.selectLimit(.fourHours), hints: false, current: { target }, allowed: { true })
        let started = watch.startBackground(hints: false, current: { target }, allowed: { true })
        let task = try #require(started)
        for await _ in registered { break }
        watch.receive(.stopWatching, hints: false, current: { target }, allowed: { true })
        watch.prepare(target)
        for callback in callbacks { callback() }
        await task.value
        #expect(reads == 1 && removed == 2)
        #expect(watch.tally.endings == [.stopped: 1])
        #expect(watch.phase == .choosing(target.bundle) && watch.limit == .tenMinutes)
    }

    @Test func extendedTimerSmoke() async throws {
        let target = try fixture()
        let handle = PipWatchHandle(target.window!)
        var times: [ContinuousClock.Instant] = []
        var removals = 0
        var wake: PipWatchFocus.Callback?
        let watch = PipWatchController(observeFocus: { _, _ in { removals += 1 } }, observeEvents: { _, _, change, _ in
            wake = change
            for _ in 0..<1000 { change() }
            return { removals += 1 }
        }, bind: { _ in { true } }, read: { _, _ in
            times.append(.now)
            return .init(handle: handle, signal: times.count == 1 ? .running : .completed)
        })
        watch.prepare(target)
        watch.receive(.selectLimit(.eightHours), hints: false, current: { target }, allowed: { true })
        let started = watch.startBackground(hints: false, current: { target }, allowed: { true })
        let task = try #require(started)
        await task.value
        wake?()
        try #require(times.count == 3)
        #expect(times[1] - times[0] >= .milliseconds(1950))
        #expect(removals == 2 && watch.tally.endings == [.alerted: 1])
        #expect(WatchGuideFormatting.clock(28800) == "8:00:00")
        #expect(WatchGuideFormatting.duration(14401) == "4h 1s")
    }
}
