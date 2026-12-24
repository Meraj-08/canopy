import CoreGraphics
import Foundation
import Testing
import os
@testable import CanopyBrainClient

@MainActor
struct PointerTakeoverTests {
    @Test(arguments: [PointerTolerance.standard, .assistive])
    func recordedMotion(tolerance: PointerTolerance) {
        let detector = HumanTakeoverDetector(config: .init(pointerTolerance: tolerance)) { _ in }
        let tag = LiveCGEventDriver.defaultMagicTag
        detector.arm(initialCursor: .zero)
        for i in 0..<60_000 {
            let point = CGPoint(x: [1, -2, 2, -1, 0][i % 5], y: i % 2)
            if detector.observeMouseMove(to: point, nowMs: UInt64(i * 10)) != nil {
                Issue.record("Jitter stopped the task at sample \(i)")
                return
            }
        }
        // Separate bumps should age out.
        for i in 1...5 {
            #expect(detector.observeMouseMove(to: CGPoint(x: i * 7, y: 0), nowMs: UInt64(600_000 + i * 800)) == nil)
        }

        let limit = tolerance == .standard ? 12 : 24
        for speed in [5, 10, 20] {
            detector.arm(initialCursor: CGPoint(x: -10, y: -100))
            for i in 1...limit {
                let event = detector.observeMouseMove(to: CGPoint(x: i - 10, y: -100), nowMs: UInt64(i * 1000 / speed))
                #expect((event != nil) == (i == limit))
            }
        }

        detector.arm(initialCursor: .zero)
        for i in 1...limit {
            let x = i * 100
            let pip = CGPoint(x: x, y: 80)
            let t = UInt64(i * 15)
            #expect(detector.observeMouseMove(to: pip, userDataTag: tag, nowMs: t) == nil)
            #expect(detector.observeMouseClick(at: pip, userDataTag: tag, nowMs: t) == nil)
            #expect(detector.observeKeyDown(keyCode: 0, userDataTag: tag, nowMs: t) == nil)
            let event = detector.observeMouseMove(to: CGPoint(x: x + 1, y: 80), nowMs: t + 1)
            #expect((event != nil) == (i == limit))
        }

        detector.arm(initialCursor: .zero)
        for i in 1...(limit * 2) {
            let event = detector.observeMouseMove(to: CGPoint(x: Double(i) / 2, y: 0), nowMs: UInt64(i * 8))
            #expect((event != nil) == (i == limit * 2))
        }
        detector.arm(initialCursor: .zero)
        #expect(detector.observeMouseMove(to: CGPoint(x: 160, y: -90), nowMs: 5)?.kind == .mouseDisplacement)
    }

