import CoreGraphics
import Foundation
import Testing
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

    @Test func obscuredCardDoesNotExemptScroll() throws {
        let detector = HumanTakeoverDetector { _ in }
        detector.arm()
        detector.setReviewWindow(42)
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                        wheelCount: 1, wheel1: 4, wheel2: 0, wheel3: 0))
        wheel.location = CGPoint(x: -20, y: 100)
        let rows: [[String: Any]] = [17, 42].map { number in
            [kCGWindowNumber as String: number,
             kCGWindowBounds as String: CGRect(x: -50, y: 0, width: 200, height: 200).dictionaryRepresentation]
        }
        detector.receive(.scrollWheel, wheel) { HumanTakeoverDetector.frontWindow(at: $0, rows: rows) }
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
            let event = try #require(CGEvent(source: nil))
            event.type = type
            event.location = CGPoint(x: 800, y: -300)
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: window)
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
