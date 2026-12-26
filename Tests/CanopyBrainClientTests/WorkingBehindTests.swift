import CoreGraphics
import Foundation
import os
import Testing
@testable import CanopyBrainClient

/// Pip works in one window while the user works in another app.
@Suite("Working behind other apps")
@MainActor
struct WorkingBehindTests {
    nonisolated private static let target: pid_t = 501, other: pid_t = 777, dock: pid_t = 88
    private static let onTarget = CGPoint(x: 100, y: 100), onOther = CGPoint(x: 900, y: 100)

    nonisolated private static func row(_ pid: pid_t, _ frame: CGRect, layer: Int = 0, alpha: Double = 1) -> [String: Any] {
        [kCGWindowOwnerPID as String: NSNumber(value: pid), kCGWindowLayer as String: NSNumber(value: layer),
         kCGWindowAlpha as String: NSNumber(value: alpha), kCGWindowBounds as String: frame.dictionaryRepresentation]
    }

    /// The other app is in front on the right. The target is behind it on the left.
    nonisolated private static let desk: @Sendable () -> [[String: Any]]? = {
        [row(other, CGRect(x: 500, y: 50, width: 900, height: 700)),
         row(target, CGRect(x: 0, y: 50, width: 800, height: 700))]
    }

    nonisolated private static func probe(front: Bool? = false,
                              windows: @escaping @Sendable () -> [[String: Any]]? = desk) -> TouchProbe {
        TouchProbe(frontmostPID: { front.map { $0 ? Self.target : Self.other } }, windows: windows)
    }

    private func session(_ probe: TouchProbe, scope: TakeoverScope = .app(target)) throws
        -> (gate: LiveExecutionAuthority, detector: HumanTakeoverDetector) {
        let gate = LiveExecutionAuthority(mode: .drive)
        let detector = HumanTakeoverDetector(revoking: gate, probe: probe)
        detector.arm(initialCursor: .zero)
        let admitted = gate.admit(startMonitor: { { detector.isArmed } })
        try #require(admitted)
        detector.watch(scope)
        return (gate, detector)
    }

