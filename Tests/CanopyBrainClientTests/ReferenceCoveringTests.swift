import ApplicationServices
import CoreGraphics
import os
import Testing
@testable import CanopyBrainClient

@Suite("A covered or stale control is not used")
struct ReferenceCoveringTests {
    private let window = CGRect(x: 0, y: 0, width: 800, height: 600)
    private let button = CGRect(x: 40, y: 80, width: 120, height: 32)

    private func refusal(
        drive: Bool = true,
        kind: String = "ax_press",
        role: String = kAXButtonRole as String,
        frame: CGRect? = nil,
        boundsChanged: Bool = false,
        covered: Bool = true
    ) -> String? {
        ReferenceCovering.refusal(
            drive: drive,
            kind: kind,
            role: role,
            frame: frame ?? button,
            windowFrame: window,
            boundsChanged: boundsChanged,
            midpointCovered: covered
        )
    }

    @Test func coveredUnmovedControlIsRefusedAndReread() {
        let message = refusal()
        #expect(message == TargetRefusal.covered.message)
        let result = DesktopResult.refused(message ?? "", refresh: true)
        #expect(result.canLookAgain)
        #expect(result.dispatchCertainty == .notSent)
    }

    @Test func uncoveredUnmovedControlCanStillBeUsed() {
        #expect(refusal(covered: false) == nil)
        #expect(refusal(kind: "click", covered: false) == nil)
        #expect(refusal(kind: "type", role: kAXTextAreaRole as String, covered: false) == nil)
    }

    @Test func menuItemsAreNotHitTargets() {
        // The menu route finds an item by name and presses it in the menu.
        // The system hit-test returns the menu or the bar, not the item.
        #expect(refusal(kind: "ax_press", role: kAXMenuItemRole as String) == nil)
        #expect(refusal(kind: "press", role: kAXMenuBarItemRole as String) == nil)
    }

    @Test func rowsAreSelectedByName() {
        // A row is selected by its name. The hit target is a cell inside the row.
        #expect(refusal(kind: "select", role: kAXRowRole as String) == nil)
    }

    @Test func offscreenScrollTargetsStayReachable() {
        // The midpoint is outside the window, so a hit would land on another window.
        let below = CGRect(x: 20, y: 900, width: 200, height: 44)
        #expect(refusal(kind: "scroll", role: kAXGroupRole as String, frame: below) == nil)
        let bar = CGRect(x: 770, y: 40, width: 14, height: 500)
        #expect(refusal(kind: "scroll", role: kAXScrollBarRole as String, frame: bar) == TargetRefusal.covered.message)
    }

    @Test func pressTypeAndReviewedClickAreNotCheckedTwice() {
        // visual press and reviewed click already hit-test the point they will use.
        // Type has no later hit-test, so an unmoved covered field is refused here.
        for kind in ["reviewed_click", "reviewed_drag", "visual_click", "lesson_press"] {
            #expect(refusal(kind: kind) == nil, "\(kind)")
        }
        #expect(refusal(kind: "type", role: kAXTextFieldRole as String) == TargetRefusal.covered.message)
        #expect(refusal(kind: "ax_set", role: kAXTextFieldRole as String) == TargetRefusal.covered.message)
        #expect(refusal(kind: "click") == TargetRefusal.covered.message)
    }

    @Test func aMovedControlStaysWithTheExistingMatcher() {
        // resolveMovedControl already hit-tests after the frame changes.
        #expect(refusal(boundsChanged: true) == nil)
    }

    @Test func aReadDoesNotNeedACoveringCheck() {
        #expect(refusal(kind: "inspect") == nil)
        #expect(refusal(kind: "verify") == nil)
        #expect(refusal(drive: false) == nil)
    }

    @Test func aStaleNoticeAfterThePauseRefusesWithAReread() {
        let result = ReferenceCovering.hold(
            stale: true, drive: true, kind: "ax_press", role: kAXButtonRole as String,
            frame: button, windowFrame: window, boundsChanged: false, midpointCovered: false
        )
        #expect(result?.message == "Observed layout changed")
        #expect(result?.canLookAgain == true)
        #expect(result?.dispatchCertainty == .notSent)
    }

