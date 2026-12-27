import AppKit
import Foundation
import Testing
@testable import CanopyBrainClient

/// Real transport and instant command routing. The only receiver is a private,
/// windowless AppKit control. Never instantiate a desktop executor in this test.
@MainActor
struct AssistantDispatchTests {
    nonisolated private static let python = ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"]

    @Test func teachingFencesAllWritesAndPreservesDoubleEscape() {
        let gate = LiveExecutionAuthority(mode: .drive)
        let detector = HumanTakeoverDetector(revoking: gate)
        detector.arm()
        let admitted = gate.admit(startMonitor: { { true } })
        #expect(admitted)
        gate.setLessonWaiting(true, detector: detector)
        #expect(detector.observeMouseClick(at: .zero) == nil)
        #expect(!gate.commitWrite())
        #expect(gate.isActive)
        #expect(detector.observeKeyDown(keyCode: 53, nowMs: 2000) == nil)
        #expect(detector.observeKeyDown(keyCode: 53, nowMs: 2100)?.kind == .doubleEscape)
        gate.setLessonWaiting(false, detector: detector)
        #expect(!gate.isActive)
        #expect(!gate.commitWrite())
    }

    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"))
    func continuityRechecksAuthorityAfterWindowValidation() async throws {
        try await withBrain(localOnly: true) { url, token in
            let gate = LiveExecutionAuthority(mode: .guide)
            try #require(gate.admit(detector: nil))
            let revision = try #require(gate.activeRevision)
            let client = BrainConnection(url: url, ownerToken: token, authority: gate)
            try await client.connect(mode: .guide, localOnly: true, integrationMode: .canopyUsesPlanner)
            do {
                let replyID = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
                try await client.sendLocalFollowUp("Where is Search?", revision: revision, replyID: replyID) {
                    gate.revoke()
                    return true
                }
                Issue.record("The follow-up survived Stop")
            } catch is CancellationError {
                #expect(!gate.isActive)
            }
            await client.stopAndDisconnect()
        }
    }

    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"))
    func previewAndSignedLocalDispatch() async throws {
        try await withBrain(localOnly: true, exercise: exerciseDesktop)
    }

    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"))
    func writtenHintHandshakeStopsBeforeProvider() async throws {
        try await withBrain(localOnly: false) { url, token in
            let client = BrainConnection(url: url, ownerToken: token)
            var checks = 0
            do {
                _ = try await client.googleWrittenHint(question: "Where is Export?", cap: 0.10) {
                    // Revoke at the first check after the exact authenticated capability echo.
                    checks += 1
                    return checks == 1
                }
                Issue.record("Hint continued after consent was withdrawn")
            } catch is CancellationError {
                #expect(checks == 2)
            }
        }
    }

    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"))
    func unsharedControlsStayOutOfEveryProviderRequest() async throws {
        try await checkProviderRequests(allowOnline: true)
    }

    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"))
    func missingPrivacyChoiceSendsNoProviderRequests() async throws {
        try await checkProviderRequests(allowOnline: false)
    }

    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"))
    func sharedNamesReachOnlyTheChosenCompany() async throws {
        try await checkProviderRequests(allowOnline: true, sharingWith: .openai)
        try await checkProviderRequests(allowOnline: true, sharingWith: .google)
        try await checkProviderRequests(allowOnline: true, sharingWith: .anthropic)
    }

