#if DEBUG
import ApplicationServices
@testable import CanopyBrainClient
import CanopyCursor
import Foundation
import Testing
@testable import Canopy

@MainActor
@Suite(.serialized)
struct PointerWithdrawalTests {
    @Test(arguments: ["retreat", "reduced", "detached", "switchBeforeFrame", "closeDuringFade",
                      "otherDisplay", "stop", "replacement", "mainOnly", "mainDuringFade"])
    func takeoverReleasesBeforeAnyRetreat(_ scenario: String) async throws {
        let domain = "PointerWithdrawal." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let pid = pid_t.max
        let target = try #require(DesktopTarget(pid: pid, bundle: "com.example.canvas",
                                               window: AXUIElementCreateApplication(pid)))
        let other = try #require(DesktopTarget(pid: pid, bundle: target.bundle,
                                              window: AXUIElementCreateApplication(pid - 1)))
        var focused: DesktopTarget? = target
        let main = ["mainOnly", "mainDuringFade"].contains(scenario) ? target : nil
        let session = LiveSessionController(defaults: defaults, foreground: { focused ?? main },
                                            conversations: ConversationStore(inMemory: true))
        session.foregroundWindow = { attribute in
            #expect(attribute == kAXFocusedWindowAttribute)
            return attribute == kAXFocusedWindowAttribute ? focused : main
        }
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        let revision = try #require(gate.activeRevision)
        let display = DisplayGeometry(id: 3, widthPt: 1200, heightPt: 900, scale: 1)
        let screen = CGRect(x: 0, y: 0, width: 1200, height: 900)
        let bounds = CGRect(x: 100, y: 100, width: 900, height: 650)
        let scope = WindowCaptureScope(pid: pid, bundle: target.bundle, windowID: 15, bounds: bounds, display: display)
        let executor = DesktopActionExecutor(ownerToken: "fixture", authority: gate)
        executor.syntheticWindow = .init(target: target, scope: scope,
            observation: DesktopObservation(bundleID: target.bundle, elements: [], scopeID: UUID()))
        session.executor = executor
        session.activeMode = .drive
        session.authority = gate
        session.boundTarget = target
        session.taskStarted = true
        session.isRunning = true
        session.nativeActionPending = true
        try #require(session.preferences.update { $0.driveConsent = true; $0.showAgentCursor = true })
        let stream = session.makeWindowStream(for: target, windows: WindowFacts(
            permitted: { true }, focused: { _, _ in scope },
            listed: { [[kCGWindowIsOnscreen as String: true, kCGWindowOwnerPID as String: pid,
                        kCGWindowNumber as String: $0, kCGWindowName as String: "Canvas"]] },
            find: { _ in Issue.record("Unexpected screen lookup"); return nil }))
        session.windowStream = stream
        session.screenCaptureEnabled = true
        _ = try #require(stream.pin(scope))

        let transport = RecordingEventTransport()
        let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0, approachTarget: false)
        gate.inputDriver = driver
        let overlay = session.agentCursor
        var frames = [(CGPoint, CGFloat)]()
        var removals = 0
        overlay.displays = { [screen, screen.offsetBy(dx: 1200, dy: 0)] }
        overlay.reduceMotion = { scenario == "reduced" }
        overlay.renderOffscreen = { placement, alpha in
            guard let placement else { removals += 1; return }
            if ["closeDuringFade", "mainDuringFade"].contains(scenario), frames.count == 2 { focused = nil }
            frames.append((CGPoint(x: placement.frame.minX + placement.tip.x,
                                   y: placement.frame.minY + placement.tip.y), alpha))
        }
        overlay.withdrawalTarget = { [weak session] in
            guard case .mouseUp = transport.events.last else {
                Issue.record("Input must be released before withdrawal"); return nil
            }
            return session?.pointerWithdrawalTarget()
        }
        overlay.cloudCenter = { CGPoint(x: scenario == "otherDisplay" ? 1400 : 600, y: 850) }
        let pointer = session.strokePointer(for: gate, revision: revision, target: target)
        let identity = InputTargetIdentity(bundleID: target.bundle, pid: pid, windowID: 15,
                                           windowBounds: bounds, displayID: 3)
        let request = CanvasRequest(surface: CanvasSurface(target: identity, canvasBounds: bounds),
            operation: .dragDraw(points: [.init(x: 220, y: 300), .init(x: 360, y: 240), .init(x: 500, y: 300)]))
        let result = await driver.performCanvas(request, authority: gate, verifyTarget: { identity },
            confirm: { _ in true }, postedPoint: { point, down in
                pointer(point)
                if !down {
                    #expect(overlay.isVisible)
                    if scenario == "detached" || scenario == "mainOnly" { focused = nil }
                    session.handleTakeover(.init(kind: .mouseClick, timestampMs: 42), gate: gate)
                    #expect(session.boundTarget == nil)
                    let immediate = ["reduced", "detached", "mainOnly", "otherDisplay"].contains(scenario)
                    #expect(overlay.isWithdrawing == !immediate)
                    if scenario == "switchBeforeFrame" { focused = other }
                }
            })
        #expect(!result.ok && !gate.isActive)
        try #require(transport.events.count == 3)
        guard case .mouseUp = transport.events.last else { Issue.record("Missing mouse up"); return }
        #expect(!overlay.isVisible && overlay.lifecycle.lastDismissReason == .takeover)
        pointer(.zero)
        #expect(!overlay.isVisible)
        if scenario == "stop" { session.stopTask() }
        if scenario == "replacement" { overlay.followStroke(at: CGPoint(x: 200, y: 200)) }
        try await Task.sleep(for: .milliseconds(260))
        #expect(!overlay.isWithdrawing)
        #expect(transport.events.count == 3)
        #expect(frames.first?.0 == CGPoint(x: 220, y: 600))
        if scenario == "retreat" {
            #expect(frames.contains { $0.1 < 1 && $0.0.y > 660 })
        } else if scenario == "closeDuringFade" || scenario == "mainDuringFade" {
            #expect(frames.count == 3)
        } else if scenario == "replacement" {
            #expect(overlay.isVisible && frames.last?.0 == CGPoint(x: 200, y: 700))
            overlay.hide()
        } else {
            #expect(frames.count == 2)
        }
        #expect(removals >= 1)
    }

    @Test func onlyTheOwnedPointerPanelIsExcluded() {
        let pid = ProcessInfo.processInfo.processIdentifier
        func row(_ id: UInt32, _ owner: pid_t) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: owner]
        }
        let rows = [row(7, pid), row(8, pid), row(7, pid + 1), [:]]
        let filtered = DesktopActionExecutor.excludingStrokePanel(rows, id: 7)
        #expect(filtered.count == 3)
        #expect(DesktopActionExecutor.excludingStrokePanel(rows, id: nil).count == 4)
    }
}
#endif