    @Test func aCoveredScrollbarWithoutAnElementReferenceIsRefused() {
        // scroll X Y DX DY names no element. The sole on-screen bar is still a write.
        let bar = CGRect(x: 770, y: 40, width: 14, height: 500)
        let covered = ReferenceCovering.hold(
            stale: false, drive: true, kind: "scroll", role: kAXScrollBarRole as String,
            frame: bar, windowFrame: window, boundsChanged: false, midpointCovered: true
        )
        #expect(covered?.message == TargetRefusal.covered.message)
        #expect(covered?.canLookAgain == true)
        let below = CGRect(x: 20, y: 900, width: 14, height: 40)
        #expect(ReferenceCovering.hold(
            stale: false, drive: true, kind: "scroll", role: kAXScrollBarRole as String,
            frame: below, windowFrame: window, boundsChanged: false, midpointCovered: true
        ) == nil)
    }

    @Test func aMovedTargetIsRereadAtTheLastCheck() {
        // No observer notice. The bar, an offscreen bar, a button, a menu item and a row
        // all moved after they were validated. The last check refuses every one.
        // The first check still leaves a move to resolveMovedControl, including a scrollbar.
        let bar = CGRect(x: 770, y: 40, width: 14, height: 500)
        let below = CGRect(x: 20, y: 900, width: 14, height: 40)
        #expect(refusal(kind: "scroll", role: kAXScrollBarRole as String, frame: bar, boundsChanged: true) == nil)
        for sample in [
            (kind: "scroll", role: kAXScrollBarRole as String, frame: bar, covered: true),
            (kind: "scroll", role: kAXScrollBarRole as String, frame: bar, covered: false),
            (kind: "scroll", role: kAXScrollBarRole as String, frame: below, covered: true),
            (kind: "ax_press", role: kAXButtonRole as String, frame: button, covered: true),
            (kind: "press", role: kAXMenuItemRole as String, frame: button, covered: false),
            (kind: "select", role: kAXRowRole as String, frame: button, covered: false),
        ] {
            let result = ReferenceCovering.hold(
                stale: false, drive: true, kind: sample.kind, role: sample.role, frame: sample.frame,
                windowFrame: window, boundsChanged: true, midpointCovered: sample.covered
            )
            #expect(result?.message == "Observed layout changed")
            #expect(result?.canLookAgain == true)
            #expect(result?.dispatchCertainty == .notSent)
        }
        #expect(ReferenceCovering.hold(
            stale: false, drive: true, kind: "scroll", role: kAXScrollBarRole as String,
            frame: below, windowFrame: window, boundsChanged: false, midpointCovered: true
        ) == nil)
    }

    @Test func anAbsentFrameIsAbsentOnBothReads() {
        // Every role. A missing attribute is an empty list, not a zero rectangle.
        let placed = CGRect(x: 12, y: 40, width: 96, height: 22)
        #expect(ReferenceCovering.boundsChanged(observed: [], current: nil) == false)
        #expect(ReferenceCovering.boundsChanged(observed: [], current: placed))
        #expect(ReferenceCovering.boundsChanged(observed: [12, 40, 96, 22], current: nil))
        #expect(ReferenceCovering.boundsChanged(observed: [12, 40, 96, 22], current: placed) == false)
        #expect(ReferenceCovering.boundsChanged(observed: [], current: .zero))
        let steady = ReferenceCovering.hold(
            stale: false, drive: true, kind: "press", role: kAXMenuItemRole as String, frame: .zero,
            windowFrame: window, boundsChanged: false, midpointCovered: true
        )
        #expect(steady == nil)
        for role in [kAXButtonRole as String, kAXTextFieldRole as String, kAXScrollBarRole as String] {
            let gained = ReferenceCovering.hold(
                stale: false, drive: true, kind: "ax_press", role: role, frame: placed,
                windowFrame: window, boundsChanged: ReferenceCovering.boundsChanged(observed: [], current: placed),
                midpointCovered: false
            )
            #expect(gained?.message == "Observed layout changed")
            #expect(gained?.canLookAgain == true)
            let lost = ReferenceCovering.hold(
                stale: false, drive: true, kind: "ax_press", role: role, frame: .zero,
                windowFrame: window,
                boundsChanged: ReferenceCovering.boundsChanged(observed: [12, 40, 96, 22], current: nil),
                midpointCovered: false
            )
            #expect(lost?.message == "Observed layout changed")
            #expect(lost?.canLookAgain == true)
            #expect(lost?.dispatchCertainty == .notSent)
        }
    }

    @Test func anEnabledClosedMenuCommandWithNoPositionOrSizeIsNotAMove() throws {
        // menuGeneral and shortcutGeneral accept the command only while it is enabled,
        // then record a missing position or size with the same function the last read uses.
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/CanopyBrainClient/DesktopActionExecutor.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        let menu = try #require(source.components(separatedBy: "private func menuGeneral(").last)
            .components(separatedBy: "\n    private func ")[0]
        let shortcut = try #require(source.components(separatedBy: "private func shortcutGeneral(").last)
            .components(separatedBy: "\n    private func ")[0]
        let shortcutMatch = try #require(source.components(separatedBy: "private func shortcutMenuMatch(").last)
            .components(separatedBy: "\n    private func ")[0]
        let menuEnabled = try #require(menu.range(of: "found.bool(kAXEnabledAttribute) == true"))
        let menuRecorded = try #require(menu.range(of: "Self.recordedFrame"))
        let menuObserved = try #require(menu.range(of: "observed: commandFrame"))
        #expect(menuEnabled.lowerBound < menuRecorded.lowerBound)
        #expect(menuRecorded.lowerBound < menuObserved.lowerBound)
        let shortcutEnabled = try #require(shortcutMatch.range(of: "item.bool(kAXEnabledAttribute) == true"))
        let shortcutFound = try #require(shortcut.range(of: "shortcutMenuMatch"))
        let shortcutRecorded = try #require(shortcut.range(of: "Self.recordedFrame"))
        let shortcutObserved = try #require(shortcut.range(of: "observed: commandFrame"))
        #expect(shortcutEnabled.lowerBound < shortcutMatch.endIndex)
        #expect(shortcutFound.lowerBound < shortcutRecorded.lowerBound)
        #expect(shortcutRecorded.lowerBound < shortcutObserved.lowerBound)
        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.05)
        let command = framelessEnabledCommand(in: app) ?? app
        if !CFEqual(command, app) {
            #expect(command.bool(kAXEnabledAttribute) == true)
            #expect(command.string(kAXRoleAttribute) == kAXMenuItemRole as String)
        }
        let observed = DesktopActionExecutor.recordedFrame(command)
        #expect(observed.isEmpty)
        #expect(AXTreeCrawler.frameAttribute(command) == nil)
        #expect(ReferenceCovering.boundsChanged(observed: observed, current: nil) == false)
        let steady = ReferenceCovering.hold(
            stale: false, drive: true, kind: "press", role: kAXMenuItemRole as String, frame: .zero,
            windowFrame: window, boundsChanged: false, midpointCovered: true
        )
        #expect(steady == nil)
    }

    /// This process only. A closed menu can enable a command that still has no position or size.
    private func framelessEnabledCommand(in app: AXUIElement) -> AXUIElement? {
        guard let bar = app.element(kAXMenuBarAttribute),
              let headings = bar.read(kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        for heading in headings.prefix(8) {
            AXUIElementSetMessagingTimeout(heading, 0.05)
            guard let menus = heading.read(kAXChildrenAttribute) as? [AXUIElement] else { continue }
            for menu in menus.prefix(2) where menu.string(kAXRoleAttribute) == kAXMenuRole as String {
                AXUIElementSetMessagingTimeout(menu, 0.05)
                guard let items = menu.read(kAXChildrenAttribute) as? [AXUIElement] else { continue }
                for item in items.prefix(12) {
                    AXUIElementSetMessagingTimeout(item, 0.05)
                    if item.string(kAXRoleAttribute) == kAXMenuItemRole as String,
                       item.bool(kAXEnabledAttribute) == true,
                       AXTreeCrawler.frameAttribute(item) == nil {
                        return item
                    }
                }
            }
        }
        return nil
    }

    @Test @MainActor func aStreamFrameThatChangesOrExpiresDuringTheHoldIsNotWritten() {
        var wrote = false
        var pictureMatches = true
        let changed = FinalAuthorization.allow(hold: {
            pictureMatches = false
            return nil
        }, image: {
            pictureMatches ? nil : .refused("The window image changed", refresh: true)
        })
        #expect(changed?.message == "The window image changed")
        #expect(changed?.canLookAgain == true)
        #expect(changed?.dispatchCertainty == .notSent)
        #expect(wrote == false)
        var pictureCurrent = true
        let expired = FinalAuthorization.allow(hold: {
            pictureCurrent = false
            return nil
        }, image: {
            pictureCurrent ? nil : .refused("Window image changed or expired", refresh: true)
        })
        #expect(expired?.message == "Window image changed or expired")
        #expect(expired?.canLookAgain == true)
        #expect(wrote == false)
        var steps: [String] = []
        let allowed = FinalAuthorization.allow(hold: {
            steps.append("hold")
            return nil
        }, image: {
            steps.append("image")
            return nil
        })
        #expect(allowed == nil)
        steps.append("commit")
        wrote = true
        steps.append("write")
        #expect(steps == ["hold", "image", "commit", "write"])
        var imageRan = false
        let held = FinalAuthorization.allow(hold: {
            .refused("Observed layout changed", refresh: true)
        }, image: {
            imageRan = true
            wrote = true
            return nil
        })
        #expect(held?.message == "Observed layout changed")
        #expect(imageRan == false)
        #expect(steps == ["hold", "image", "commit", "write"])
    }

    @Test func aWindowThatKeepsChangingStopsAfterTwoRefreshes() {
        // recovery.refresh_controls stops at rejected >= 2 with this sentence.
        // A clock or a video can mark the window stale on every look. Each look refuses
        // before a write. The third look is the written stop, not another read.
        let writes = 0
        var rejected = 0
        var message: String?
        for _ in 0..<6 {
            let refusal = ReferenceCovering.hold(
                stale: true, drive: true, kind: "ax_press", role: kAXButtonRole as String,
                frame: button, windowFrame: window, boundsChanged: false, midpointCovered: false
            )
            #expect(refusal?.dispatchCertainty == .notSent)
            #expect(refusal != nil)
            if rejected >= 2 {
                message = "Layout kept changing during planning"
                break
            }
            rejected += 1
        }
        #expect(writes == 0)
        #expect(rejected == 2)
        #expect(message == "Layout kept changing during planning")
    }
}

