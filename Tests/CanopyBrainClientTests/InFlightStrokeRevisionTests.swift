import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient

/// Rebuilds pen strokes from posted native events only, independent of the plan and driver outcome.
@MainActor
private final class PenProbe {
    private(set) var committed: [[CGPoint]] = []
    private(set) var active: [CGPoint]?
    /// Drags posted while the pen was up would draw connecting lines or stray ink.
    private(set) var dragsWithPenUp = 0
    var isPenDown: Bool { active != nil }

    func consume(_ event: NativeEventRecord) {
        switch event {
        case .mouseDown("left", let point, _, _), .mouseDownModified("left", let point, _, _, _):
            active = [point]
        case .mouseDragged("left", let point, _), .mouseDraggedModified("left", let point, _, _):
            if active == nil { dragsWithPenUp += 1 }
            active?.append(point)
        case .mouseUp("left", let point, _, _), .mouseUpModified("left", let point, _, _, _):
            guard var stroke = active else { return }
            if stroke.last != point { stroke.append(point) }
            committed.append(stroke)
            active = nil
        default: break
        }
    }
}

@MainActor
@Suite("In-flight stroke revisions (deterministic mid-stroke transcript replay)", .serialized)
struct InFlightStrokeRevisionTests {
    private let target = InputTargetIdentity(
        bundleID: "com.apple.freeform", pid: 4_201, windowID: 701,
        windowBounds: CGRect(x: 100, y: 100, width: 900, height: 650),
        documentPath: nil, requireDocumentIdentity: false, displayID: 1, captureGeneration: 8)
    private let canvas = CGRect(x: 140, y: 140, width: 820, height: 570)
    private var surface: CanvasSurface { CanvasSurface(target: target, canvasBounds: canvas, safeInset: 4) }
    private let wave = [
        CGPoint(x: 220, y: 300), CGPoint(x: 360, y: 240), CGPoint(x: 500, y: 360),
        CGPoint(x: 640, y: 250), CGPoint(x: 780, y: 370),
    ]

    private func authority() -> LiveExecutionAuthority {
        let authority = LiveExecutionAuthority(mode: .drive)
        let detector = HumanTakeoverDetector(revoking: authority)
        detector.arm()
        #expect(authority.admit { { detector.isArmed } })
        return authority
    }

    // MARK: Parser

    @Test(arguments: [
        ("Canopy, move it a bit left", StrokeEdit.shift(.left, .small)),
        ("Actually, a little higher", .shift(.up, .small)),
        ("move the drawing right", .shift(.right, .normal)),
        ("nudge it down a lot", .shift(.down, .large)),
        ("Instead, make it smaller", .scale(grow: false, .normal)),
        ("bigger", .scale(grow: true, .normal)),
        ("Canopy, stop there.", .stopHere),
        ("skip the rest", .skipRest),
        ("थोड़ा ऊपर", .shift(.up, .small)),
        ("थोड़ा ऊपर करो।", .shift(.up, .small)),
        ("इसको थोड़ा ऊपर करो", .shift(.up, .small)),
        ("थोड़ा ऊपर".decomposedStringWithCanonicalMapping, .shift(.up, .small)),
        ("thoda upar", .shift(.up, .small)),
        ("thoda upar karo", .shift(.up, .small)),
        ("chhota karo", .scale(grow: false, .normal)),
        ("छोटा करो।", .scale(grow: false, .normal)),
        ("थोड़ा छोटा करो", .scale(grow: false, .small)),
        ("इसे बड़ा करो", .scale(grow: true, .normal)),
        ("यहीं रोको।", .stopHere),
        ("yahin roko", .stopHere),
        ("बाकी छोड़ दो", .skipRest),
        ("baaki chhod do", .skipRest),
    ])
    func parserAcceptsDrawingEdits(_ text: String, _ edit: StrokeEdit) {
        #expect(StrokeRevisionParser.parse(text) == edit)
    }

