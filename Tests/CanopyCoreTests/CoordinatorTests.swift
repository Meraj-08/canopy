import Testing
import Foundation
import CoreGraphics
@testable import CanopyCore

private let atlas = Target(id: "note.atlas", title: "Atlas", frame: CGRect(x: 3, y: 4, width: 80, height: 30))

private final class Script: WindowDriver, @unchecked Sendable {
    let lock = NSLock()
    var reads: [Snapshot]
    var calls = 0
    init(_ states: [Snapshot]) { reads = states }
    func observe() throws -> Snapshot {
        try lock.withLock {
            guard !reads.isEmpty else { throw CancellationError() }
            return reads.removeFirst()
        }
    }
    func press(_ target: Target, in snapshot: Snapshot, permit: DispatchPermit) throws {
        try lock.withLock {
            guard permit.consume() else { throw CancellationError() }
            calls += 1
        }
    }
}

struct CoordinatorTests {
    let start = Snapshot(window: "A", targets: [atlas], selectedID: "note.birch", selectedTitle: "Birch")
    let changed = Snapshot(window: "B", targets: [atlas], selectedID: "note.atlas", selectedTitle: "Atlas")
    let wrong = Snapshot(window: "A", targets: [atlas], selectedID: "other", selectedTitle: "Atlas")
    let done = Snapshot(window: "A", targets: [atlas], selectedID: "note.atlas", selectedTitle: "Atlas")

    @Test func verifiedAndIdempotent() async {
        let demo = Demo(targets: [atlas])
        for expected in [true,false] {
            let permit = DispatchPermit()
            let result = await Coordinator().run(command: "Open Atlas", mode: .assist, driver: demo, permit: permit)
            #expect(result.outcome == .verified)
            #expect(permit.dispatched == expected)
        }
    }

    @Test(arguments: [Mode.guide, .preview]) func readOnly(_ mode: Mode) async {
        let driver = Script([start,start])
        let receipt = await Coordinator().run(command: "open atlas", mode: mode, driver: driver)
        #expect(receipt.outcome == (mode == .guide ? .guided : .previewed))
        #expect(driver.calls == 0)
    }

    @Test func focusChange() async {
        let driver = Script([start,changed])
        let result = await Coordinator().run(command: "Open Atlas", mode: .assist, driver: driver)
        #expect(result.outcome == .stale)
        #expect(driver.calls == 0)
    }

    @Test func stopAndReentry() async {
        let driver = Script([start])
        let engine = Coordinator()
        let result = await engine.run(command: "Open Atlas", mode: .assist, driver: driver) { _ in
            let second = await engine.run(command: "Open Birch", mode: .assist, driver: driver)
            #expect(second.outcome == .busy)
            await engine.stop()
        }
        #expect(result.outcome == .cancelled)
        #expect(driver.calls == 0)
    }

    @Test func refusal() async {
        let engine = Coordinator()
        for (command, targets, expected) in [
            ("Open Atlas", [atlas,atlas], Outcome.ambiguous),
            ("Open Atlas", [], .blocked), ("Open Atlas and send", [atlas], .blocked),
            ("Open Atlas", [Target(id: "other", title: "Atlas", frame: atlas.frame)], .blocked)
        ] {
            let result = await engine.run(command: command, mode: .assist, driver: Demo(targets: targets))
            #expect(result.outcome == expected)
        }
    }

    @Test func verification() async {
        for (states,expected) in [([start],Outcome.incomplete),([wrong],.incomplete),([changed],.unknown),([],.unknown)] {
            let driver = Script([start,start] + states)
            let result = await Coordinator(timeout: .zero).run(command: "Open Atlas", mode: .assist, driver: driver)
            #expect(result.outcome == expected)
            #expect(driver.calls == 1)
        }
    }

    @Test func delayedOutcome() async {
        let driver = Script([start,start,start,done])
        let result = await Coordinator().run(command: "Open Atlas", mode: .assist, driver: driver)
        #expect(result.outcome == .verified)
        #expect(driver.calls == 1)
    }

    @Test func durableRecovery() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = Journal(url: url)
        try store.intent(UUID())
        let engine = Coordinator(journal: store)
        let receipt = await engine.run(command: "open atlas", mode: .assist, driver: Demo(targets: [atlas]))
        #expect(receipt.outcome == .verified)
        #expect(try Journal(url: url).unresolvedCount() == 1)
        let result = await engine.run(command: "open atlas", mode: .assist, driver: Script([start,start]))
        #expect(result.outcome == .unknown)
        #expect(try Journal(url: url).unresolvedCount() == 2)
        #expect(!String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("Atlas"))
    }

    @Test func storageFailureBlocksAction() async {
        let driver = Script([start,start])
        let engine = Coordinator(journal: Journal(url: FileManager.default.temporaryDirectory))
        let result = await engine.run(command: "Open Atlas", mode: .assist, driver: driver)
        #expect(result.outcome == .blocked)
        #expect(driver.calls == 0)
    }

    @Test func singleUse() {
        let p = DispatchPermit()
        #expect(p.consume())
        #expect(!p.consume())
        let q = DispatchPermit()
        q.cancel()
        #expect(!q.consume())
    }
}

private struct InterruptingDriver: WindowDriver {
    let snapshot: Snapshot
    let afterDispatch: Bool
    func observe() -> Snapshot { snapshot }
    func press(_ target: Target, in snapshot: Snapshot, permit: DispatchPermit) throws {
        if afterDispatch { _ = permit.consume() }
        permit.cancel()
        if !permit.consume() { throw CancellationError() }
    }
}

extension CoordinatorTests {
    @Test(arguments: [false,true]) func cancellationBoundary(_ after: Bool) async {
        let driver = InterruptingDriver(snapshot: start, afterDispatch: after)
        let token = DispatchPermit()
        let result = await Coordinator().run(command: "Open Atlas", mode: .assist, driver: driver, permit: token)
        #expect(result.outcome == (after ? .unknown : .cancelled))
        #expect(token.dispatched == after)
    }

    @Test func competingDispatches() async {
        let token = DispatchPermit()
        let count = await withTaskGroup(of: Int.self) { group in
            for _ in 0..<100 {
                group.addTask { token.consume() ? 1 : 0 }
            }
            var sum = 0
            for await value in group { sum += value }
            return sum
        }
        #expect(count == 1)
    }
}
