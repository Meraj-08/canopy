import ApplicationServices
import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

/// Runs the real Watch controller against jobs whose true timeline is known, on a
/// virtual clock. No app is read. Missed and false alerts are counted against that truth.
@MainActor
struct WatchReplayTests {
    private struct Job {
        /// What the label says from this second on. Nil means it cannot be read.
        var labels: [(from: Double, signal: PipWatchKind.Signal?)]
        /// When and how the selected job really ended. Nil if it did not.
        var end: (at: Double, signal: PipWatchKind.Signal)?
        /// From this second the label belongs to another job in the same window.
        var replacedAt: Double?
        var notification = PipWatchNotification.completionOrFailure
    }

    private struct Result {
        var alert: PipWatchKind.Signal?
        var at = 0.0
        var ending: WatchTally.Ending?
        var tally: WatchTally
        var reads = 0
    }

    /// `pause` is the wait between checks. Five seconds is the slowest the app gets.
    private func run(_ job: Job, pause: Double = 5, readTime: Double = 0.2) async throws -> Result {
        let window = try #require(DesktopTarget(pid: 100_001, bundle: "test.fixture",
                                                window: AXUIElementCreateApplication(100_002)))
        let origin = ContinuousClock.now
        var time = 0.0
        let mine = PipWatchHandle(AXUIElementCreateApplication(100_020))
        let other = PipWatchHandle(AXUIElementCreateApplication(100_021))
        let tally = WatchTally(center: NotificationCenter())
        var reads = 0
        let watch = PipWatchController(now: { origin + .seconds(time) }, wait: { time += pause },
                                       observeFocus: { _, _ in {} }, observeEvents: { _, _, _, _ in nil },
                                       bind: { _ in { true } }, tally: tally, read: { read, _ in
            // Watch never looks at another window than the one that was selected.
            #expect(read == window)
            reads += 1
            let signal = job.labels.last { $0.from <= time }?.signal
            let handle = job.replacedAt.map { time >= $0 } == true ? other : mine
            time += readTime
            return signal.map { PipWatchReading(handle: handle, signal: $0) }
        })
        watch.prepare(window, kind: .render, notification: job.notification)
        #expect(reads == 0 && tally.checks == 0)
        let task = try #require(watch.start(.render, hints: false) { window })
        await task.value
        var result = Result(at: time, tally: tally, reads: reads)
        switch watch.screen?.phase {
        case .finished: result.alert = .completed
        case .failed: result.alert = .failed
        default: break
        }
        result.ending = tally.endings.first?.key
        #expect(tally.watches == 1)
        #expect(tally.checks == reads)
        // A watch that has ended does no more work.
        await Task.yield()
        #expect(reads == result.reads)
        return result
    }

    @Test func everyFinishedJobIsReportedOnceInTimeAndNothingElseIs() async throws {
        var missed = 0, falseAlarms = 0, jobs = 0, slowest = 0.0
        for signal in [PipWatchKind.Signal.completed, .failed] {
            for end in [0.5, 3, 7.3, 61, 299, 580.0] {
                for pause in [2.0, 5] {
                    let result = try await run(Job(labels: [(0, .running), (end, signal)], end: (end, signal)), pause: pause)
                    jobs += 1
                    if result.alert == nil { missed += 1 }
                    if let alert = result.alert, alert != signal || result.at < end { falseAlarms += 1 }
                    slowest = max(slowest, result.at - end)
                    #expect(result.ending == .alerted)
                }
            }
        }
        #expect(jobs == 24 && missed == 0 && falseAlarms == 0)
        // One pause of five seconds, two checks and the one already under way.
        #expect(slowest <= 5.6)
    }

    @Test func misleadingLabelsNeverRaiseAnAlert() async throws {
        let jobs: [(String, Job, WatchTally.Ending)] = [
            ("done for a moment, then running again",
             Job(labels: [(0, .running), (5, .completed), (5.3, .running)]), .lost),
            ("done, then failed at the confirmation",
             Job(labels: [(0, .running), (5, .failed), (5.3, .completed)]), .lost),
            ("another job took the place", Job(labels: [(0, .running), (30, .completed)], replacedAt: 20), .lost),
            ("another job finished in the same window",
             Job(labels: [(0, .running), (30, .completed)], replacedAt: 30), .lost),
            ("the label disappeared", Job(labels: [(0, .running), (30, nil)]), .lost),
            ("already finished", Job(labels: [(0, .completed)]), .nothingRunning),
            ("never finished", Job(labels: [(0, .running)]), .timedOut),
            ("finished after the limit", Job(labels: [(0, .running), (640, .completed)], end: (640, .completed)), .timedOut),
            ("only failures wanted",
             Job(labels: [(0, .running), (30, .completed)], end: (30, .completed), notification: .failureOnly), .quiet)
        ]
        for (name, job, ending) in jobs {
            let result = try await run(job)
            #expect(result.alert == nil, "\(name)")
            #expect(result.ending == ending, "\(name)")
            #expect(result.at <= 606, "\(name)")
        }
    }

    @Test func anUnchangedJobIsCheckedRarely() async throws {
        var delays: [Int] = [], delay = 2
        for moved in [true, false, false, false, true, false] {
            delay = PipWatchController.nextDelay(after: delay, moved: moved)
            delays.append(delay)
        }
        #expect(delays == [2, 4, 5, 5, 2, 4])
        let result = try await run(Job(labels: [(0, .running)]), pause: 5, readTime: 0.05)
        #expect(result.reads <= 120)
        #expect(result.tally.checking <= .seconds(6.1))
        #expect(result.tally.watched >= .seconds(599))
        #expect(result.tally.lines.last?.hasSuffix("1.0% of the time watched") == true)
    }

    @Test func theTallyKeepsOnlyCountsAndIsClearedWithHistory() {
        let center = NotificationCenter()
        let tally = WatchTally(center: center)
        #expect(tally.lines.isEmpty)
        tally.checked(for: .milliseconds(200))
        tally.ended(.lost, after: .seconds(20))
        tally.ended(.alerted, after: .seconds(20))
        #expect(tally.lines == ["2 ended: 1 told you the result, 1 lost track and said so",
                                "1 check took 0.2 s, 0.5% of the time watched"])
        center.post(name: .runHistoryCleared, object: nil)
        #expect(tally.lines.isEmpty && tally.checks == 0)
    }

    @Test func stoppingEndsTheWorkAndCountsAsStopped() async throws {
        let window = try #require(DesktopTarget(pid: 100_001, bundle: "test.fixture",
                                                window: AXUIElementCreateApplication(100_002)))
        let tally = WatchTally(center: NotificationCenter())
        var reads = 0
        var stop: () -> Void = {}
        let watch = PipWatchController(wait: { stop() }, observeFocus: { _, _ in {} }, bind: { _ in { true } },
                                       tally: tally, read: { _, _ in
            reads += 1
            return PipWatchReading(handle: .init(AXUIElementCreateApplication(100_020)), signal: .running)
        })
        stop = { watch.dismiss() }
        watch.prepare(window)
        watch.dismiss()
        // Choosing a window is not a watch.
        #expect(tally.watches == 0)
        watch.prepare(window)
        await watch.start(.export, hints: false) { window }?.value
        #expect(reads == 1 && tally.endings == [.stopped: 1])
    }
}