    @Test(arguments: ["left", "move the window left", "open the left panel", "stop", "draw a cat",
                      "Actually, use Friday", "", String(repeating: "a bit left ", count: 40),
                      "ऊपर", "upar", "रुको", "ruko",
                      "\"a bit left\"", "\"थोड़ा ऊपर\"", "'chhota karo'",
                      "थोड़ा ऊपर मत करो", "chhota mat karo", "don't make it smaller",
                      "Safari थोड़ा ऊपर करो", "Safari ko thoda upar karo", "window chhota karo",
                      "इसको थोड़ा ऊपर करो और heading bold कर दो"])
    func parserRefusesOtherText(_ text: String) {
        #expect(StrokeRevisionParser.parse(text) == nil)
    }

    @Test func malformedStrokeEventsCannotStartAnUtterance() throws {
        let bad: [[String: Any]] = [
            ["seq": true], ["seq": 0], ["seq": -1], ["seq": 1.25], ["seq": "1"],
            ["seq": 1, "text": ""], ["seq": 1, "text": String(repeating: "x", count: 201)],
            ["seq": 1, "final": false], ["seq": 1, "text": "smaller", "extra": 1]
        ]
        for fields in bad {
            let data = fields.merging(["cmd_id": "a"]) { first, _ in first }
            let json = try JSONSerialization.data(withJSONObject: ["type": "live.stroke", "session": "s", "data": data])
            #expect(BrainServerEvent.parse(jsonString: String(decoding: json, as: UTF8.self), expectedSession: "s") == nil)
        }
    }

    @Test func stopOrTargetChangeAfterRevisionReleasesAllInputs() async throws {
        for changeTarget in [false, true] {
            let gate = authority()
            let transport = RecordingEventTransport()
            let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0)
            var drags = 0
            var boundary = 0
            transport.onPost = { event, count in
                guard case .mouseDraggedModified = event else { return }
                drags += 1
                if drags == 2 { #expect(gate.strokePlan?.apply(.shift(.up, .small)) == .applied) }
                if drags == 5 {
                    boundary = count
                    if !changeTarget { gate.revoke() }
                }
            }
            let result = await driver.performCanvas(
                CanvasRequest(surface: surface, operation: .dragDraw(points: CanvasStrokePlanner.streamingWaypoints(wave), modifiers: ["shift"])),
                authority: gate, verifyTarget: { boundary == 0 || !changeTarget ? target : nil },
                confirm: { _ in true })
            #expect(!result.ok && result.dispatchCertainty == .possiblySent)
            #expect(result.releasedHeldInputs == 2)
            #expect(driver.releaseAllHeldInputs() == 0)
            #expect(gate.strokePlan == nil)
            try #require(boundary > 0 && transport.events.count == boundary + 2)
            guard case .keyUp = transport.events[boundary], case .mouseUp = transport.events[boundary + 1]
            else { Issue.record("Only releases should follow loss of authority"); return }
        }
    }

