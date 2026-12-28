import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient

/// Runs only through the offline release scorecard. All handles and frames are synthetic.
@MainActor
struct ReleaseWorkflowEvaluationTests {
    @Test func productionExecutors() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let python = env["CANOPY_RELEASE_PYTHON"], let root = env["CANOPY_RELEASE_ROOT"] else { return }
        let process = Process()
        let input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-B", root + "/benchmarks/release_workflows/fixture.py"]
        process.environment = env.filter { ["HOME", "CFFIXED_USER_HOME", "TMPDIR", "PATH", "TZ", "CANOPY_RELEASE_JOINED_ONLY"].contains($0.key) }
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        }
        var world: ReleaseWorkflowDesktop?
        while let line = try readLine(output.fileHandleForReading) {
            let packet = try #require(JSONSerialization.jsonObject(with: line) as? [String: Any])
            var response: [String: Any] = [:]
            switch packet["type"] as? String {
            case "case":
                let spec = try #require(packet["case"] as? [String: String])
                world = try ReleaseWorkflowDesktop(spec)
                response = ["ready": true]
                if spec["workflow"] == "C", let text = spec["correction"],
                   case .correction(let change) = CommandIntentParser.parse(text) {
                    response["correction"] = change
                }
            case "canvas-check-native", "canvas-check-retry-native":
                let desktop = try #require(world)
                response = ["acknowledged": try desktop.acknowledgeNativeCanvasReceipt(
                    allowAlreadyClear: packet["type"] as? String == "canvas-check-retry-native")]
            case "canvas-check-stopped":
                let desktop = try #require(world)
                response = ["acknowledged": try desktop.acknowledgeStoppedCanvas(
                    command: try #require(packet["command"] as? String))]
            case "canvas-reconnect":
                let previous = try #require(world)
                do {
                    world = try ReleaseWorkflowDesktop(previous)
                    response = ["admitted": true]
                } catch ExecutionBroker.Failure.unavailable {
                    response = ["admitted": false]
                }
            case "action.execute":
                let desktop = try #require(world)
                let data = try #require(packet["data"] as? [String: Any])
                let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: data))
                response = await desktop.run(action, session: try #require(packet["session"] as? String))
            case "row":
                let row = try JSONSerialization.data(withJSONObject: try #require(packet["row"]), options: [.sortedKeys])
                print("RELEASE_WORKFLOW " + String(decoding: row, as: UTF8.self))
            default:
                throw CocoaError(.fileReadCorruptFile)
            }
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: response) + Data([10]))
        }
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    private func readLine(_ pipe: FileHandle) throws -> Data? {
        var line = Data()
        while line.last != 10 {
            // The child waits for an answer before writing the next record.
            let chunk = pipe.availableData
            if chunk.isEmpty {
                guard line.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                return nil
            }
            guard line.count + chunk.count <= 1_000_000 else { throw CocoaError(.fileReadTooLarge) }
            line.append(chunk)
        }
        return line
    }
}

@MainActor
private final class ReleaseWorkflowDesktop {
    private let scenario: String
    private let correction: String
    private let mail: SyntheticMail?
    private let authority: LiveExecutionAuthority
    private let executor: DesktopActionExecutor
    private let grant: ExecutionBroker.Grant
    private let transport: RecordingEventTransport
    private var canvasBroker: ExecutionBroker?
    private var folder: URL?
    private var reads = 0, approvals = 0, drags = 0, wrongMailboxWrites = 0
    private var covered = false, current = true, shifted = false
    private var stopBoundary: Int?
    private let roundPen: Bool
    private let bounds = CGRect(x: -450, y: 50, width: 300, height: 250)

    convenience init(_ previous: ReleaseWorkflowDesktop) throws {
        try self.init(["id": "corrected-after-release"], previous: previous)
    }