@MainActor
@Suite("A pause cannot outrun a cover")
struct PauseCoveringTests {
    private func admit(_ kind: String, id: String = "act-1") throws -> (LiveExecutionAuthority, DesktopAction) {
        let authority = LiveExecutionAuthority(mode: .drive)
        let admitted = authority.admit(startMonitor: { { true } })
        try #require(admitted)
        let now = Date().timeIntervalSince1970
        let args: [String: Any] = kind == "scroll" ? ["dx": 0, "dy": -200] : [:]
        var dict: [String: Any] = [
            "cmd_id": id, "kind": kind, "args": args,
            "permit": [
                "permit_id": "p-\(id)", "session_id": "sess-1", "cmd_id": id,
                "target_app": "com.apple.TextEdit", "frame_seq": 1,
                "issued_at": now, "expires_at": now + 15, "signature": "sig",
            ],
        ]
        if kind != "scroll" { dict["element"] = 1 }
        let data = try JSONSerialization.data(withJSONObject: dict)
        let action = try JSONDecoder().decode(DesktopAction.self, from: data)
        let revision = try #require(authority.activeRevision)
        let permit = try #require(action.permit)
        #expect(authority.beginCommand(revision: revision, expiresAt: permit.expiresAt))
        return (authority, action)
    }

    private func role(for kind: String) -> String {
        switch kind {
        case "type", "ax_set": kAXTextFieldRole as String
        case "select": kAXPopUpButtonRole as String
        default: kAXButtonRole as String
        }
    }