    @Test func revisionDuringApproachNeverPostsTheOldStart() async {
        let gate = authority()
        let transport = RecordingEventTransport()
        let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0)
        let probe = PenProbe()
        transport.onPost = { event, count in
            probe.consume(event)
            if count == 1 {
                #expect(gate.strokePlan?.apply(.shift(.down, .small)) == .applied)
            }
        }
        let result = await driver.performCanvas(
            CanvasRequest(surface: surface, operation: .dragDraw(points: wave)),
            authority: gate, verifyTarget: { target }, confirm: { _ in true })
        #expect(result.ok)
        #expect(probe.committed == [wave.map { CGPoint(x: $0.x, y: $0.y + 28) }])
    }

    @Test func outOfBoundsEditIsAtomicAndDoesNotReplayThePrefix() async {
        let gate = authority()
        let transport = RecordingEventTransport()
        let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0)
        let probe = PenProbe()
        transport.onPost = { event, _ in
            probe.consume(event)
            if case .mouseDragged = event, probe.active?.count == 2 {
                #expect(gate.strokePlan?.apply(.shift(.left, .large)) == .rejected(.outOfBounds))
                #expect(gate.strokePlan?.revision == 0)
            }
        }
        let path = [CGPoint(x: 250, y: 200), CGPoint(x: 550, y: 200), CGPoint(x: 150, y: 200)]
        let result = await driver.performCanvas(
            CanvasRequest(surface: surface, operation: .dragDraw(points: path)),
            authority: gate, verifyTarget: { target }, confirm: { _ in true })
        #expect(result.ok && probe.committed == [path])
    }

    @Test func transformedWaypointsStillRequireLiveHitTests() async {
        let gate = authority()
        let transport = RecordingEventTransport()
        let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0, approachTarget: false)
        var drags = 0
        transport.onPost = { event, _ in
            if case .mouseDragged = event {
                drags += 1
                if drags == 3 { #expect(gate.strokePlan?.apply(.shift(.down, .small)) == .applied) }
            }
        }
        let result = await driver.performCanvas(
            CanvasRequest(surface: surface, operation: .drawStrokes(strokes: [wave])),
            authority: gate, verifyTarget: { target }, confirm: { _ in true },
            verifyPoint: { point in drags < 3 || point == transport.cursorLocation })
        #expect(!result.ok && drags == 3)
        #expect(result.dispatchCertainty == .possiblySent)
        #expect(driver.releaseAllHeldInputs() == 0)
        #expect(transport.events.count == 5)
    }

    @Test func boundedRevisionsAndFinalWaypointDoNotCreateAnExtraMark() throws {
        let short = [CGPoint(x: 300, y: 300), CGPoint(x: 310, y: 300)]
        let plan = ActiveStrokePlan(strokes: [short, wave], safeRect: surface.safeRect, commandID: "draw")
        plan.advance(plan.next)
        plan.advance(plan.next)
        #expect(plan.apply(.scale(grow: true, .normal)) == .applied)
        #expect(plan.apply(.scale(grow: true, .normal)) == .rejected(.outOfBounds))
        #expect(plan.next == .penUp(short[1]))
        for index in 1..<ActiveStrokePlan.maxRevisions {
            let result = plan.apply(.shift(index.isMultiple(of: 2) ? .up : .down, .small))
            #expect(result == .applied)
        }
        #expect(plan.apply(.shift(.left, .small)) == .rejected(.limitReached))
        plan.advance(plan.next)
        guard case .penDown(let next) = plan.next else { Issue.record("Missing next stroke"); return }
        #expect(next.x < wave[0].x && surface.contains(next))
        var drags = 0
        while plan.next != .done {
            if case .drag = plan.next { drags += 1 }
            plan.advance(plan.next)
        }
        #expect(drags == wave.count - 1)
        plan.finish()
        #expect(plan.apply(.stopHere) == .rejected(.finished))
    }

    @Test func stopHereAndSkipRestKeepOnlyRequestedInk() async throws {
        for edit in [StrokeEdit.stopHere, .skipRest] {
            let gate = authority()
            let probe = PenProbe()
            let transport = RecordingEventTransport()
            let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0)
            let first = CanvasStrokePlanner.streamingWaypoints(wave)
            transport.onPost = { event, _ in
                probe.consume(event)
                if case .mouseDragged = event, probe.active?.count == 5 {
                    #expect(gate.strokePlan?.apply(edit) == .applied)
                }
            }
            let expected = edit == .stopHere ? Array(first.prefix(5)) : first
            let result = await driver.performCanvas(
                CanvasRequest(surface: surface, operation: .drawStrokes(strokes: [wave, wave]), requireVerification: true),
                authority: gate, verifyTarget: { target }, confirm: { _ in true },
                verifyReadback: {
                    probe.committed == [expected] && !probe.isPenDown
                        ? .verified("Matched expected ink") : .mismatch("Unexpected ink")
                })
            #expect(result.verified && probe.dragsWithPenUp == 0)
            #expect(gate.strokePlan == nil)
        }
    }
}
