import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient

/// Reconstructs canvas state from posted native events without consulting the driver outcome.
/// This is deliberately smaller than a creative app: it checks pen boundaries and coordinates,
/// while supervised installed-app acceptance remains responsible for visual legibility.
@MainActor
private final class IndependentCanvasProbe {
    private(set) var committed: [[CGPoint]] = []
    private(set) var active: [CGPoint]?

    var isPenDown: Bool { active != nil }

    func consume(_ event: NativeEventRecord) {
        switch event {
        case .mouseDown("left", let point, _, _),
             .mouseDownModified("left", let point, _, _, _):
            active = [point]
        case .mouseDragged("left", let point, _),
             .mouseDraggedModified("left", let point, _, _):
            active?.append(point)
        case .mouseUp("left", let point, _, _),
             .mouseUpModified("left", let point, _, _, _):
            guard var stroke = active else { return }
            if stroke.last != point { stroke.append(point) }
            committed.append(stroke)
            active = nil
        default:
            break
        }
    }
}

@MainActor
@Suite("Creative drawing acceptance (deterministic transport simulation)")
struct CreativeDrawingAcceptanceTests {
    private let target = InputTargetIdentity(
        bundleID: "com.apple.freeform",
        pid: 4_201,
        windowID: 701,
        windowBounds: CGRect(x: 100, y: 100, width: 900, height: 650),
        documentPath: nil,
        requireDocumentIdentity: false,
        displayID: 1,
        captureGeneration: 8
    )

    private func authority() -> LiveExecutionAuthority {
        let authority = LiveExecutionAuthority(mode: .drive)
        let detector = HumanTakeoverDetector(revoking: authority)
        detector.arm()
        #expect(authority.admit { { detector.isArmed } })
        return authority
    }

    @Test func handwritingAndFreehandCoordinatesHaveIndependentReadback() async throws {
        let canvas = CGRect(x: 140, y: 140, width: 820, height: 570)
        let surface = CanvasSurface(target: target, canvasBounds: canvas, safeInset: 4)
        let writingArea = CGRect(x: 220, y: 190, width: 360, height: 120)
        let handwriting = try CanvasStrokePlanner.handwriting("Canopy", in: writingArea)
        let freehand = try CanvasStrokePlanner.freehand(
            points: [
                CGPoint(x: 650, y: 220), CGPoint(x: 710, y: 170),
                CGPoint(x: 770, y: 270), CGPoint(x: 830, y: 190),
            ],
            in: surface.safeRect
        )
        let planned = handwriting + freehand
        let expected = planned.map(CanvasStrokePlanner.streamingWaypoints)
        let probe = IndependentCanvasProbe()
        let transport = RecordingEventTransport(initialCursor: CGPoint(x: 180, y: 180))
        transport.onPost = { event, _ in probe.consume(event) }
        let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0)

        let result = await driver.performCanvas(
            CanvasRequest(
                surface: surface,
                operation: .drawStrokes(strokes: planned),
                requireVerification: true
            ),
            authority: authority(),
            verifyTarget: { target },
            confirm: { _ in true },
            verifyReadback: {
                probe.committed == expected && !probe.isPenDown
                    ? .verified("Independent event reconstruction matched every drawing coordinate.")
                    : .mismatch("Independent event reconstruction differed from the drawing plan.")
            }
        )

        #expect(result.ok && result.verified)
        #expect(result.dispatchCertainty == .observedEffect)
        #expect(probe.committed == expected)
        #expect(!probe.isPenDown)
        let coordinateTolerance = writingArea.insetBy(dx: -0.01, dy: -0.01)
        #expect(probe.committed.dropLast().joined().allSatisfy { coordinateTolerance.contains($0) })
        #expect(probe.committed.last?.first == freehand[0].first)
        #expect(probe.committed.last?.last == freehand[0].last)
        #expect(driver.releaseAllHeldInputs() == 0)
    }

    @Test func midStrokeStopHasNoLateDragAndFreshCorrectionResumesSafely() async throws {
        let canvas = CGRect(x: 140, y: 140, width: 820, height: 570)
        let surface = CanvasSurface(target: target, canvasBounds: canvas, safeInset: 4)
        let original = [
            CGPoint(x: 220, y: 240), CGPoint(x: 360, y: 180),
            CGPoint(x: 500, y: 300), CGPoint(x: 640, y: 190),
            CGPoint(x: 800, y: 310),
        ]
        let corrected = [
            CGPoint(x: 240, y: 440), CGPoint(x: 380, y: 360),
            CGPoint(x: 520, y: 460), CGPoint(x: 700, y: 370),
        ]
        let transport = RecordingEventTransport(initialCursor: CGPoint(x: 180, y: 180))
        let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0)
        let stoppedAuthority = authority()
        let stoppedProbe = IndependentCanvasProbe()
        var drags = 0
        var stopBoundary: Int?
        transport.onPost = { event, count in
            stoppedProbe.consume(event)
            if case .mouseDragged = event {
                drags += 1
                if drags == 4 {
                    stopBoundary = count
                    stoppedAuthority.revoke()
                }
            }
        }

        let stopped = await driver.performCanvas(
            CanvasRequest(surface: surface, operation: .drawStrokes(strokes: [original])),
            authority: stoppedAuthority,
            verifyTarget: { target },
            confirm: { _ in true }
        )

        #expect(stopped.error == .authorityRevoked)
        #expect(stopped.dispatchCertainty == .possiblySent)
        #expect(stopped.releasedHeldInputs == 1)
        #expect(!stoppedProbe.isPenDown)
        let boundary = try #require(stopBoundary)
        let afterStop = Array(transport.events.dropFirst(boundary))
        #expect(afterStop.count == 1)
        if case .mouseUp("left", _, _, _) = afterStop.first {} else {
            Issue.record("Only the mandatory mouse release may follow Stop.")
        }
        let countAfterRelease = transport.events.count
        await Task.yield()
        try await Task.sleep(for: .milliseconds(2))
        #expect(transport.events.count == countAfterRelease)
        #expect(driver.releaseAllHeldInputs() == 0)

        // A stopped authority cannot be reused for the correction and must send no input.
        let refusedStart = transport.events.count
        let refused = await driver.performCanvas(
            CanvasRequest(surface: surface, operation: .drawStrokes(strokes: [corrected])),
            authority: stoppedAuthority,
            verifyTarget: { target },
            confirm: { _ in true }
        )
        #expect(!refused.ok && refused.dispatchCertainty == .notSent)
        #expect(transport.events.count == refusedStart)

        // Resume uses a new authority and an independently checked corrected stroke.
        let correctedProbe = IndependentCanvasProbe()
        transport.onPost = { event, _ in correctedProbe.consume(event) }
        let expectedCorrection = CanvasStrokePlanner.streamingWaypoints(corrected)
        let resumed = await driver.performCanvas(
            CanvasRequest(
                surface: surface,
                operation: .drawStrokes(strokes: [corrected]),
                requireVerification: true
            ),
            authority: authority(),
            verifyTarget: { target },
            confirm: { _ in true },
            verifyReadback: {
                correctedProbe.committed == [expectedCorrection] && !correctedProbe.isPenDown
                    ? .verified("Fresh correction matched the independently reconstructed stroke.")
                    : .mismatch("Fresh correction did not match the requested coordinates.")
            }
        )
        #expect(resumed.ok && resumed.verified)
        #expect(correctedProbe.committed == [expectedCorrection])
        #expect(!correctedProbe.isPenDown)
        #expect(driver.releaseAllHeldInputs() == 0)
    }
}