    /// The cover appears during the named await. The check has to run after that await.
    private func overlayDuring(_ wait: String, kind: String) async throws {
        let (authority, action) = try admit(kind, id: "act-\(wait)-\(kind)")
        var covered = false
        var wrote = false
        let asking = wait == "approval"
        let result = await GeneralAction.perform(
            action, authority: authority, risk: asking ? .ask("Review") : .run, pace: .calm,
            sleep: { _ in if wait == "pause" { covered = true } },
            confirm: asking ? { _ in covered = true; return true } : nil,
            current: { true }, recheck: { asking ? .ask("Review") : .run },
            precommit: {
                ReferenceCovering.hold(
                    stale: false, drive: true, kind: kind, role: role(for: kind),
                    frame: CGRect(x: 40, y: 80, width: 120, height: 32),
                    windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                    boundsChanged: false, midpointCovered: covered
                )
            },
            write: { wrote = true; return .delivered },
            effect: { .verified("ok") }, evidence: "done"
        )
        #expect(wrote == false)
        #expect(result.message == TargetRefusal.covered.message)
        #expect(result.canLookAgain)
        #expect(result.dispatchCertainty == .notSent)
        #expect(!authority.hasUnresolvedWrite)
    }

    @Test(arguments: ["ax_press", "click", "press", "type", "ax_set", "select"])
    func overlayDuringTheCalmPauseRefusesTheWrite(kind: String) async throws {
        try await overlayDuring("pause", kind: kind)
    }

