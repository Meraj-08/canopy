import Foundation
import Testing
@testable import CanopyBrainClient

#if DEBUG
/// Real authenticated transport and edit lease. No AX, application or input driver.
@Suite(.serialized)
struct DocumentBlanknessLoopbackTests {
    private static let python = ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"]
    private let app = "com.apple.TextEdit"

    @Test(.enabled(if: python != nil, "Requires the brain test environment"),
          arguments: ["valid", "hi", "hinglish", "wrong", "changed", "replay", "expired", "late", "moved", "resized"])
    func reviewedRefusal(_ scenario: String) async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let scratch = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let token = BrainProcessManager.generateOwnerToken()
        let server = Process()
        // A regular file keeps both startup and diagnostics independent of pipe EOF.
        let log = scratch.appending(path: "server.log")
        try Data().write(to: log)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        server.standardOutput = output
        server.currentDirectoryURL = scratch
        server.environment = ["HOME": scratch.path, "CANOPY_OWNER_TOKEN": token,
                              "PYTHONPATH": root.appending(path: "brain/src").path]
        server.executableURL = URL(fileURLWithPath: try #require(Self.python))
        server.arguments = ["-B", "-s", root.appending(path: "brain/tests/document_blankness_loopback.py").path, scenario]
        // Capture even an exit that happens before the client resumes on another thread.
        let (exits, signal) = AsyncStream<Int32>.makeStream()
        server.terminationHandler = { process in
            signal.yield(process.terminationStatus)
            signal.finish()
        }
        func exitStatus() async -> Int32? {
            let timeout = Task {
                try await Task.sleep(for: .seconds(10))
                signal.finish()
            }
            defer { timeout.cancel() }
            var iterator = exits.makeAsyncIterator()
            return await iterator.next()
        }

        try server.run()
        defer { if server.isRunning { server.terminate() } }
        do {
            let deadline = ContinuousClock.now + .seconds(15)
            var line = try String(contentsOf: log, encoding: .utf8)
            while !line.contains("\n"), server.isRunning, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
                line = try String(contentsOf: log, encoding: .utf8)
            }
            let port = try #require(UInt16(line.trimmingCharacters(in: .whitespacesAndNewlines)))
            try await connect(port: port, token: token, scenario: scenario)
        } catch {
            if server.isRunning { server.terminate() }
            _ = await exitStatus()
            throw error
        }
        let status = await exitStatus()
        let trace = try String(contentsOf: log, encoding: .utf8)
        #expect(status == 0, "Missing or unsuccessful server exit: \(trace)")
    }

    private func connect(port: UInt16, token: String, scenario: String) async throws {
        let url = try #require(URL(string: "ws://127.0.0.1:\(port)/v1/session"))
        let gate = LiveExecutionAuthority(mode: .drive)
        let admitted = gate.admit(startMonitor: { { true } })
        try #require(admitted)
        let client = BrainConnection(url: url, ownerToken: token, authority: gate)
        try await client.connect(mode: .drive, driveConsent: true, reportTaskStarts: true,
                                 localOnly: true, integrationMode: .canopyUsesPlanner)
        try await exercise(client, gate, token, scenario)
        #expect(gate.lastWriteTimestamp == nil)
        await client.stopAndDisconnect(preservingTask: true)
    }

    private func exercise(_ client: BrainConnection, _ gate: LiveExecutionAuthority,
                          _ token: String, _ scenario: String) async throws {
        let revision = try #require(gate.activeRevision)
        let session = await client.sessionID
        let sid = try #require(session)
        let task = UUID()
        let scope = UUID()
        let prior = WindowCaptureScope(pid: 101, bundle: app, windowID: 43,
                                       bounds: CGRect(x: 0, y: 0, width: 500, height: 400))
        func observation(_ ref: Int) -> DesktopObservation {
            let field = AXElementSnapshot(ref: ref, role: "AXTextArea", label: "Draft",
                                          frame: [0, 0, 800, 500], focused: true)
            return DesktopObservation(bundleID: app, elements: [field], scopeID: ref == 1 ? UUID() : scope)
        }
        let identity = AXEditorIdentity(pid: 101, scope: scope, window: 43, field: 9, focus: 9,
                                        selection: NSRange(location: 0, length: 0), text: "")
        var origin: DocumentBlankness.Origin?
        var lease: AXEditLease<Int>?
        var permits = LocalPermitGuard()
        var binding = CaptureGrantBinding(captureGeneration: 6, windowID: 43)
        let events = await client.eventStream()
        try await client.sendAXElements([], activeApp: "com.apple.finder")
        let (goal, literal) = switch scenario {
        case "hi": ("TextEdit खोलो, नया खाली दस्तावेज़ बनाओ, फिर लिखो \"अंबर की छत\"।", "अंबर की छत")
        case "hinglish": ("TextEdit kholo, create a new blank document, phir likho \"Canopy ka test\".", "Canopy ka test")
        default: ("Open TextEdit, create a new blank document, and type Canopy test.", "Canopy test")
        }
        var reviews = Set<String>()
        try await client.sendTextRequest(goal)
        var delayed: (DesktopObservation, String)?
        let fresh = CaptureGrantBinding(captureGeneration: 7, windowID: 43)
        func refuse(_ scan: DesktopObservation, _ command: String) async throws {
            try await client.sendAXElements(scan.elements, activeApp: app, after: command,
                                            binding: fresh, observation: scan)
            try await client.sendActionResult(id: command, result: .pictureChanged)
        }
        var errors = 0
        for await event in events {
            switch event.lifecycleEvent {
            case .execute(let action) where action.kind == "open" || action.kind == "new_document":
                let created = action.kind == "new_document"
                if created {
                    origin = .init(sessionID: sid, localTaskID: task, revision: revision, creationID: action.id,
                                   scopeID: scope, windowID: 43)
                }
                let scan = observation(created ? 2 : 1)
                try await client.sendAXElements(scan.elements, activeApp: app, after: action.id,
                                                binding: .init(captureGeneration: created ? 4 : 3,
                                                               windowID: created ? 43 : 42), observation: scan)
                let evidence = created ? "AX verified a new focused blank unsaved TextEdit document"
                                       : "Frontmost application verified: com.apple.TextEdit"
                try await client.sendActionResult(id: action.id, result: .success(evidence))
            case .review(let review):
                try #require(reviews.insert(review.reviewID).inserted)
                try #require(reviews.count <= 2)
                try #require(review.text.utf8.elementsEqual(literal.utf8))
                let retry = reviews.count == 2
                try #require(review.editorRef == (retry ? 3 : 2))
                if retry { binding = .init(captureGeneration: 9, windowID: 43) }
                let source = try #require(origin)
                let resolved = WindowCaptureScope(pid: 101, bundle: app, windowID: 43,
                    bounds: CGRect(x: scenario == "moved" ? 1 : 0, y: 0,
                                   width: scenario == "resized" ? 501 : 500, height: 400))
                var candidate = AXEditLease(review: review, identity: identity, expires: .now + .seconds(10))
                let same = source.matchesReview(prior: prior, resolved: resolved, scope: scope,
                                                task: task, revision: revision)
                let changed = retry && scenario == "changed"
                let current = changed ? AXEditorIdentity(pid: 101, scope: scope, window: 43, field: 9, focus: 9,
                    selection: identity.selection, text: "Already edited") : identity
                let approved = same && candidate.approve(review, current: current)
                #expect(approved == (scenario != "moved" && scenario != "resized" && !changed))
                if approved { lease = candidate }
                try await client.replyToReview(review, approval: approved ? observation(review.editorRef) : nil,
                                               binding: binding, revision: revision, deadline: candidate.expires)
            case .execute(let action):
                let source = try #require(origin)
                let approved = try #require(lease)
                lease = nil
                try #require(action.kind == "type")
                try #require(approved.permits(action, mode: .drive, bundle: app, current: identity))
                #expect(!approved.permits(action, mode: .drive, bundle: app, current: identity, now: approved.expires))
                func authorize() -> Bool {
                    permits.authorize(action, ownerToken: token, sessionID: sid, bundleID: app,
                                      now: Date().timeIntervalSince1970, binding: binding, authority: gate)
                }
                try #require(authorize())
                #expect(!authorize())
                if reviews.count == 2 {
                    let text = try #require(action.args.text)
                    let readback = scenario == "wrong" ? literal + "!" : literal
                    let matches = text.utf8.elementsEqual(readback.utf8)
                    let current = observation(3)
                    try await client.sendAXElements(current.elements, activeApp: app, after: action.id,
                        binding: .init(captureGeneration: 10, windowID: 43), observation: current)
                    try await client.sendActionResult(id: action.id, result: matches
                        ? .success("AX selection replacement matched") : .failure("Readback changed"))
                    continue
                }
                let before = DocumentBlankness.Scan(origin: source, binding: UUID(), generation: 6, fieldRef: 2)
                let after = DocumentBlankness.Scan(origin: source, binding: UUID(), generation: 7, fieldRef: 3)
                let refusal = try #require(DocumentBlankness.Refusal(before: before, taskID: approved.review.taskID,
                    commandID: action.id, expires: approved.expires, result: .pictureChanged))
                let current = observation(3)
                let editor = try #require(current.focusedEditor)
                let evidence = refusal.checked(in: after) {
                    NewDocumentPolicy.blankEditor(role: editor.role, enabled: editor.enabled, sensitive: editor.secure,
                                                  writable: true, text: "", selection: identity.selection)
                }
                let scan = current.withSyntheticBlankness(try #require(evidence)).selecting([])
                if scenario == "late" {
                    try await client.sendActionResult(id: action.id, result: .pictureChanged)
                } else {
                    try await refuse(scan, action.id)
                }
                if scenario == "replay" || scenario == "late" { delayed = (scan, action.id) }
            case .taskUpdated(let status, _):
                // Without a fresh scan recovery returns the original action failure.
                let expected = switch scenario {
                case "moved", "resized", "changed": "declined"
                case "late", "wrong": "failed"
                case "expired": "blocked"
                default: "completed"
                }
                #expect(status == expected)
                guard let (scan, command) = delayed else { return }
                if scenario == "late" {
                    try await client.sendAXElements(scan.elements, activeApp: app, after: command,
                                                    binding: fresh, observation: scan)
                } else {
                    try await refuse(scan, command)
                }
            case .error(let reason):
                try #require(delayed != nil, "\(reason)")
                errors += 1
                if errors == (scenario == "late" ? 1 : 2) { return }
            default: break
            }
        }
        Issue.record("Connection closed before settlement")
    }
}
#endif