    private func mouse(_ type: CGEventType, _ point: CGPoint) throws -> CGEvent {
        if type == .scrollWheel {
            let scroll = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                              wheel1: 10, wheel2: 0, wheel3: 0))
            scroll.location = point
            return scroll
        }
        return try #require(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left))
    }

    // MARK: - The user keeps working elsewhere

    @Test func workInAnotherAppIsNotATakeover() throws {
        let (gate, detector) = try session(Self.probe())
        let revision = try #require(gate.activeRevision)
        let began = gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 5)
        try #require(began)
        for key in 0..<40 { #expect(detector.observeKeyDown(keyCode: UInt16(key), nowMs: UInt64(1000 + key * 90)) == nil) }
        #expect(detector.observeMouseMove(to: Self.onOther, nowMs: 5000) == nil)
        #expect(detector.observeMouseMove(to: Self.onTarget, nowMs: 5010) == nil)
        #expect(detector.observeMouseClick(at: Self.onOther, nowMs: 5020) == nil)
        detector.receive(.scrollWheel, try mouse(.scrollWheel, Self.onOther))
        #expect(gate.isActive && gate.commitWrite() && detector.takeoverCount == 0)
    }

    @Test func scopedConnectionFailsClosedWithoutHelperAndTargetSupport() async {
        let legacy = ["task.started", "capture.invalidation"]
        let scoped = legacy + ["background.scoped.v1"]
        #expect(!BrainConnection.supportsScopedBackground(legacy))
        #expect(BrainConnection.supportsScopedBackground(scoped))
        #expect(!BrainConnection.supportsScopedBackground(scoped + ["app.notes.v1"]))
        #expect(!BrainConnection.supportsScopedBackground(scoped + ["voice.observe"]))
        let client = BrainConnection()
        do {
            try await client.connect(mode: .background, targetApp: "*", scopedBackground: true, reportTaskStarts: true)
            Issue.record("A wildcard cannot authorize a background destination.")
        } catch BrainProtocolError.invalidEnvelope {
            // Rejected before attempting a connection.
        } catch { Issue.record("Unexpected connection attempt") }
    }

    @Test func queuedAppsShareOneProbeAndStopBeforeAnotherWrite() throws {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let probe = TouchProbe(frontmostPID: { Self.other }, windows: {
            reads.withLock { $0 += 1 }
            return Self.desk()
        })
        let (gate, detector) = try session(probe, scope: .apps([Self.dock, Self.target]))
        #expect(detector.observeMouseClick(at: Self.onOther) == nil)
        #expect(reads.withLock { $0 } == 1)
        #expect(gate.isActive)
        #expect(detector.observeMouseClick(at: Self.onTarget)?.inTargetApp == true)
        #expect(!gate.isActive && !gate.commitWrite())
    }

    @Test func eightAppsUseOneFrontmostLookupAndAtMostOneWindowSnapshotPerKey() throws {
        let queued = Set<pid_t>(501...508)
        for front: pid_t? in [Self.other, 508, nil] {
            let lookups = OSAllocatedUnfairLock(initialState: 0)
            let snapshots = OSAllocatedUnfairLock(initialState: 0)
            let probe = TouchProbe(frontmostPID: {
                lookups.withLock { $0 += 1 }
                return front
            }, windows: {
                snapshots.withLock { $0 += 1 }
                return Self.desk()
            })
            let (gate, detector) = try session(probe, scope: .apps(queued))
            let event = detector.observeKeyDown(keyCode: 0)
            #expect(lookups.withLock { $0 } == 1)
            #expect(snapshots.withLock { $0 } == (front == nil ? 1 : 0))
            #expect((event != nil) == (front == 508))
            #expect(gate.isActive == (front != 508))
        }
    }

    @Test func typingInAWaitingAppRevokesTheActiveApp() throws {
        let probe = TouchProbe(frontmostPID: { Self.other }, windows: Self.desk)
        let (gate, detector) = try session(probe, scope: .apps([Self.target, Self.other]))
        #expect(detector.observeKeyDown(keyCode: 0)?.inTargetApp == true)
        #expect(!gate.isActive && !gate.commitWrite())
    }

    @Test func leavingTheTargetWithTheAppSwitcherIsNotATakeover() throws {
        let (gate, detector) = try session(Self.probe(front: true))
        #expect(detector.observeKeyDown(keyCode: 48, flags: .maskCommand, nowMs: 1000) == nil)
        #expect(detector.observeKeyDown(keyCode: 48, flags: [.maskCommand, .maskShift], nowMs: 1100) == nil)
        #expect(gate.isActive)
        // Plain Tab, and Command with another key, do go to the target.
        #expect(detector.observeKeyDown(keyCode: 48, nowMs: 1200)?.inTargetApp == true)
        #expect(!gate.isActive)
    }

    // MARK: - The user reaches into the target

    @Test(arguments: [true, nil] as [Bool?])
    func typingInTheTargetTakesOver(front: Bool?) throws {
        // A target that does not answer is judged by the front window.
        let windows: @Sendable () -> [[String: Any]]? = {
            [Self.row(getpid(), CGRect(x: 0, y: 0, width: 2000, height: 2000)),
             Self.row(Self.target, CGRect(x: 0, y: 50, width: 800, height: 700))]
        }
        let (gate, detector) = try session(Self.probe(front: front, windows: windows))
        #expect(detector.observeKeyDown(keyCode: 0, nowMs: 1000)?.kind == .keyPress)
        #expect(!gate.isActive && !gate.commitWrite())
    }

    @Test(arguments: [CGEventType.leftMouseDown, .rightMouseDown, .scrollWheel, .leftMouseDragged])
    func pointerActionsOnTheTargetTakeOver(type: CGEventType) throws {
        let (gate, detector) = try session(Self.probe())
        detector.receive(type, try mouse(type, Self.onTarget))
        #expect(!gate.isActive && !gate.commitWrite())
        #expect(detector.recentTakeoverEvents.last?.inTargetApp == true)
    }

    @Test func anUnreadableDesktopCountsAsATakeover() throws {
        for windows in [{ nil }, { [[:]] }] as [@Sendable () -> [[String: Any]]?] {
            let (gate, detector) = try session(Self.probe(front: nil, windows: windows))
            #expect(detector.observeMouseClick(at: Self.onOther, nowMs: 1000) != nil)
            #expect(!gate.isActive)
            let (keys, typing) = try session(Self.probe(front: nil, windows: windows))
            #expect(typing.observeKeyDown(keyCode: 0, nowMs: 1000) != nil)
            #expect(!keys.isActive)
        }
    }

    @Test func overlaysAndInvisibleWindowsNeverHideATouch() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let covered: @Sendable () -> [[String: Any]]? = {
            [Self.row(getpid(), screen, layer: 1000), Self.row(Self.other, screen, layer: 3),
             Self.row(Self.other, screen, alpha: 0)] + (Self.desk() ?? [])
        }
        let probe = Self.probe(windows: covered)
        #expect(probe.pointer(at: Self.onTarget, reaches: Self.target))
        #expect(!probe.pointer(at: Self.onOther, reaches: Self.target))
        // Both overlap here, and the other app's ordinary window is on top.
        #expect(!probe.pointer(at: CGPoint(x: 600, y: 100), reaches: Self.target))
        #expect(!probe.pointer(at: CGPoint(x: 2000, y: 2000), reaches: Self.target))
    }

    @Test func aSheetOrMenuOfTheTargetIsTheTarget() {
        let probe = Self.probe(windows: {
            [Self.row(Self.target, CGRect(x: 850, y: 80, width: 200, height: 200), layer: 101)] + (Self.desk() ?? [])
        })
        #expect(probe.pointer(at: Self.onOther, reaches: Self.target))
    }

    @Test func theMenuBarBelongsToTheAppInFront() {
        let point = CGPoint(x: 80, y: 10)
        let bar: @Sendable () -> [String: Any] = {
            Self.row(1, CGRect(x: 0, y: 0, width: 1440, height: 25), layer: Int(CGWindowLevelForKey(.mainMenuWindow)))
        }
        let withItem: @Sendable () -> [[String: Any]]? = {
            [Self.row(Self.dock, CGRect(x: 60, y: 0, width: 40, height: 25), layer: Int(CGWindowLevelForKey(.statusWindow))), bar()]
        }
        let menu: @Sendable () -> [[String: Any]]? = { [bar()] + (Self.desk() ?? []) }
        #expect(Self.probe(front: true, windows: menu).pointer(at: point, reaches: Self.target))
        #expect(Self.probe(front: nil, windows: menu).pointer(at: point, reaches: Self.target))
        #expect(!Self.probe(front: false, windows: menu).pointer(at: point, reaches: Self.target))
        #expect(!Self.probe(front: true, windows: withItem).pointer(at: point, reaches: Self.target))
    }

    @Test func aDragFromElsewhereCountsOnlyWhenDroppedOnTheTarget() throws {
        for (end, stops) in [(Self.onOther, false), (Self.onTarget, true)] {
            let (gate, detector) = try session(Self.probe())
            detector.receive(.leftMouseDown, try mouse(.leftMouseDown, Self.onOther))
            detector.receive(.leftMouseDragged, try mouse(.leftMouseDragged, Self.onTarget))
            #expect(gate.isActive)
            detector.receive(.leftMouseUp, try mouse(.leftMouseUp, end))
            #expect(gate.isActive == !stops)
        }
    }

    // MARK: - Stop, approvals and Pip's own input

    @Test(arguments: [TakeoverScope.app(target), .nothing, .everything])
    func escapeTwiceStopsFromAnyApp(scope: TakeoverScope) throws {
        let (gate, detector) = try session(Self.probe(), scope: scope)
        if scope != .everything { #expect(detector.observeKeyDown(keyCode: 53, nowMs: 1000) == nil) }
        else { detector.setReviewWindow(1); _ = detector.observeKeyDown(keyCode: 53, nowMs: 1000) }
        #expect(detector.observeKeyDown(keyCode: 53, nowMs: 1200)?.kind == .doubleEscape)
        #expect(!gate.isActive)
    }

    @Test func approvalStillWaitsForRestWhileTheUserTypesElsewhere() throws {
        let (gate, detector) = try session(Self.probe())
        let card = detector.openReview(window: 42, overlay: nil)
        #expect(detector.observeKeyDown(keyCode: 0, nowMs: 900) == nil)
        // The card sits over the target. Pressing and releasing on it is not a touch.
        let down = try mouse(.leftMouseDown, Self.onTarget), up = try mouse(.leftMouseUp, Self.onTarget)
        detector.receive(.leftMouseDown, down, hitTest: { _ in 42 })
        try #require(detector.beginSettling(for: card, nowMs: 1000))
        detector.receive(.leftMouseUp, up)
        #expect(gate.isActive && !gate.commitWrite())
        #expect(detector.settlement(card, nowMs: 1100) == .waiting)
        #expect(detector.settlement(card, nowMs: HumanTakeoverDetector.monotonicMs()) != .ready || !detector.reviewPending)
    }

    @Test func touchingTheTargetDuringTheWaitAfterApprovalStops() throws {
        let (gate, detector) = try session(Self.probe())
        let card = detector.openReview(window: 42, overlay: nil)
        try #require(detector.beginSettling(for: card, nowMs: 1000))
        #expect(detector.observeMouseClick(at: Self.onTarget, nowMs: 1100) != nil)
        #expect(detector.settlement(card, nowMs: 1400) == .stopped && !gate.commitWrite())
    }

    // MARK: - A step that needs the app in front

    @Test func theKeyboardIsClaimedOnlyDuringAPause() throws {
        let (gate, detector) = try session(Self.probe())
        #expect(detector.observeKeyDown(keyCode: 0, nowMs: 1000) == nil)
        #expect(!detector.claimInput(quietMs: 1500, nowMs: 2499))
        // A keystroke Pip ignores still means the user is busy.
        #expect(detector.observeKeyDown(keyCode: 0, nowMs: 2400) == nil)
        #expect(!detector.claimInput(quietMs: 1500, nowMs: 2600))
        #expect(detector.observeMouseMove(to: Self.onOther, nowMs: 2700) == nil)
        #expect(!detector.claimInput(quietMs: 1500, nowMs: 4100))
        #expect(detector.scope == .app(Self.target))
        #expect(detector.claimInput(quietMs: 1500, nowMs: 4200))
        #expect(detector.scope == .everything)
        // Now the old rule holds in full, even in another app.
        let event = detector.observeKeyDown(keyCode: 0, nowMs: 4300)
        #expect(event?.kind == .keyPress && event?.inTargetApp == false && !gate.commitWrite())
    }

    @Test func nothingCanBeClaimedDuringApprovalOrAfterStop() throws {
        let (_, detector) = try session(Self.probe())
        let card = detector.openReview(window: 42, overlay: nil)
        #expect(!detector.claimInput(quietMs: 0, nowMs: 1000))
        detector.cancelReview(card)
        detector.disarm()
        #expect(!detector.claimInput(quietMs: 0, nowMs: 1000))
    }

    /// The scope can change while the desktop is being read.
    @Test func inputJudgedUnderAnOldScopeTakesOver() throws {
        let holder = OSAllocatedUnfairLock<HumanTakeoverDetector?>(initialState: nil)
        let probe = TouchProbe(frontmostPID: {
            _ = holder.withLock { $0 }?.claimInput(quietMs: 0, nowMs: 10_000)
            return Self.other
        }, windows: Self.desk)
        let (gate, detector) = try session(probe)
        holder.withLock { $0 = detector }
        #expect(detector.observeKeyDown(keyCode: 0, nowMs: 1000) != nil)
        #expect(!gate.isActive)
    }

    @Test func aNewSessionStartsStrict() {
        let detector = HumanTakeoverDetector(probe: Self.probe()) { _ in }
        detector.watch(.app(Self.target))
        detector.arm(initialCursor: .zero)
        #expect(detector.scope == .everything)
    }

    @Test func stepsThatWorkFromBehindNeverNeedTheFront() {
        for route in [ActionRisk.Route.text, .menu, .navigation, .slider, .window, .inspection, .button] {
            #expect(FrontStep.need(.init(route: route)) == .none)
        }
        for route in [ActionRisk.Route.choice, .pixel, .newDocument, .reviewedGesture, .visual, .shortcut, .manipulation] {
            #expect(FrontStep.need(.init(route: route)) == .front)
        }
        #expect(FrontStep.need(.init(route: .activate)) == .turn)
        #expect(FrontStep.need(.init(route: .shortcut, hasQuietRoute: true)) == .none)
        #expect(FrontStep.need(.init(route: .button, opensMenu: true)) == .front)
        // The outline must point at the real control, not at the app covering it.
        #expect(FrontStep.need(.init(route: .button, needsOutline: true, isVisible: false)) == .front)
        #expect(FrontStep.need(.init(route: .button, needsOutline: true)) == .none)
    }

    @Test func theUserIsToldInPlainWords() {
        let step = FrontStep(app: "Notes", opening: false, inFront: { false })
        #expect(step.quietMs == 1500 && FrontStep(app: "Notes", opening: false, inFront: { true }).quietMs == 300)
        let lines = [step.notice, FrontStep(app: "Notes", opening: true, inFront: { false }).notice,
                     FrontStep.refusal("Notes", opening: false), FrontStep.refusal("Notes", opening: true)]
        for line in lines {
            for word in ["Drive", "Accessibility", "AX", "focus", "background", "frontmost"] {
                #expect(!line.contains(word), Comment(rawValue: line))
            }
        }
        #expect(lines[0].contains("Notes") && lines[2].contains("Nothing was sent"))
    }

    @Test func backgroundUsesTheMonitorOnlyWhenItIsAvailable() {
        let without = LiveExecutionAuthority(mode: .background)
        let admitted = without.admit(startMonitor: { nil })
        #expect(admitted && without.isActive)
        let healthy = OSAllocatedUnfairLock(initialState: true)
        let with = LiveExecutionAuthority(mode: .background)
        let watched = with.admit(startMonitor: { { healthy.withLock { $0 } } })
        #expect(watched && with.commitWrite())
        healthy.withLock { $0 = false }
        #expect(!with.commitWrite())
        let drive = LiveExecutionAuthority(mode: .drive)
        let refused = drive.admit(startMonitor: { nil })
        #expect(!refused)
    }

    @Test func holdingAMouseButtonElsewhereBlocksClaimingInput() throws {
        let (gate, detector) = try session(Self.probe())
        // Hold mouse button down in another app: not a takeover, but blocks claiming focus even after 2s.
        detector.receive(.leftMouseDown, try mouse(.leftMouseDown, Self.onOther))
        #expect(gate.isActive)
        #expect(!detector.claimInput(quietMs: 1500, nowMs: HumanTakeoverDetector.monotonicMs() + 5000))
        // Once released, claiming input works after the quiet period.
        detector.receive(.leftMouseUp, try mouse(.leftMouseUp, Self.onOther))
        #expect(detector.claimInput(quietMs: 1500, nowMs: HumanTakeoverDetector.monotonicMs() + 5000))
    }
}