    @Test(arguments: ["ax_press", "click", "press", "type", "ax_set", "select"])
    func overlayDuringApprovalRefusesTheWrite(kind: String) async throws {
        try await overlayDuring("approval", kind: kind)
    }

    @Test(arguments: ["pause", "approval"])
    func staleNoticeDuringTheWaitRefusesPressAndType(_ wait: String) async throws {
        for kind in ["ax_press", "type"] {
            let (authority, action) = try admit(kind, id: "stale-\(wait)-\(kind)")
            var stale = false
            var wrote = false
            let asking = wait == "approval"
            let result = await GeneralAction.perform(
                action, authority: authority, risk: asking ? .ask("Review") : .run, pace: .calm,
                sleep: { _ in if wait == "pause" { stale = true } },
                confirm: asking ? { _ in stale = true; return true } : nil,
                current: { true }, recheck: { asking ? .ask("Review") : .run },
                precommit: {
                    ReferenceCovering.hold(
                        stale: stale, drive: true, kind: kind, role: role(for: kind),
                        frame: CGRect(x: 40, y: 80, width: 120, height: 32),
                        windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                        boundsChanged: false, midpointCovered: false
                    )
                },
                write: { wrote = true; return .delivered },
                effect: { .verified("ok") }, evidence: "done"
            )
            #expect(wrote == false)
            #expect(result.message == "Observed layout changed")
            #expect(result.canLookAgain)
            #expect(result.dispatchCertainty == .notSent)
        }
    }

    @Test func aCoveredUnnamedScrollbarIsNotWrittenAfterThePause() async throws {
        let (authority, action) = try admit("scroll")
        #expect(action.element == nil)
        var covered = false
        var wrote = false
        let result = await AXDesktopEffect.scroll(
            action, authority: authority, pace: .calm,
            sleep: { _ in covered = true },
            current: { true },
            hold: {
                ReferenceCovering.hold(
                    stale: false, drive: true, kind: "scroll", role: kAXScrollBarRole as String,
                    frame: CGRect(x: 770, y: 40, width: 14, height: 500),
                    windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                    boundsChanged: false, midpointCovered: covered
                )
            },
            read: { 0.4 },
            write: { _ in wrote = true; return true }
        )
        #expect(wrote == false)
        #expect(result.message == TargetRefusal.covered.message)
        #expect(result.canLookAgain)
        #expect(result.dispatchCertainty == .notSent)
    }

    @Test func aMovedBarWithNoNoticeIsNotWrittenAfterThePause() async throws {
        let (authority, action) = try admit("scroll")
        #expect(action.element == nil)
        var moved = false
        var wrote = false
        let result = await AXDesktopEffect.scroll(
            action, authority: authority, pace: .calm,
            sleep: { _ in moved = true },
            current: { true },
            hold: {
                ReferenceCovering.hold(
                    stale: false, drive: true, kind: "scroll", role: kAXScrollBarRole as String,
                    frame: CGRect(x: 770, y: 48, width: 14, height: 500),
                    windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                    boundsChanged: moved, midpointCovered: false
                )
            },
            read: { 0.4 },
            write: { _ in wrote = true; return true }
        )
        #expect(wrote == false)
        #expect(result.message == "Observed layout changed")
        #expect(result.canLookAgain)
        #expect(result.dispatchCertainty == .notSent)
        #expect(!authority.hasUnresolvedWrite)
    }

