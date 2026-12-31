import AppKit
import SwiftUI
import Testing
@testable import Canopy
@testable import CanopyBrainClient

@MainActor
struct JoinedMotionTests {
    private nonisolated static let python = ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"]

    private final class MouseEvent: NSEvent {
        var owner: NSWindow?
        var point = CGPoint.zero
        var kind = NSEvent.EventType.leftMouseDown
        var source: CGEvent?
        override var window: NSWindow? { owner }
        override var locationInWindow: CGPoint { point }
        override var type: NSEvent.EventType { kind }
        override var cgEvent: CGEvent? { source }
        override var clickCount: Int { 1 }
    }

    // Keep AppKit offscreen. Deliver the down/up pair directly to the mounted
    // card's real surface, never to the OS or to an approval callback.
    private func click(_ session: ApprovalSession, placement: MotionPlacement?, panel: NSPanel,
                       detector: HumanTakeoverDetector, cursor: RecordingEventTransport) async throws {
        let area = CGRect(x: -800, y: 0, width: 1200, height: 900)
        let host = NSHostingView(rootView: ApprovalPanel.view(session: session, motion: placement, area: area))
        let size = host.fittingSize
        host.sizingOptions = []
        panel.setContentSize(size)
        panel.contentView = host
        defer { panel.contentView = nil }
        func descendant<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            if let match = view as? T { return match }
            for child in view.subviews {
                if let match = descendant(type, in: child) { return match }
            }
            return nil
        }
        let end = ContinuousClock.now + .milliseconds(450)
        repeat {
            host.layoutSubtreeIfNeeded()
            if session.mustScroll, let scroll = descendant(NSScrollView.self, in: host) {
                let bottom = (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height
                if bottom > 0 {
                    scroll.contentView.scroll(to: CGPoint(x: 0, y: bottom))
                    scroll.reflectScrolledClipView(scroll.contentView)
                }
            }
            try await Task.sleep(for: .milliseconds(15))
        } while !session.canSayYes && .now < end
        let rect = try #require(ApprovalPanel.approvalButton(in: host))
        let button = try #require(descendant(ApprovalClickSurface.Surface.self, in: host))
        try #require(button.isEnabled && !panel.isVisible)
        if let placement {
            try #require(session.card.isPointerMove && button.singleClickOnly)
            let origin = try #require(placement.origin(size: size, button: rect, visible: area))
            cursor.cursorLocation = CGPoint(x: origin.x + rect.midX, y: origin.y + rect.midY)
        }
        let point = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = MouseEvent()
            event.owner = panel
            event.point = point
            event.kind = type
            let source = try #require(CGEvent(mouseEventSource: nil,
                mouseType: type == .leftMouseDown ? .leftMouseDown : .leftMouseUp,
                mouseCursorPosition: cursor.cursorLocation, mouseButton: .left))
            source.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
            source.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(panel.windowNumber))
            event.source = source
            try #require(ApprovalClickSurface.isReal(event))
            if type == .leftMouseDown {
                detector.receive(.leftMouseDown, source, hitTest: { _ in Int64(panel.windowNumber) })
                button.mouseDown(with: event)
            } else {
                button.mouseUp(with: event)
            }
        }
        try #require(session.answer == .allowed)
    }

    @Test(.enabled(if: python != nil, "Requires local Brain test environment"), .serialized,
          arguments: ["ok", "moveChanged", "moveUnknown"])
    func typedMoveOnce(_ scenario: String) async throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let scratch = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let token = BrainProcessManager.generateOwnerToken()
        let server = Process(), port = Pipe()
        server.standardOutput = port
        server.currentDirectoryURL = scratch
        server.environment = ["HOME": scratch.path, "CANOPY_OWNER_TOKEN": token,
                              "PYTHONPATH": tests.deletingLastPathComponent().appending(path: "brain/src").path]
        server.executableURL = URL(fileURLWithPath: try #require(Self.python))
        server.arguments = ["-Bs", tests.appending(path: "Fixtures/motion_loopback.py").path, scenario]
        try server.run()
        defer { if server.isRunning { server.terminate() } }
        let line = String(decoding: port.fileHandleForReading.availableData, as: UTF8.self)
        let number = try #require(UInt16(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let url = try #require(URL(string: "ws://127.0.0.1:\(number)/v1/session"))
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        let client = BrainConnection(url: url, ownerToken: token, authority: gate)
        try await client.connect(mode: .drive, driveConsent: true, reportTaskStarts: true, refreshVoice: true,
                                 generalActions: true, screenAuthorized: true, localOnly: true,
                                 integrationMode: .canopyUsesPlanner)
        try await exerciseController(scenario, client: client, gate: gate, token: token, scratch: scratch)
        await client.stopAndDisconnect(preservingTask: true)
        server.waitUntilExit()
        #expect(server.terminationStatus == 0)
    }

    private func exerciseController(_ scenario: String, client: BrainConnection, gate: LiveExecutionAuthority,
                                    token: String, scratch: URL) async throws {
        let sid = try #require(await client.sessionID)
        let events = await client.eventStream()
        let broker = try ExecutionBroker(directory: scratch.appending(path: "broker"))
        let pid = pid_t.max, bundle = "com.example.fixture"
        let window = AXUIElementCreateApplication(pid - 1), canvas = AXUIElementCreateApplication(pid - 2)
        let target = try #require(DesktopTarget(pid: pid, bundle: bundle, window: window))
        let bounds = CGRect(x: -450, y: 50, width: 300, height: 250)
        let scope = WindowCaptureScope(pid: pid, bundle: bundle, windowID: 51, bounds: bounds,
            display: DisplayGeometry(id: 101, widthPt: 500, heightPt: 400, scale: 2, originX: -500))
        let session = LiveSessionController(foreground: { target }, conversations: ConversationStore(inMemory: true),
                                            isolatedWriter: broker)
        session.activeMode = .drive
        try #require(session.preferences.update { $0.driveConsent = true; $0.confirmations = true })
        let detector = HumanTakeoverDetector(revoking: gate, probe: .init(frontmostPID: { pid }, windows: { [] }))
        detector.arm()
        session.takeoverDetector = detector
        session.authority = gate
        session.connection = client
        session.connectionState = .connected
        session.boundTarget = target
        let stream = session.makeWindowStream(for: target, windows: WindowFacts(permitted: { true },
            focused: { _, _ in scope },
            listed: { [[kCGWindowIsOnscreen as String: true, kCGWindowOwnerPID as String: pid,
                        kCGWindowNumber as String: $0, kCGWindowName as String: "Canvas"]] },
            find: { _ in (51, scope.display) }))
        session.windowStream = stream
        session.screenCaptureEnabled = true
        try #require(stream.pin(scope) == scope)
        stream.deliver(from: stream.makeOutput(for: scope), scope: scope)
        defer { stream.close() }
        let cache = try #require(stream.activeMotionCache)
        let executor = DesktopActionExecutor(ownerToken: token, authority: gate)
        session.executor = executor
        executor.isolatedBroker = broker
        executor.generalActions = true
        let generation = executor.bindObservationScope(scope, mediaRequirement: .imageRequired)
        let observation = DesktopObservation(bundleID: bundle, elements: [], scopeID: UUID())
        var captures = 0
        let still = try #require(CGContext(data: nil, width: 600, height: 500, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        let jpeg = try #require(NSBitmapImageRep(cgImage: still).representation(using: .jpeg, properties: [:]))
        stream.syntheticStill = { captures += 1; return still }
        let cursor = RecordingEventTransport(initialCursor: CGPoint(x: -218, y: 100))
        let goal = CGPoint(x: -410, y: 100)
        if scenario == "moveUnknown" { cursor.onPost = { [weak cursor] _, _ in cursor?.cursorLocation.x += 4 } }
        var cards = 0
        session.reviewPanel.offscreenHost = { question, placement in
            let panel = ApprovalPanel.makePanel(size: CGSize(width: 440, height: 300))
            cards += 1
            #expect((placement != nil) == (cards == 3))
            if let placement { #expect(placement.goal == goal && captures == 1) }
            Task { @MainActor in
                defer { panel.close() }
                do { try await click(question, placement: placement, panel: panel, detector: detector, cursor: cursor) }
                catch { question.withdraw() }
            }
            return panel.windowNumber
        }
        defer { session.reviewPanel.offscreenHost = nil }
        let request = "Move the pointer to the Custom surface"
        let grant = try broker.local(request)
        session.grant = grant
        try #require(session.beginTurn(goal: request, target: target, mode: .drive))
        session.isRunning = true
        session.taskStarted = true
        executor.generalConsent = { [weak session] in session?.grant == grant && session?.currentTurn != nil }
        executor.passiveOverlayID = { nil }
        let binding = CaptureGrantBinding(captureGeneration: generation, windowID: 51, displayID: 101,
            displayScale: 2, windowBounds: [-450, 50, 300, 250], mediaRequirement: .imageRequired)
        try await client.sendAXElements([], activeApp: bundle, binding: binding, screenAuthorized: true,
            windowShared: true, observation: observation)
        try await client.sendScreenFrame(jpeg: jpeg, seq: 1)
        try await client.sendTextRequest(request)
        var iterator = events.makeAsyncIterator()
        var dispatched: DesktopAction?
        while let event = await iterator.next() {
            if case .execute(let action) = event { dispatched = action; break }
            if case .error = event { break }
            if case .plannerResult = event { break }
        }
        let action = try #require(dispatched)
        let source = ManipulationBoundary.Window(identity: InputTargetIdentity(bundleID: bundle, pid: pid,
            windowID: 51, windowBounds: bounds, displayID: 101, captureGeneration: generation),
            title: "Canvas", current: { true }, hit: { _ in
                .init(motionIdentity: .init(element: AnyHashable(canvas), role: "AXCanvas", frame: bounds,
                                            parents: [AnyHashable(window)]), canvas: bounds)
            }, containsLabel: { _ in false }, focus: { false }, motionScan: { true })
        let display = CGRect(x: -500, y: 0, width: 500, height: 400)
        let pixels = [UInt8](repeating: 80, count: 256)
        // Move only the detector grid over the goal after the first approval.
        // The scoped preview and the fresh still retain identical pixels.
        var stamp = Date().timeIntervalSince1970 - 0.2
        func frame(_ seq: UInt32, _ timestamp: Double) -> CapturedObservationFrame {
            CapturedObservationFrame(seq: seq, jpeg: jpeg, captureGeneration: stream.currentGeneration,
                scope: scope, sample: pixels, timestamp: timestamp, imageSizePx: CGSize(width: 600, height: 500))
        }
        func sample(moving: Bool = false) {
            var grid = [UInt8](repeating: 80, count: 1024)
            if moving {
                for y in 4...8 { for x in 2...6 { grid[y * 32 + x] += 100 } }
            }
            stamp += 1.0 / 30
            if cache.admit(timestamp: stamp, sample: pixels, motionGrid: grid, gridWidth: 32, gridHeight: 32, now: stamp) {
                #expect(cache.publish(frame(1, stamp)))
            }
        }
        let preview = frame(1, stamp)
        let image = VisualFrameBinding(preview, layoutRevision: stream.currentLayoutRevision)
        sample()
        sample()
        var changed = false, requested = false
        executor.confirmAction = { [weak session] question, current in
            guard let session else { return false }
            let approved = await session.reviewPanel.confirmAction(question, pointer: { number in
                ApprovalPointer(detector: detector, window: number, overlay: nil) {}
            }, current: current)
            if approved {
                sample(moving: true)
                changed = true
            }
            return approved
        }
        executor.isolatedManipulation = ManipulationBoundary(source: source,
            image: .init(binding: image, preview: preview, current: { stream.consentIsCurrent },
                matchingTimestamp: { Date().timeIntervalSince1970 }, refresh: { stream.consentIsCurrent },
                motionStream: stream, now: {
                    let now = Date().timeIntervalSince1970
                    if changed && !requested {
                        requested = true
                        Task { @MainActor in
                            sample()
                            sample()
                            #expect(cache.publishStill(frame(2, Date().timeIntervalSince1970)))
                        }
                    }
                    return now
                }),
            displays: { [WindowDisplay(cocoaBounds: display, visible: display, primaryTop: 400, id: 101, scale: 2)] },
            windowAt: { _, _ in source }, windowOn: { _, _ in nil },
            driver: LiveCGEventDriver(transport: cursor, stepSleepMs: 0, approachTarget: false),
            opener: SafeTargetOpener(transport: RecordingOpenTargetTransport(),
                fileSystem: InMemoryFolderValidationFileSystem(directories: []), homeDirectory: scratch.path),
            canPost: { true })
        session.nativeActionPending = true
        let result = await executor.execute(action, sessionID: sid, mode: .drive, grant: grant)
        try #require(changed && requested && cards == 1 && captures == 0)
        try #require(result.approved && !result.verified && result.dispatchCertainty == .notSent && cursor.events.isEmpty, "\(result)")
        // The initial signed route uses isolatedManipulation. Install the
        // matching synthetic AX tree for the controller's subsequent reads.
        executor.syntheticWindow = .init(target: target, scope: scope, observation: observation)
        executor.syntheticWindow?.motionScopeRead = { node, key in
            switch key {
            case kAXFocusedWindowAttribute: return (.success, window)
            case kAXFocusedUIElementAttribute: return (.success, canvas)
            case kAXRoleAttribute: return (.success, (node == canvas ? "AXCanvas" : "AXWindow") as CFString)
            case kAXParentAttribute where node == canvas: return (.success, window)
            default: return (.attributeUnsupported, nil)
            }
        }
        executor.syntheticWindow?.motionReader = .init(text: { node, _ in node == window ? "AXWindow" : "AXCanvas" },
            frame: { _ in bounds }, parent: { _ in window }, children: { node, _ in
                let drift = scenario == "moveChanged" && captures == 2
                return (node == window && !drift ? [canvas] : [], .complete)
            }, acceptsText: { _ in false })

        session.currentTurn?.record(id: action.id, kind: action.kind, verified: false, certainty: .notSent)
        try #require(session.stageMotionRefusal(action, result: result, session: sid))
        session.pendingMotion?.pointer = MotionPointer(simulated: cursor)
        session.pendingMotion?.visibility.windows = {
            [[kCGWindowNumber as String: scope.windowID, kCGWindowOwnerPID as String: pid,
              kCGWindowBounds as String: bounds.dictionaryRepresentation]]
        }
        session.finishNativeAction(executor)
        session.composerFocusChanged { true }
        try await client.sendActionResult(id: action.id, result: result)
        while let event = await iterator.next() {
            if case .plannerResult = event { await session.handleServerEvent(event) }
            if case .budgetUpdate = event, session.pendingMotion?.refusal.editorDeadline != nil { break }
            if case .error = event { break }
        }
        try #require(session.pendingMotion?.refusal.editorDeadline != nil && session.grant == nil)
        try #require(broker.status(caller: "local", id: grant.id)?.state == .finished)
        try #require(!session.nativeActionPending && session.currentTurn == nil && !session.isRunning)
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 46, keyDown: true))
        key.flags = []
        key.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(getpid()))
        detector.receive(.keyDown, key)
        session.draft.editorText.wrappedValue = "Move the pointer to that same target"
        let panel = PanelConnection(session: session, stopPending: false, mode: .act,
            openPip: {}, openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {})
        _ = panel.perform(.submit(session.draft.text))
        let end = ContinuousClock.now + .seconds(5)
        while session.pendingMotion != nil && .now < end { try await Task.sleep(for: .milliseconds(10)) }
        try #require(session.pendingMotion == nil && cards == 3 && captures == 2, "\(session.draft.notice)")
        let uncertain = scenario == "moveUnknown"
        let posts = scenario == "moveChanged" ? 0 : 1
        #expect(cursor.events.count == posts)
        if case .mouseMoved(let point, _) = cursor.events.first { #expect(point == goal) }
        else { #expect(posts == 0) }
        #expect((gate.lastWriteTimestamp != nil) == (posts == 1))
        #expect(gate.hasUnresolvedWrite == uncertain && broker.hasBlockingReceipts == uncertain)
        if scenario == "ok" {
            #expect(cursor.cursorLocation == goal)
            #expect(session.draft.notice == "Verified the pointer moved to the rechecked target. No click.")
        } else if uncertain {
            #expect(session.draft.notice.contains("may have moved"))
        } else {
            #expect(session.draft.notice.contains("Nothing moved"))
        }
        if uncertain {
            // Probe the reserved command directly. Panel submission would
            // instead open the separate interrupted-request review.
            let sameText = session.draft.text
            try #require(sameText == "Move the pointer to that same target")
            let revision = gate.activeRevision
            let written = try #require(gate.lastWriteTimestamp)
            #expect(!session.sendCommand(sameText, mode: .drive))
            await Task.yield()
            #expect(session.draft.notice.contains("No current target"))
            #expect(session.authority === gate && gate.activeRevision == revision)
            #expect(session.grant == nil && session.currentTurn == nil && session.pendingMotion == nil)
            #expect(!session.isRunning && !session.taskStarted && !session.nativeActionPending)
            #expect(gate.lastWriteTimestamp == written)
            #expect(throws: ExecutionBroker.Failure.unavailable) { try broker.local(sameText) }
            #expect(gate.hasUnresolvedWrite && broker.hasBlockingReceipts)
        } else {
            _ = panel.perform(.submit(session.draft.text))
            #expect(session.draft.notice.contains("No current target"))
        }
        #expect(cursor.events.count == posts && cards == 3 && captures == 2)
    }
}