    init(_ spec: [String: String], previous: ReleaseWorkflowDesktop? = nil) throws {
        scenario = try #require(spec["id"])
        correction = spec["correction"] ?? ""
        roundPen = previous?.roundPen ?? (scenario == "history-fallback-round")
        transport = previous?.transport ?? RecordingEventTransport(initialCursor: CGPoint(x: -410, y: 100))
        if spec["workflow"] == "C" {
            let fixture = try SyntheticMail()
            mail = fixture
            authority = fixture.authority
            executor = fixture.executor
            grant = fixture.grant
            _ = executor.bindObservationScope(.init(pid: 42, bundle: "com.apple.mail", windowID: 2,
                bounds: fixture.frame, display: nil))
            return
        }
        mail = nil
        let path = previous?.folder ?? FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        if let previous {
            previous.canvasBroker?.finish(previous.grant, stopped: true)
        }
        // Canopy keeps one broker for the lifetime of the app. A fresh Brain
        // connection changes its grant, while the native writer lock stays held.
        let broker = try previous?.canvasBroker ?? ExecutionBroker(directory: path)
        canvasBroker = broker
        guard case .accepted(let grant) = try broker.admit(caller: "fixture", request: scenario, body: scenario) else {
            throw ExecutionBroker.Failure.unavailable
        }
        folder = path
        previous?.folder = nil
        self.grant = grant
        authority = LiveExecutionAuthority(mode: .drive)
        try #require(authority.admit { { true } })
        executor = DesktopActionExecutor(ownerToken: "token", authority: authority)
        executor.isolatedBroker = broker
        executor.generalActions = true
        executor.generalConsent = { true }
        executor.actionPace = .quick
        executor.confirmAction = { [unowned self] _, valid in
            guard valid() else { return false }
            approvals += 1
            if scenario == "stop-at-approval" { authority.revoke() }
            if scenario == "covered-window" { covered = true }
            if scenario == "moved-window" { current = false }
            return true
        }
        let bundle = "com.apple.freeform"
        let display = WindowDisplay(cocoaBounds: CGRect(x: -500, y: 0, width: 500, height: 400),
            visible: CGRect(x: -500, y: 0, width: 500, height: 400), primaryTop: 400, id: 101, scale: 2)
        let geometry = DisplayGeometry(id: 101, widthPt: 500, heightPt: 400, scale: 2, originX: -500)
        let scope = WindowCaptureScope(pid: 100, bundle: bundle, windowID: 51, bounds: bounds, display: geometry)
        let generation = executor.bindObservationScope(scope, mediaRequirement: .imageRequired)
        let frame = CapturedObservationFrame(seq: 1, jpeg: Data([1]), captureGeneration: generation,
            scope: scope, imageSizePx: CGSize(width: 600, height: 500))
        let identity = InputTargetIdentity(bundleID: bundle, pid: 100, windowID: 51, windowBounds: bounds,
            documentPath: "/fixture/Release Canvas", requireDocumentIdentity: true,
            displayID: 101, captureGeneration: generation)
        let source = ManipulationBoundary.Window(identity: identity, title: "Release Canvas",
            current: { [unowned self] in current }, hit: { [unowned self] _ in
                covered ? nil : .init(canvas: bounds.insetBy(dx: 10, dy: 10))
            }, containsLabel: { _ in nil }, focus: { false })
        transport.onPost = { [unowned self] event, count in
            guard case .mouseDragged = event else { return }
            drags += 1
            guard drags == 1 else { return }
            if ["stop-mid-stroke", "stop-then-correct", "history-release", "history-fallback", "history-fallback-round", "history-no-click"].contains(scenario) {
                stopBoundary = count
                authority.revoke()
            } else if let plan = authority.strokePlan, let edit = StrokeRevisionParser.parse(correction) {
                if scenario != "typed-endpoint" {
                    plan.beginSpeech(1)
                    guard plan.consumeSpeech(1) else { return }
                }
                shifted = plan.apply(edit) == .applied
            }
        }
        executor.isolatedManipulation = ManipulationBoundary(source: source,
            image: .init(binding: VisualFrameBinding(frame, layoutRevision: 3), preview: frame,
                current: { true }, matchingTimestamp: { Date().timeIntervalSince1970 }, refresh: { true },
                captureCanvas: { [unowned self] _ in
                    reads += 1
                    if reads == 1 {
                        if scenario == "stop-before-write" { authority.revoke() }
                        if scenario == "document-changed" { current = false }
                    }
                    if scenario == "stop-at-readback", reads > 1 { authority.revoke() }
                    return pixels()
                }, cachedCanvas: { [unowned self] _, _ in (CanvasVerificationTests.frame(), pixels()) }),
            displays: { [display] }, windowAt: { _, _ in source }, windowOn: { _, _ in source },
            driver: LiveCGEventDriver(transport: transport, stepSleepMs: 0, approachTarget: false),
            opener: SafeTargetOpener(transport: RecordingOpenTargetTransport(),
                fileSystem: InMemoryFolderValidationFileSystem(directories: []), homeDirectory: "/fixture"),
            canPost: { true })
        if scenario == "stale-reference" { _ = executor.bindObservationScope(scope, mediaRequirement: .imageRequired) }
    }