    /// Text is on and pictures are off. The window changes between the check and sending.
    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"),
          arguments: [nil] + WindowProblem.allCases.map(Optional.some))
    func textOnlyRequestsNeedACheckedWindow(_ problem: WindowProblem?) async throws {
        let capture = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try Data().write(to: capture)
        defer { try? FileManager.default.removeItem(at: capture) }
        try await withBrain(localOnly: false, capture: capture) { url, token in
            let client = BrainConnection(url: url, ownerToken: token)
            try await client.connect(reportTaskStarts: true, localOnly: false,
                                     expectedProviders: ["openai:gpt-6.2-sol", "gemini:gemini-3.5-flash-lite"])
            let events = await client.eventStream()
            var sharing = SharingChoices()
            sharing.set(.text, .openai, true)
            let controls = [AXElementSnapshot(ref: 1, role: "AXButton", label: "PublicButton", frame: [0, 0, 10, 10]),
                            AXElementSnapshot(ref: 2, role: "AXLink", label: "WithheldName", frame: [0, 0, 10, 10])]
            let window = SuppliedWindow()
            let stream = window.stream()
            let verified = try #require(await stream.verifyForText())
            problem?.happen(to: window)
            // The same decision and messages as observeTarget.
            let allowed = stream.allowsText(of: controls, from: window.target, scope: window.scope, verified: verified)
            #expect(allowed == (problem == nil))
            if allowed {
                try await client.sendAXElements(controls, activeApp: "com.example.app",
                                                screenAuthorized: true, sharing: sharing)
            } else {
                try await client.sendObservationHeld(generation: 1, reason: .windowAmbiguousOrMissing,
                                                     scopeBundle: "com.example.app")
            }
            // Observe stops the task after a refusal. Asking anyway must not reveal the name either.
            try await client.sendTextRequest("Describe the current layout")
            for await event in events {
                if case .taskUpdated = event.lifecycleEvent { break }
            }
            await client.stopAndDisconnect()
            let sent = try String(contentsOf: capture, encoding: .utf8)
            #expect(sent.contains("WithheldName") == (problem == nil))
        }
    }

    private func checkProviderRequests(allowOnline: Bool, sharingWith company: SharingCompany? = nil) async throws {
        let capture = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try Data().write(to: capture)
        defer { try? FileManager.default.removeItem(at: capture) }
        let providers = ["openai:gpt-6.2-sol", "gemini:gemini-3.5-flash-lite"]
        try await withBrain(localOnly: false, capture: capture) { url, token in
            let client = BrainConnection(url: url, ownerToken: token)
            if allowOnline {
                try await client.connect(reportTaskStarts: true, localOnly: false, expectedProviders: providers)
            } else {
                try await client.connect(reportTaskStarts: true, expectedProviders: providers)
            }
            let events = await client.eventStream()
            var sharing = SharingChoices()
            if let company { sharing.set(.text, company, true) }
            let controls = ["AXButton", "AXLink", "AXTab", "AXMenuItem", "AXCheckBox"].enumerated().map {
                AXElementSnapshot(ref: $0.offset + 1, role: $0.element,
                                  label: $0.offset == 0 ? "PublicButton" : "WithheldName", frame: [0, 0, 10, 10])
            }
            try await client.sendAXElements(controls, activeApp: "com.example.app",
                                            screenAuthorized: company != nil, sharing: sharing)
            try await client.sendTextRequest("Describe the current layout")
            for await event in events {
                if case .taskUpdated = event.lifecycleEvent { break }
            }
            let marker = AXElementSnapshot(ref: 1, role: "CanopyPrivateWindow", label: "",
                                           frame: [0, 0, 0, 0], enabled: false, secure: true)
            try await client.sendAXElements([marker], activeApp: "com.example.app", screenAuthorized: true)
            try await client.sendTextRequest("Describe the current layout")
            var withheld = false
            for await event in events {
                if case .taskUpdated(let status, let summary) = event.lifecycleEvent {
                    withheld = status == "blocked" && summary.contains("may contain a code or secret")
                    break
                }
            }
            #expect(withheld)
            await client.stopAndDisconnect()
            let bodies = try String(contentsOf: capture, encoding: .utf8).split(separator: "\n")
            guard allowOnline else {
                #expect(bodies.isEmpty)
                return
            }
            #expect(bodies.count == 2)
            for (body, recipient) in zip(bodies, [SharingCompany.openai, .google]) {
                #expect(body.contains("PublicButton"))
                #expect(body.contains("WithheldName") == (recipient == company))
            }
        }
    }

    private func withBrain(localOnly: Bool, capture: URL? = nil, exercise: @MainActor (URL, String) async throws -> Void) async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let scratch = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let token = BrainProcessManager.generateOwnerToken()
        let server = Process()
        server.executableURL = URL(fileURLWithPath: try #require(Self.python))
        server.currentDirectoryURL = scratch
        server.environment = ["HOME": scratch.path, "CANOPY_OWNER_TOKEN": token,
                              "PYTHONPATH": root.appending(path: "brain/src").path]
        if let capture {
            server.environment?["CAPTURE"] = capture.path
            server.environment?["GEMINI_API_KEY"] = "fixture"
        }
        server.arguments = ["-B", "-s", "-c", """
        import asyncio, os, pathlib, signal, websockets
        signal.alarm(60)
        from canopy_brain.server import CanopyBrainServer

        async def serve():
            brain = CanopyBrainServer(owner_token=os.environ["CANOPY_OWNER_TOKEN"],
                                      local_only=\(localOnly ? "True" : "False"))
            if "CAPTURE" in os.environ:
                import httpx
                from canopy_brain.providers import parse_provider_spec
                def record(request):
                    with open(os.environ["CAPTURE"], "ab") as output:
                        output.write(request.content + bytes([10]))
                    return httpx.Response(503)
                transport = httpx.MockTransport(record)
                create = brain._create
                def offline(*args, **kwargs):
                    session, reply = create(*args, **kwargs)
                    for adapter in session.router.adapters:
                        adapter.transport = transport
                    return session, reply
                brain._create = offline
                brain.providers = [parse_provider_spec(p) for p in ("openai:gpt-6.2-sol", "gemini:gemini-3.5-flash-lite")]
            async with websockets.serve(brain.handle_connection, "127.0.0.1", 0) as listener:
                pathlib.Path("bound").write_text(str(listener.sockets[0].getsockname()[1]))
                os.replace("bound", "port")
                await asyncio.Future()

        asyncio.run(serve())
        """]
        try server.run()
        defer {
            if server.isRunning { server.terminate() }
            server.waitUntilExit()
        }

        let portFile = scratch.appending(path: "port")
        for _ in 0..<600 {
            if !server.isRunning || FileManager.default.fileExists(atPath: portFile.path) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let rawPort = try String(contentsOf: portFile, encoding: .utf8)
        let port = try #require(UInt16(rawPort))
        let url = try #require(URL(string: "ws://127.0.0.1:\(port)/v1/session"))
        try await exercise(url, token)
    }

    private func exerciseDesktop(url: URL, token: String) async throws {
        try await lessonRoundTrip(url: url, token: token, resume: false)
        try await lessonRoundTrip(url: url, token: token, resume: true)
        for scenario in Scenario.allCases {
            let gate = LiveExecutionAuthority(mode: scenario == .preview ? .dryRun : .background)
            try #require(gate.admit(detector: nil))
            let client = BrainConnection(url: url, ownerToken: token, authority: gate)
            do {
                try await exercise(scenario, client: client, gate: gate, token: token)
            } catch {
                await client.stopAndDisconnect()
                throw error
            }
            await client.stopAndDisconnect()
            #expect(!gate.isActive)
        }
    }

    /// Authenticated production socket and permit verification, with AX data
    /// supplied by the fixture. No detector, executor or desktop input.
    private func lessonRoundTrip(url: URL, token: String, resume: Bool) async throws {
        let target = "com.adobe.Photoshop"
        let scope = UUID()
        let gate = LiveExecutionAuthority(mode: .drive)
        let admitted = gate.admit(startMonitor: { { true } })
        try #require(admitted)
        let client = BrainConnection(url: url, ownerToken: token, authority: gate)
        try await client.connect(mode: .drive, driveConsent: true, reportTaskStarts: true,
                                 refreshVoice: true, lessons: true, localOnly: true)
        let session = try #require(await client.sessionID)
        let events = await client.eventStream()
        var step = resume ? LessonStep.removeBackground : .quickActions
        var generation: UInt64 = 0
        func snapshot() -> DesktopObservation {
            let item = AXElementSnapshot(ref: 1, role: step == .completed ? "AXStaticText" : "AXButton",
                                         label: step.label, frame: [20, 30, 100, 40], enabled: step != .completed)
            return DesktopObservation(bundleID: target, elements: [item], scopeID: scope)
        }
        func binding() -> CaptureGrantBinding {
            .init(captureGeneration: generation, windowID: 5, displayID: 2, displayScale: 2)
        }
        func evidence() -> LessonEvidence { .init(documentID: "doc", statusVerified: step == .completed) }
        var approved: DesktopAction?
        var permits = LocalPermitGuard()
        var lessonID: UUID?
        var revalidated = false
        if resume { try await client.resumeLesson() }
        else { try await client.sendTextRequest("Pip, teach me how to remove the background in Photoshop.") }
        for await event in events {
            switch event {
            case .lesson(.started(let start)):
                if let lessonID { try #require(start.lesson_id == lessonID) }
                else { try #require(start.origin == (resume ? "resume" : "typed")) }
                lessonID = start.lesson_id
            case .lesson(.query(let query)):
                generation += 1
                revalidated = query.revalidate
                try await client.replyToVoiceQuery(query.request_id, observation: snapshot(),
                                                    binding: binding(), lesson: evidence())
            case .lesson(.updated(let task)):
                try #require(task.lesson_id == lessonID && task.step == step)
                if task.status == "completed" {
                    #expect(step == .completed && generation == (resume ? 4 : 5))
                    await client.stopAndDisconnect()
                    return
                }
                try #require(task.status == "waiting_user")
                if step == .quickActions {
                    step = .removeBackground
                    try await client.checkLesson(task.lesson_id)
                } else if resume {
                    try await client.handoffLesson(task.lesson_id)
                } else {
                    try await client.sendTextRequest("Actually, you do it.")
                }
            case .lesson(.approval(let review)):
                try #require(review.lesson_id == lessonID && review.label == step.label && approved == nil)
                approved = review.command
                try await client.replyToLessonReview(review.review_id, approved: true)
            case .execute(let action):
                try #require(revalidated && approved?.id == action.id && approved?.args == action.args)
                let fresh = binding()
                func admit() -> Bool {
                    permits.authorize(action, ownerToken: token, sessionID: session, bundleID: target,
                                      now: Date().timeIntervalSince1970, binding: fresh, authority: gate)
                }
                gate.setLessonWaiting(true, detector: nil)
                #expect(!admit())
                #expect(!gate.commitWrite())
                gate.setLessonWaiting(false, detector: nil)
                try #require(admit())
                #expect(!admit())
                step = .completed
                generation += 1
                let result = snapshot()
                try await client.sendAXElements(result.elements, activeApp: target, after: action.id,
                                                binding: binding(), observation: result, lesson: evidence())
                try await client.sendActionResult(id: action.id, result: .success("Photoshop status"))
            case .sessionCreated, .budgetUpdate, .statusUpdate: continue
            default:
                Issue.record("Unexpected lesson event: \(event)")
                await client.stopAndDisconnect()
                return
            }
        }
        Issue.record("Lesson connection closed before readback")
    }

    private enum Scenario: String, CaseIterable {
        case preview, completed, visual, unverified, approved, declined
    }

    private func exercise(_ scenario: Scenario, client: BrainConnection,
                          gate: LiveExecutionAuthority, token: String) async throws {
        if scenario == .approved || scenario == .declined {
            try await reviewEdit(approve: scenario == .approved, client: client, gate: gate, token: token)
            return
        }
        let target = "dev.canopy.test.ScrollFixture"
        let binding = CaptureGrantBinding(captureGeneration: 1, windowID: 7, displayID: 2, displayScale: 2,
                                          mediaRequirement: scenario == .visual ? .imageRequired : .axSufficient)
        var writes = 0
        let control = NSScroller(frame: NSRect(x: 0, y: 0, width: 16, height: 400))
        control.doubleValue = 0
        func snapshot() -> AXElementSnapshot {
            AXElementSnapshot(ref: 1, role: "AXScrollBar", label: "Vertical",
                              frame: [0, 0, 16, 400], value: String(control.doubleValue))
        }
        var permits = LocalPermitGuard()
        var started = false
        try await client.connect(mode: gate.mode, reportTaskStarts: true, localOnly: true)
        let session = try #require(await client.sessionID)
        let events = await client.eventStream()
        if scenario == .visual {
            let scope = WindowCaptureScope(pid: 42, bundle: target, windowID: 7, bounds: control.frame,
                                            display: .init(id: 2, widthPt: 900, heightPt: 640, scale: 2))
            let cache = WindowFrameCache(scope: scope, generation: 1)
            let now = Date().timeIntervalSince1970
            for seq in 41...42 {
                let context = try #require(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
                                                     bytesPerRow: 16, space: CGColorSpaceCreateDeviceGray(),
                                                     bitmapInfo: CGImageAlphaInfo.none.rawValue))
                context.setFillColor(gray: seq == 41 ? 0 : 1, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
                let image = try #require(context.makeImage())
                let sample = ScreenFramePipeline.lumaSample16x16(image)
                let timestamp = now - Double(42 - seq)
                try #require(cache.admit(timestamp: timestamp, sample: sample, now: now))
                let jpeg = try #require(ScreenFramePipeline.encodeJPEG(image, maxDimension: 16, quality: 0.72))
                cache.publish(.init(seq: UInt32(seq), jpeg: jpeg, captureGeneration: 1,
                                    scope: scope, sample: sample, timestamp: timestamp))
            }
            let frame = try #require(cache.latest(now: now))
            let ax = DesktopObservation(bundleID: target, elements: [snapshot()])
            try await client.sendAXElements(ax.elements, activeApp: target, binding: binding,
                                            screenAuthorized: true, observation: ax)
            try await client.sendScreenFrame(jpeg: frame.jpeg, seq: frame.seq, timestamp: frame.timestamp)
        } else {
            try await client.sendAXElements([snapshot()], activeApp: target, binding: binding)
        }
        try await client.sendTextRequest("scroll down")
        for await event in events {
            switch event.lifecycleEvent {
            case .taskStarted(let mode, let app):
                try #require(!started && mode == gate.mode && app == target)
                started = true
            case .execute(let action):
                try #require(started && gate.mode == .background && control.doubleValue == 0)
                if scenario == .visual { try #require(action.permit?.frameSeq == 42) }
                try #require(action.kind == "scroll" && action.args.dx == 0)
                let dy = try #require(action.args.dy)
                try #require(dy < 0)
                func authorize(_ scope: CaptureGrantBinding) -> Bool {
                    permits.authorize(action, ownerToken: token, sessionID: session,
                        bundleID: target, now: Date().timeIntervalSince1970, binding: scope, authority: gate)
                }
                #expect(!authorize(.init(captureGeneration: 1, windowID: 8)))
                try #require(authorize(binding))
                #expect(!authorize(binding))
                let result = await AXDesktopEffect.scroll(action, authority: gate, current: { true },
                    read: { control.doubleValue }, write: { value in
                        writes += 1
                        control.doubleValue = value
                        return true
                    })
                try #require(result.verified && control.doubleValue > 0)
                gate.verified()
                // An acknowledgment alone must not count as verified progress.
                if scenario == .completed || scenario == .visual {
                    try await client.sendAXElements([snapshot()], activeApp: target, after: action.id)
                }
                try await client.sendActionResult(id: action.id, result: result)
            case .taskUpdated(let status, _):
                #expect(started)
                #expect(status == (scenario == .visual ? "completed" : scenario.rawValue))
                #expect((control.doubleValue > 0) == (gate.mode == .background))
                #expect(writes == (scenario == .preview ? 0 : 1))
                return
            case .sessionCreated, .budgetUpdate, .statusUpdate: continue
            default:
                Issue.record("Unexpected event: \(event)")
                return
            }
        }
        Issue.record("Connection closed before task result")
    }

    private func reviewEdit(approve: Bool, client: BrainConnection,
                            gate: LiveExecutionAuthority, token: String) async throws {
        let app = "com.apple.TextEdit"
        let editor = AXElementSnapshot(ref: 1, role: "AXTextArea", label: "",
                                       frame: [0, 0, 600, 400], focused: true)
        let observation = DesktopObservation(bundleID: app, elements: [editor])
        let binding = CaptureGrantBinding(captureGeneration: 4, windowID: 7)
        var fields = ["", "Decoy"]
        var writes = 0
        func identity() -> AXEditorIdentity<Int> {
            .init(pid: 20, scope: observation.scopeID, window: 7, field: 1,
                  focus: 1, selection: NSRange(location: 0, length: 0), text: fields[0])
        }
        try await client.connect(mode: .background, reportTaskStarts: true, localOnly: true)
        let session = try #require(await client.sessionID)
        let stream = await client.eventStream()
        var events = stream.makeAsyncIterator()
        _ = await events.next() // session.created
        try await client.sendAXElements([editor], activeApp: app, binding: .init(captureGeneration: 1, windowID: 7),
                                        observation: observation)
        try await client.sendTextRequest("type send email")
        guard case .taskStarted(.background, app) = await events.next(),
              case .review(let review) = await events.next() else {
            Issue.record("No review for the focused blank editor")
            return
        }
        var lease = AXEditLease(review: review, identity: identity(), expires: .now + .seconds(30))
        if approve {
            let accepted = lease.approve(review, current: identity())
            try #require(accepted)
        }
        try await client.replyToReview(review, approval: approve ? observation : nil,
                                       binding: approve ? binding : nil)
        if approve {
            guard case .execute(let action) = await events.next() else {
                Issue.record("Approved edit did not dispatch")
                return
            }
            var permits = LocalPermitGuard()
            let authorized = permits.authorize(action, ownerToken: token, sessionID: session,
                                               bundleID: app, now: Date().timeIntervalSince1970,
                                               binding: binding, authority: gate)
            try #require(authorized)
            try #require(action.id == review.command.id && action.args.text == "send email")
            let result = await AXDesktopEffect.apply(action, authority: gate, evidence: "Editor matched",
                current: { identity().field == review.editorRef },
                ready: { lease.permits(action, mode: gate.mode, bundle: app, current: identity()) },
                write: {
                    fields[review.editorRef - 1] = review.text
                    writes += 1
                    return true
                }, readback: { fields[0] == review.text })
            try #require(result.verified)
            gate.verified()
            try await client.sendAXElements([editor], activeApp: app, after: action.id,
                                            binding: .init(captureGeneration: 5, windowID: 7), observation: observation)
            try await client.sendActionResult(id: action.id, result: result)
        }
        guard case .taskUpdated(let status, _) = await events.next()?.lifecycleEvent else {
            Issue.record("Expected the final task result")
            return
        }
        #expect(status == (approve ? "completed" : "declined"))
        #expect(writes == (approve ? 1 : 0))
        #expect(fields == [approve ? "send email" : "", "Decoy"])
    }
}