    @Test func takeoverRevokesBeforeNextWrite() throws {
        let gate = LiveExecutionAuthority(mode: .drive)
        let detector = HumanTakeoverDetector(revoking: gate)
        detector.arm(initialCursor: .zero)
        let admitted = gate.admit(startMonitor: { { detector.isArmed } })
        try #require(admitted)
        let revision = try #require(gate.activeRevision)
        let began = gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 5)
        try #require(began)
        for i in 1...4 {
            detector.observeMouseMove(to: CGPoint(x: i * 3, y: 0), nowMs: UInt64(i * 90))
        }
        #expect(!gate.isActive)
        #expect(!gate.commitWrite())
        #expect(detector.takeoverCount == 1)
    }

    private func session() throws -> (LiveExecutionAuthority, HumanTakeoverDetector) {
        let gate = LiveExecutionAuthority(mode: .drive)
        let detector = HumanTakeoverDetector(revoking: gate)
        detector.arm(initialCursor: .zero)
        let admitted = gate.admit(startMonitor: { { detector.isArmed } })
        try #require(admitted)
        return (gate, detector)
    }

    private func assertPaused(_ gate: LiveExecutionAuthority) throws {
        let revision = try #require(gate.activeRevision)
        #expect(!gate.consume { true })
        #expect(!gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 10))
        #expect(!gate.commitWrite())
    }

    @Test(arguments: [false, true], [false, true])
    func independentPauses(lessonFirst: Bool, releaseLessonFirst: Bool) throws {
        let (gate, detector) = try session()
        if lessonFirst { gate.setLessonWaiting(true, detector: detector) }
        let id = detector.openReview(window: 42, overlay: nil)
        try assertPaused(gate)
        if !lessonFirst { gate.setLessonWaiting(true, detector: detector) }
        if releaseLessonFirst { gate.setLessonWaiting(false, detector: detector) }
        try assertPaused(gate)
        try #require(detector.beginSettling(for: id, nowMs: 1000))
        try assertPaused(gate)
        #expect(detector.settlement(id, nowMs: 1000) == .waiting)
        #expect(detector.settlement(id, nowMs: 1299) == .waiting)
        try assertPaused(gate)
        #expect(detector.settlement(id, nowMs: 1300) == .ready)
        if !releaseLessonFirst {
            try assertPaused(gate)
            gate.setLessonWaiting(false, detector: detector)
        }
        #expect(gate.consume { true })
        #expect(gate.commitWrite())
    }

    @Test func restingBeforeAllowDoesNotShortenWait() throws {
        let (gate, detector) = try session()
        let id = detector.openReview(window: 42, overlay: nil)
        detector.observeMouseMove(to: CGPoint(x: 45, y: 20), nowMs: 600)
        try #require(detector.beginSettling(for: id, nowMs: 1000))
        #expect(detector.settlement(id, nowMs: 1000) == .waiting)
        detector.observeMouseMove(to: CGPoint(x: 80, y: 20), nowMs: 1040)
        #expect(detector.settlement(id, nowMs: 1339) == .waiting)
        try assertPaused(gate)
        #expect(detector.settlement(id, nowMs: 1340) == .ready)
        #expect(!detector.reviewPending)
        #expect(gate.commitWrite())
    }

    @Test func lateMotionExtendsRestAndRebases() throws {
        let (gate, detector) = try session()
        let revision = try #require(gate.activeRevision)
        let began = gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 5)
        try #require(began)
        let id = detector.openReview(window: 42, overlay: nil)
        #expect(!gate.commitWrite())
        detector.observeMouseMove(to: CGPoint(x: 200, y: 0), nowMs: 990)
        try #require(detector.beginSettling(for: id, nowMs: 1000))
        #expect(detector.settlement(id, nowMs: 1280) == .waiting)
        detector.observeMouseMove(to: CGPoint(x: 300, y: 0), nowMs: 1289)
        #expect(detector.settlement(id, nowMs: 1588) == .waiting)
        #expect(!gate.commitWrite())
        #expect(detector.settlement(id, nowMs: 1589) == .ready)
        #expect(detector.observeMouseMove(to: CGPoint(x: 301, y: 0), nowMs: 1590) == nil)
        #expect(gate.commitWrite())
        #expect(detector.observeMouseMove(to: CGPoint(x: 312, y: 0), nowMs: 1591) != nil)
        #expect(!gate.commitWrite())
    }

    @Test(arguments: [UInt64(6000), 8700])
    func lateFirstPollCannotApprove(now: UInt64) throws {
        let (gate, detector) = try session()
        let id = detector.openReview(window: 42, overlay: nil)
        try #require(detector.beginSettling(for: id, nowMs: 1000))
        #expect(detector.settlement(id, nowMs: now) == .stopped)
        #expect(detector.takeoverCount == 1)
        #expect(!gate.isActive && !gate.commitWrite())
    }

    @Test func delayedMotionUsesEventGapButRestUsesDelivery() throws {
        let (gate, detector) = try session()
        let event = try #require(CGEvent(source: nil))
        func deliver(x: Int, at stamp: UInt64, received: UInt64) {
            event.location = CGPoint(x: x, y: 0)
            event.timestamp = stamp * 1_000_000
            detector.receive(.mouseMoved, event, deliveredMs: received)
        }
        let id = detector.openReview(window: 42, overlay: nil)
        try #require(detector.beginSettling(for: id, nowMs: 1000))
        deliver(x: 40, at: 1050, received: 1290)
        #expect(detector.settlement(id, nowMs: 1589) == .waiting)
        #expect(!gate.commitWrite())
        #expect(detector.settlement(id, nowMs: 1590) == .ready)
        // A real 750 ms pause resets displacement even with bunched callbacks.
        deliver(x: 46, at: 1600, received: 1800)
        deliver(x: 52, at: 2350, received: 2350)
        #expect(detector.isArmed)
        // A delivery gap above 750 ms must not erase continuous travel.
        deliver(x: 58, at: 3050, received: 3200)
        #expect(detector.takeoverCount == 1)
        #expect(!gate.commitWrite())
    }

    @Test func staleMonitorBlocksWriteEvenWithEnabledTap() throws {
        let gate = LiveExecutionAuthority(mode: .drive)
        let start = ContinuousClock.now
        let pulse = HumanTakeoverDetector.Heartbeat(last: start)
        let elapsed = OSAllocatedUnfairLock(initialState: 299)
        let admitted = gate.admit(startMonitor: {
            { pulse.fresh(at: start + .milliseconds(elapsed.withLock { $0 })) }
        })
        try #require(admitted)
        elapsed.withLock { $0 = 300 }
        #expect(!gate.commitWrite())
        #expect(gate.isRevoked)
    }

    @Test func continuedMotionStopsAfterFiveSeconds() throws {
        let (gate, detector) = try session()
        let id = detector.openReview(window: 42, overlay: nil)
        try #require(detector.beginSettling(for: id, nowMs: 1000))
        for t in stride(from: 1000, to: 6000, by: 100) {
            detector.observeMouseMove(to: CGPoint(x: t, y: 0), nowMs: UInt64(t))
            #expect(detector.settlement(id, nowMs: UInt64(t)) == .waiting)
            #expect(!gate.commitWrite())
        }
        #expect(detector.settlement(id, nowMs: 6000) == .stopped)
        #expect(!gate.isActive)
        #expect(detector.takeoverCount == 1)
    }

    @Test func healthyRestIsRequired() async throws {
        let (gate, detector) = try session()
        let id = detector.openReview(window: 42, overlay: nil)
        detector.observeMouseMove(to: CGPoint(x: 50, y: 0), nowMs: 900)
        try #require(detector.beginSettling(for: id, nowMs: 1000))
        detector.observeMouseMove(to: CGPoint(x: 50, y: 0), nowMs: 1199)
        #expect(detector.settlement(id, nowMs: 1200) == .waiting)
        let event = try #require(CGEvent(source: nil))
        detector.receive(.tapDisabledByTimeout, event)
        let allowed = await detector.waitForRest(id, deadline: .now + .seconds(1))
        #expect(!allowed)
        #expect(!gate.commitWrite())
    }

    @Test func cancelledWaitCannotReleaseANewerCard() async throws {
        let (gate, detector) = try session()
        let id = detector.openReview(window: 42, overlay: nil)
        detector.observeMouseMove(to: CGPoint(x: 40, y: 20))
        try #require(detector.beginSettling(for: id))
        let task = Task { await detector.waitForRest(id, deadline: .now + .seconds(1)) }
        let next = detector.openReview(window: 42, overlay: nil)
        task.cancel()
        let approved = await task.value
        #expect(!approved)
        detector.cancelReview(id)
        try assertPaused(gate)
        try #require(detector.beginSettling(for: next))
        let allowed = await detector.waitForRest(next, deadline: .now + .seconds(1))
        #expect(allowed)
        #expect(gate.commitWrite())
    }

    @Test func expiredApprovalCannotResume() async throws {
        let (gate, detector) = try session()
        let id = detector.openReview(window: 42, overlay: nil)
        detector.observeMouseMove(to: CGPoint(x: 90, y: 0))
        try #require(detector.beginSettling(for: id))
        let approved = await detector.waitForRest(id, deadline: .now + .milliseconds(10))
        #expect(!approved)
        #expect(!gate.commitWrite())
        detector.setReviewWindow(43)
        detector.cancelReview(id)
        #expect(!detector.beginSettling(for: id))
        #expect(detector.settlement(id, nowMs: HumanTakeoverDetector.monotonicMs()) == .stopped)
        try assertPaused(gate)
    }

    enum Interruption: CaseIterable { case stop, escape, click, scroll, key }

    @Test(arguments: Interruption.allCases, [false, true])
    func interruptsReview(_ input: Interruption, settling: Bool) throws {
        let (gate, detector) = try session()
        gate.setLessonWaiting(true, detector: detector)
        let id = detector.openReview(window: 42, overlay: nil)
        detector.observeMouseMove(to: CGPoint(x: 100, y: 0))
        if settling { try #require(detector.beginSettling(for: id)) }
        switch input {
        case .stop: gate.revoke()
        case .escape:
            detector.observeKeyDown(keyCode: 53, nowMs: 1000)
            #expect(detector.observeKeyDown(keyCode: 53, nowMs: 1250)?.kind == .doubleEscape)
        case .click: detector.observeMouseClick(at: .zero)
        case .scroll:
            let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                            wheelCount: 1, wheel1: 5, wheel2: 0, wheel3: 0))
            detector.receive(.scrollWheel, wheel) { _ in settling ? 42 : 17 }
        case .key: detector.observeKeyDown(keyCode: 0)
        }
        if settling {
            #expect(detector.settlement(id, nowMs: HumanTakeoverDetector.monotonicMs()) == .stopped)
        }
        detector.setReviewWindow(nil)
        gate.setLessonWaiting(false, detector: detector)
        #expect(!gate.isActive)
        #expect(!gate.commitWrite())
    }

    @Test func obscuredCardDoesNotExemptScroll() throws {
        let detector = HumanTakeoverDetector { _ in }
        detector.arm()
        detector.setReviewWindow(42)
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                        wheelCount: 1, wheel1: 4, wheel2: 0, wheel3: 0))
        wheel.location = CGPoint(x: -20, y: 100)
        #expect(wheel.getIntegerValueField(.mouseEventWindowUnderMousePointer) == 0)
        let rows: [[String: Any]] = [88, 91, 17, 42].map { number in
            [kCGWindowNumber as String: number,
             kCGWindowBounds as String: CGRect(x: -50, y: 0, width: 200, height: 200).dictionaryRepresentation]
        }
        detector.receive(.scrollWheel, wheel) {
            HumanTakeoverDetector.frontWindow(at: $0, rows: [rows[0], rows[1], rows[3]], overlays: [88, 91])
        }
        #expect(detector.isArmed)
        detector.receive(.scrollWheel, wheel) {
            HumanTakeoverDetector.frontWindow(at: $0, rows: rows, overlays: [88, 91])
        }
        #expect(!detector.isArmed)
        detector.arm()
        detector.setReviewWindow(42)
        detector.receive(.scrollWheel, wheel) { _ in nil }
        #expect(!detector.isArmed)
    }

    @Test(arguments: [PointerTolerance.standard, .assistive])
    func pendingApproval(tolerance: PointerTolerance) throws {
        let detector = HumanTakeoverDetector(config: .init(pointerTolerance: tolerance)) { _ in }
        func replay(_ type: CGEventType, _ window: Int64) throws {
            let event: CGEvent
            if type == .scrollWheel {
                event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                             wheelCount: 1, wheel1: 5, wheel2: 0, wheel3: 0))
                #expect(event.getIntegerValueField(.mouseEventWindowUnderMousePointer) == 0)
            } else {
                event = try #require(CGEvent(source: nil))
                event.type = type
                event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: window)
            }
            event.location = CGPoint(x: 800, y: -300)
            detector.receive(type, event) { point in
                let row: [String: Any] = [
                    kCGWindowNumber as String: window,
                    kCGWindowBounds as String: CGRect(x: 750, y: -400, width: 200, height: 200).dictionaryRepresentation
                ]
                return HumanTakeoverDetector.frontWindow(at: point, rows: [row])
            }
        }
        detector.arm(initialCursor: .zero)
        let limit = tolerance == .standard ? 12 : 24
        #expect(detector.observeMouseMove(to: CGPoint(x: limit - 1, y: 0)) == nil)
        detector.setReviewWindow(42)
        try replay(.mouseMoved, 17)
        #expect(detector.isArmed)
        try replay(.scrollWheel, 42)
        #expect(detector.isArmed)
        try replay(.leftMouseDown, 42)
        #expect(detector.isArmed)
        try replay(.leftMouseDragged, 42)
        #expect(detector.isArmed)
        detector.setReviewWindow(nil)
        #expect(detector.observeMouseMove(to: CGPoint(x: 801, y: -300)) == nil)
        #expect(detector.observeMouseMove(to: CGPoint(x: 800 + limit, y: -300)) != nil)
        for type in [CGEventType.leftMouseDown, .scrollWheel, .leftMouseDragged, .rightMouseDown] {
            detector.arm(initialCursor: .zero)
            detector.setReviewWindow(42)
            try replay(type, 17)
            #expect(!detector.isArmed)
        }
        detector.arm()
        detector.setReviewWindow(42)
        #expect(detector.observeKeyDown(keyCode: 0)?.kind == .keyPress)
        detector.arm()
        detector.setReviewWindow(0)
        try replay(.scrollWheel, 0)
        #expect(!detector.isArmed)
    }
}