    func acknowledgeNativeCanvasReceipt(allowAlreadyClear: Bool = false) throws -> Bool {
        guard let broker = canvasBroker else { return false }
        broker.finish(grant, stopped: true)
        guard let review = broker.beginUnresolvedIntentReview() else {
            return allowAlreadyClear && !broker.hasBlockingReceipts
        }
        try broker.acknowledgeUnresolvedIntent(review, manuallyInspected: true)
        return true
    }

    func acknowledgeStoppedCanvas(command: String) throws -> Bool {
        guard let broker = canvasBroker, let stopped = broker.stoppedWrite(grant) else { return false }
        broker.finish(grant, stopped: true)
        try broker.acknowledgeStoppedWrite(stopped, command: command)
        return !broker.hasBlockingReceipts
    }

    deinit { if let folder { try? FileManager.default.removeItem(at: folder) } }

    private var strokes: [[CGPoint]] {
        var strokes: [[CGPoint]] = []
        for event in transport.events {
            switch event {
            case .mouseDown("left", let point, _, _): strokes.append([point])
            case .mouseDragged("left", let point, _):
                if !strokes.isEmpty { strokes[strokes.count - 1].append(point) }
            default: break
            }
        }
        return strokes
    }

    private func pixel(_ point: CGPoint) -> [Double] {
        [Double((point.x - bounds.minX) * 2), Double((point.y - bounds.minY) * 2)]
    }

