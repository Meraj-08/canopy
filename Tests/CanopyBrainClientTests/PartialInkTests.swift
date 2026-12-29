import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct PartialInkTests {
    @Test func noUniqueTailOnRetraceOrIntersection() {
        let frame = CanvasVerificationTests.frame()
        let window = CGRect(x: 0, y: 0, width: 600, height: 500)
        let start = CGPoint(x: 80, y: 100)
        let end = CGPoint(x: 180, y: 100)
        for points in [[start, end, start],
                       [start, end, CGPoint(x: 180, y: 140), CGPoint(x: 80, y: 60)]] {
            #expect(InkBaseline(frame, window: window, canvas: window, points: points) == nil)
        }
    }

    @Test(arguments: ["note", "changed", "replaced", "document", "zoom", "tool", "scroll", "moved", "gap",
                      "extra", "missing", "expired", "replay", "stop", "second", "revision", "unresolved", "noAX", "transform", "pen", "extraAfter"])
    func signedTail(_ scenario: String) async throws {
        let bounds = CGRect(x: -450, y: 50, width: 300, height: 250)
        let bundle = "com.example.fixture"
        let geometry = DisplayGeometry(id: 101, widthPt: 500, heightPt: 400, scale: 2, originX: -500)
        let scope = WindowCaptureScope(pid: 100, bundle: bundle, windowID: 51, bounds: bounds, display: geometry)
        let display = WindowDisplay(cocoaBounds: CGRect(x: -500, y: 0, width: 500, height: 400),
                                    visible: CGRect(x: -500, y: 0, width: 500, height: 400),
                                    primaryTop: 400, id: 101, scale: 2, isPrimary: true)
        let blank = CanvasVerificationTests.frame()
        var evidence: PartialInkEvidence?
        let transport = RecordingEventTransport(initialCursor: CGPoint(x: -410, y: 100))
        let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0, approachTarget: false)
        var approvals = 0
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let broker = try ExecutionBroker(directory: folder)
        func execute(resume: Bool) async throws -> DesktopResult {
            let id = resume ? "tail" : "start"
            guard case .accepted(let grant) = try broker.admit(caller: "test", request: id, body: id) else {
                throw ExecutionBroker.Failure.unavailable
            }
            defer { broker.finish(grant) }
            let authority = LiveExecutionAuthority(mode: .drive)
            try #require(authority.admit { { true } })
            let executor = DesktopActionExecutor(ownerToken: "token", authority: authority)
            executor.isolatedBroker = broker
            executor.generalActions = true
            executor.generalConsent = { true }
            executor.confirmAction = { _, valid in approvals += 1; return valid() }
            let generation = executor.bindObservationScope(scope, mediaRequirement: .imageRequired)
            let frame = CapturedObservationFrame(seq: 1, jpeg: Data([1]), captureGeneration: generation,
                scope: scope, imageSizePx: CGSize(width: 600, height: 500))
            var interrupt = false
            transport.onPost = { event, _ in
                if resume, scenario == "revision", case .mouseDown = event {
                    #expect(authority.strokePlan?.apply(.shift(.down, .small)) == .applied)
                }
                if !resume, case .mouseDragged = event { interrupt = true }
            }
            let source = ManipulationBoundary.Window(
                identity: InputTargetIdentity(bundleID: bundle, pid: 100, windowID: 51, windowBounds: bounds,
                    documentPath: resume && scenario == "document" ? "other" : "note", displayID: 101,
                    captureGeneration: generation),
                title: "Map", current: { true }, hit: { _ in
                    if interrupt {
                        interrupt = false
                        authority.revoke()
                        guard case .mouseUp = transport.events.last else { Issue.record("Pen still held"); return nil }
                        evidence = authority.strokePlan?.takePartialInk()
                        #expect(authority.strokePlan?.takePartialInk() == nil)
                        return nil
                    }
                    return .init(canvasID: resume && scenario == "replaced" ? 3 : 2, inkControls: {
                        if scenario == "noAX" || (resume && scenario == "tool") { return nil }
                        return .init(window: 1, canvas: resume && scenario == "replaced" ? 3 : 2,
                                     pen: resume && scenario == "pen" ? 6 : 4, zoom: 5,
                                     scale: resume && scenario == "zoom" ? 2 : 1,
                                     transform: resume && scenario == "transform"
                                        ? CGAffineTransform(translationX: 1, y: 0) : .identity)
                    }, canvas: bounds.insetBy(dx: 10, dy: 10), scroll: { resume && scenario == "scroll" ? [1] : [0] })
                }, containsLabel: { _ in false }, focus: { true })
            var reads = 0
            executor.isolatedManipulation = .init(source: source,
                image: .init(binding: VisualFrameBinding(frame, layoutRevision: 3), preview: frame,
                    current: { true }, matchingTimestamp: { frame.timestamp }, refresh: { true },
                    captureCanvas: { _ in
                        guard resume else { return blank }
                        if scenario == "missing" { return nil }
                        if scenario == "second" { evidence?.invalidate() }
                        if scenario == "stop" { authority.revoke() }
                        reads += 1
                        var bytes = blank.bytes
                        bytes[0] = 0 // unrelated note text, outside map
                        let end = reads > 1 ? 220 : scenario == "moved" ? 119 : 120
                        for x in 80...end where scenario != "gap" || x != 106 { bytes[(600*100+x)*4] = 0 }
                        if scenario == "changed" { bytes[(600*200+90)*4] = 0 }
                        if scenario == "extra" || (scenario == "extraAfter" && reads > 1) { bytes[(600*101+120)*4] = 0 }
                        return CanvasPixels(width: 600, height: 500, bytes: bytes)
                    }), displays: { [display] }, windowAt: { _, _ in nil }, windowOn: { _, _ in nil }, driver: driver,
                opener: SafeTargetOpener(transport: RecordingOpenTargetTransport(),
                    fileSystem: InMemoryFolderValidationFileSystem(directories: []), homeDirectory: "/Users/fixture"),
                canPost: { true })
            let tail = resume && scenario != "replay"
            let action = try NativeGateTests().signed("canvas", args: [
                "canvas_op": "draw", "x": tail ? 120 : 80, "y": 100, "dx": 220, "dy": 100,
                "points": tail ? "120,100;220,100" : "80,100;120,100;220,100"
            ], bundle: bundle, bound: true, id: id)
            if resume { executor.partialInkReview = evidence }
            return await executor.execute(action, sessionID: "ss", mode: .drive, grant: grant)
        }
        let partial = try await execute(resume: false)
        try #require(partial.partialChange && broker.hasBlockingReceipts)
        if scenario == "noAX" {
            #expect(evidence == nil)
            return
        }
        let proof = try #require(evidence)
        #expect(proof.tail == [CGPoint(x: -390, y: 100), CGPoint(x: -340, y: 100)])
        if scenario == "expired" {
            evidence = PartialInkEvidence(commandID: proof.commandID, surface: proof.surface,
                baseline: proof.baseline, index: proof.index, expires: .now)
        }
        let count = transport.events.count
        if scenario == "unresolved" {
            do {
                _ = try broker.admit(caller: "test", request: "tail", body: "tail")
                Issue.record("Unresolved input must block a fresh grant")
            } catch ExecutionBroker.Failure.unavailable {}
            #expect(transport.events.count == count)
            return
        }
        let review = try #require(broker.beginUnresolvedIntentReview())
        try broker.acknowledgeUnresolvedIntent(review, manuallyInspected: true)
        let result = try await execute(resume: true)
        let posted = Array(transport.events.dropFirst(count))
        if scenario == "note" {
            #expect(result.verified && approvals == 2, "\(result)")
            try #require(posted.count == 3)
            guard case .mouseDown(_, let start, _, _) = posted[0],
                  case .mouseDragged(_, let end, _) = posted[1], case .mouseUp = posted[2] else {
                Issue.record("Unexpected tail input"); return
            }
            #expect([start, end] == proof.tail)
        } else if scenario == "extraAfter" {
            #expect(!result.verified && broker.hasBlockingReceipts && posted.count == 3)
            return
        } else if scenario == "revision" {
            try #require(posted.count == 2)
            guard case .mouseDown = posted[0], case .mouseUp = posted[1] else {
                Issue.record("Revised continuation dragged"); return
            }
            #expect(!result.ok && broker.hasBlockingReceipts)
            return
        } else {
            #expect(!result.ok && posted.isEmpty, "\(result)")
        }
        #expect(!broker.hasBlockingReceipts)
    }
}