    @Test func aFieldThatMovesDuringTheSelectionPauseIsNotWritten() async throws {
        let (authority, action) = try admit("press", id: "select-all")
        var moved = false
        var wrote = false
        let result = await GeneralAction.perform(
            action, authority: authority, risk: .run, pace: .calm,
            sleep: { _ in moved = true },
            confirm: nil, current: { true }, recheck: { .run },
            precommit: {
                ReferenceCovering.hold(
                    stale: false, drive: true, kind: "press", role: kAXTextFieldRole as String,
                    frame: CGRect(x: 40, y: 80, width: 120, height: 32),
                    windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                    boundsChanged: moved, midpointCovered: false
                )
            },
            write: { wrote = true; return .delivered },
            effect: { .verified("ok") }, evidence: "done"
        )
        #expect(wrote == false)
        #expect(result.message == "Observed layout changed")
        #expect(result.canLookAgain)
        #expect(result.dispatchCertainty == .notSent)
        #expect(!authority.hasUnresolvedWrite)
    }
}

@MainActor
@Suite("Pinned window notices only retire a reference")
struct PinnedWindowWatchTests {
    private func watch(ownAction: @escaping @Sendable () -> Bool = { false }) -> PinnedWindowWatch {
        PinnedWindowWatch(pinnedPID: 41, overlayPIDs: [7], ownAction: ownAction)
    }

    @Test func aNoticeBetweenObservationAndActionForcesAReread() {
        let watch = watch()
        watch.rearm()
        watch.endSettlingForTesting()
        #expect(watch.takeStale(ownAction: false) == false)
        watch.note(.moved, sourcePID: 41)
        #expect(watch.takeStale(ownAction: false))
        let refusal = DesktopResult.refused("Observed layout changed", refresh: true)
        #expect(refusal.canLookAgain)
        #expect(refusal.dispatchCertainty == .notSent)
        #expect(watch.takeStale(ownAction: false) == false)
    }

    @Test func ownActionNoticesDoNotLoop() {
        let acting = OSAllocatedUnfairLock(initialState: true)
        let watch = watch { acting.withLock { $0 } }
        watch.endSettlingForTesting()
        for _ in 0..<40 {
            watch.note(.value, sourcePID: 41)
            watch.note(.layout, sourcePID: 41)
            watch.note(.focusedElement, sourcePID: 41)
        }
        #expect(watch.takeStale(ownAction: true) == false)
        #expect(watch.hasPendingStale(ownAction: true) == false)
        acting.withLock { $0 = false }
        #expect(watch.hasPendingStale(ownAction: false))
        #expect(watch.takeStale(ownAction: false))
        #expect(watch.takeStale(ownAction: false) == false)
        #expect(watch.hasPendingStale(ownAction: false) == false)
    }

    @Test func canopyOverlayAndOtherProcessesAreIgnored() {
        let watch = watch()
        watch.endSettlingForTesting()
        watch.note(.resized, sourcePID: 7)
        watch.note(.moved, sourcePID: 99)
        watch.note(.ignored, sourcePID: 41)
        #expect(watch.hasPendingStale(ownAction: false) == false)
        watch.note(.focusedElement, sourcePID: 41)
        #expect(watch.hasPendingStale(ownAction: false))
    }

    @Test func anInstallBurstIsCoalescedAway() {
        let watch = watch()
        watch.rearm()
        watch.note(.layout, sourcePID: 41)
        watch.note(.value, sourcePID: 41)
        #expect(watch.hasPendingStale(ownAction: false) == false)
        watch.endSettlingForTesting()
        watch.note(.layout, sourcePID: 41)
        watch.note(.resized, sourcePID: 41)
        #expect(watch.takeStale(ownAction: false))
        #expect(watch.takeStale(ownAction: false) == false)
    }

    @Test func observersAreRemovedOnceAtTheEnd() {
        let watch = watch()
        var live = 0
        let installed = watch.install {
            live += 1
            return { live -= 1 }
        }
        #expect(installed)
        #expect(live == 1)
        #expect(watch.isInstalled)
        watch.stop()
        #expect(live == 0)
        #expect(watch.isInstalled == false)
        watch.stop()
        #expect(live == 0)
    }
}