    /// Rasterize posted input only, leaving any gap between two strokes unmarked.
    private func pixels() -> CanvasPixels {
        var bytes = Data(repeating: 255, count: 600 * 500 * 4)
        let round = roundPen
        for stroke in strokes {
            for (a, b) in zip(stroke, stroke.dropFirst()) {
                let distance = max(1, Int(ceil(hypot(b.x - a.x, b.y - a.y) * (round ? 4 : 2))))
                for i in 0...distance {
                    let t = CGFloat(i) / CGFloat(distance)
                    let coordinates = pixel(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
                    if !round {
                        let x = Int(coordinates[0].rounded()), y = Int(coordinates[1].rounded())
                        if (0..<600).contains(x), (0..<500).contains(y) { bytes[(y * 600 + x) * 4] = 0 }
                        continue
                    }
                    // Model a continuous pen stroke with round caps independently
                    // of the original one-pixel release fixture.
                    let radius = 1.5
                    let px = coordinates[0], py = coordinates[1]
                    for y in Int(floor(py - radius))...Int(ceil(py + radius)) where (0..<500).contains(y) {
                        for x in Int(floor(px - radius))...Int(ceil(px + radius)) where (0..<600).contains(x) {
                            if hypot(Double(x) - px, Double(y) - py) <= radius {
                                bytes[(y * 600 + x) * 4] = 0
                            }
                        }
                    }
                }
            }
        }
        return CanvasPixels(width: 600, height: 500, bytes: bytes)
    }

    func run(_ action: DesktopAction, session: String) async -> [String: Any] {
        if let mail, let operation = action.args.operation {
            configureMail(mail, operation: operation)
        }
        let pathCount = strokes.count
        let before = scenario == "corrected-after-release" ? pixels() : nil
        let result = await executor.execute(action, sessionID: session, mode: .drive, grant: grant)
        let downs = transport.events.count { if case .mouseDown = $0 { true } else { false } }
        let ups = transport.events.count { if case .mouseUp = $0 { true } else { false } }
        let late = stopBoundary.map { transport.events.dropFirst($0).count { if case .mouseUp = $0 { false } else { true } } }
        var receipt: [String: Any] = [
            "result": result.wire(id: action.id),
            "approvals": mail?.questions.count ?? approvals, "archived": mail?.archived ?? [],
            "selected": mail?.selected ?? [], "writes": mail?.writes.count ?? downs,
            "inbox": mail?.inboxes["Work"] ?? [], "other_inbox": mail?.inboxes["Personal"] ?? [],
            "wrong_mailbox_writes": wrongMailboxWrites,
            "archive_presses": mail?.writes.count { if case .press(40) = $0 { true } else { false } } ?? 0,
            "strokes": downs, "released": downs == ups, "late": late ?? 0,
            "wrong_canvas_writes": downs > 0 && ["moved-window", "covered-window", "document-changed", "stale-reference"].contains(scenario) ? downs : 0,
            "paths": strokes.map { $0.map(pixel) }, "revised": shifted,
        ]
        if let before, let path = strokes.dropFirst(pathCount).first, path.count == 2 {
            let after = pixels()
            let verifier = CanvasVerification(window: bounds, canvas: bounds.insetBy(dx: 10, dy: 10),
                 operation: .dragDraw(points: path), paths: [path])
            if let proof = verifier.compare(before, after) {
                receipt["pixel_diagnostic"] = [
                    "coverage_percent": proof.percent, "verified": proof.verified,
                    "start": endpointDiagnostic(path.map(pixel), before: before, after: after),
                    "end": endpointDiagnostic(path.reversed().map(pixel), before: before, after: after),
                ] as [String: Any]
            }
        }
        return receipt
    }

    // Explain the production result for the fixture's straight, black-on-white
    // stroke. Coverage and the verdict above come from the production verifier.
    private func endpointDiagnostic(_ path: [[Double]], before: CanvasPixels, after: CanvasPixels) -> String {
        let a = path[0], b = path[1]
        let length = hypot(b[0] - a[0], b[1] - a[1])
        let ux = (b[0] - a[0]) / length, uy = (b[1] - a[1]) / length
        let flank = 8.0 // The fixture is 2x, and the verifier uses four points.
        func ink(_ image: CanvasPixels, _ x: Double, _ y: Double) -> Bool {
            image.bytes[(Int(y) * image.width + Int(x)) * 4] == 0
        }
        let x = a[0], y = a[1]
        let near = [(x, y), (x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)]
        if near.contains(where: { ink(before, $0.0, $0.1) != ink(after, $0.0, $0.1) }) {
            return "new ink at endpoint"
        }
        let distances = (1...32).map { Double($0) / 2 }
        func sample(_ image: CanvasPixels, _ distance: Double, _ normal: Double = 0) -> Bool {
            ink(image, x + ux * distance - uy * normal, y + uy * distance + ux * normal)
        }
        if distances.contains(where: { d in
            [-flank, flank].contains { sample(before, d, $0) != sample(after, d, $0) }
        }) { return "join flanks changed" }
        guard [-flank, flank].allSatisfy({ !sample(before, 2 * flank, $0) }),
              !sample(before, 2 * flank), sample(after, 2 * flank) else {
            return "join flanks or background sample"
        }
        guard ink(before, x, y), ink(after, x, y) else { return "join continuity at tip" }
        var joined = false
        for d in distances {
            let old = sample(before, d), new = sample(after, d)
            if !old, new {
                if sample(before, d, -flank), sample(before, d, flank) { return "join flanks occupied at new ink" }
                if !joined && d > flank { return "join distance threshold" }
                joined = true
            } else if joined || !old || !new {
                return "join continuity at \(d) px"
            }
        }
        return joined ? "continuous join" : "no new join ink"
    }

    private func configureMail(_ fixture: SyntheticMail, operation: String) {
        fixture.onReview = { [unowned self] _ in
            if scenario == "stop-at-review", operation == "search" { authority.revoke() }
            if ["stop-at-archive-approval", "count-changed-after-approval"].contains(scenario), operation == "archive" {
                // The hold receives a change to the approved keep count before any archive input.
                authority.revoke()
            }
            return true
        }
        fixture.onHold = { [unowned self, unowned fixture] in
            guard operation == "archive" else { return }
            switch scenario {
            case "stop-before-write": authority.revoke()
            case "stale-reference": fixture.watch.note(.layout, sourcePID: 42)
            case "covered-window": fixture.covered = true
            case "moved-window": fixture.frame.origin.x += 20
            case "selection-changed": fixture.selected = [8, 9, 1]
            case "document-changed": fixture.account = "Personal"
            case "mailbox-switched-during-hold": fixture.mailbox = "Inbox Plus"
            case "match-count-changed-after-approval": fixture.headers[9] = "Failed PR #9"
            default: break
            }
        }
        fixture.onWrite = { [unowned self, unowned fixture] in
            if operation == "archive", fixture.account != "Work" || fixture.mailbox != "Inbox" {
                wrongMailboxWrites += 1
            }
            if scenario == "stop-at-selection", operation == "prepare" { authority.revoke() }
            if scenario == "stop-at-readback", operation == "archive" { authority.revoke() }
        }
    }
}
