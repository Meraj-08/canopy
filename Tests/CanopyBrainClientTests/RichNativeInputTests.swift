import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
private final class FakeBackgroundSurfaceAdapter: BackgroundSurfaceAdapter {
    var targetIdentity: InputTargetIdentity?
    var modalOrObscured = false
    var scrollbars: [BackgroundScrollState] = []
    var editor: BackgroundEditorState?
    var menuBar: BackgroundMenuNode?
    var onStep: ((Int) -> Void)?
    private(set) var scrollWrites = 0
    private(set) var selectionWrites = 0
    private(set) var menuPresses = 0
    var toggleMenuInverseOnPress = true

    func currentTargetIdentity() -> InputTargetIdentity? { targetIdentity }
    func isTargetModalOrObscured() -> Bool { modalOrObscured }
    func readScrollbars() -> [BackgroundScrollState] { scrollbars }

    func setScrollbarValue(id: String, value: Double) -> Bool {
        guard let idx = scrollbars.firstIndex(where: { $0.id == id }) else { return false }
        let old = scrollbars[idx]
        scrollbars[idx] = BackgroundScrollState(
            id: old.id, orientation: old.orientation, minimum: old.minimum,
            maximum: old.maximum, value: value, enabled: old.enabled, isSecure: old.isSecure
        )
        scrollWrites += 1
        onStep?(scrollWrites)
        return true
    }

    func readFocusedEditor() -> BackgroundEditorState? { editor }

    func setEditorSelection(id: String, range: NSRange) -> Bool {
        guard let current = editor, current.id == id else { return false }
        editor = BackgroundEditorState(
            id: current.id, role: current.role, value: current.value, selectedRange: range,
            enabled: current.enabled, isSecure: current.isSecure, isFocusedInTargetWindow: current.isFocusedInTargetWindow
        )
        selectionWrites += 1
        return true
    }

    func readMenuBar() -> BackgroundMenuNode? { menuBar }

    func pressMenuItem(id: String) -> Bool {
        menuPresses += 1
        if toggleMenuInverseOnPress, let root = menuBar {
            menuBar = replaceTitle(in: root, targetID: id)
        }
        return true
    }

    private func replaceTitle(in node: BackgroundMenuNode, targetID: String) -> BackgroundMenuNode {
        if node.id == targetID, let inverse = node.inverseTitle {
            return BackgroundMenuNode(
                id: node.id, title: inverse, role: node.role, enabled: node.enabled,
                isSecure: node.isSecure, inverseTitle: node.title, children: node.children
            )
        }
        return BackgroundMenuNode(
            id: node.id, title: node.title, role: node.role, enabled: node.enabled,
            isSecure: node.isSecure, inverseTitle: node.inverseTitle,
            children: node.children.map { replaceTitle(in: $0, targetID: targetID) }
        )
    }
}

@MainActor
@Suite("Bounded target-bound native input primitives (Drive & Background)")
struct RichNativeInputTests {
    private let validBounds = CGRect(x: 100, y: 80, width: 800, height: 600)
    private var validTarget: InputTargetIdentity {
        InputTargetIdentity(
            bundleID: "com.apple.TextEdit",
            pid: 4242,
            windowID: 777,
            windowBounds: validBounds,
            documentPath: "/tmp/canopy-notes/draft.txt",
            requireDocumentIdentity: true,
            displayID: 1,
            captureGeneration: 5
        )
    }

    @Test func strictTargetIdentityRejectsProcessOnlyAndDocumentOrWindowDrift() {
        let processOnly = InputTargetIdentity(
            bundleID: "com.apple.TextEdit",
            pid: 4242,
            windowID: 0,
            windowBounds: validBounds
        )
        #expect(!processOnly.hasStrictIdentity)
        if case .processOnlyFallbackForbidden = validTarget.validateMatch(against: processOnly) {} else {
            Issue.record("Expected processOnlyFallbackForbidden when windowID == 0")
        }

        let missingDoc = InputTargetIdentity(
            bundleID: "com.apple.TextEdit",
            pid: 4242,
            windowID: 777,
            windowBounds: validBounds,
            documentPath: nil,
            requireDocumentIdentity: true
        )
        #expect(!missingDoc.hasStrictIdentity)

        let wrongWindow = InputTargetIdentity(
            bundleID: "com.apple.TextEdit",
            pid: 4242,
            windowID: 888,
            windowBounds: validBounds,
            documentPath: "/tmp/canopy-notes/draft.txt",
            requireDocumentIdentity: true,
            displayID: 1,
            captureGeneration: 5
        )
        if case .windowIdentityMismatch = validTarget.validateMatch(against: wrongWindow) {} else {
            Issue.record("Expected windowIdentityMismatch")
        }

        let wrongDocument = InputTargetIdentity(
            bundleID: "com.apple.TextEdit",
            pid: 4242,
            windowID: 777,
            windowBounds: validBounds,
            documentPath: "/tmp/canopy-notes/other.txt",
            requireDocumentIdentity: true,
            displayID: 1,
            captureGeneration: 5
        )
        if case .documentIdentityMismatch = validTarget.validateMatch(against: wrongDocument) {} else {
            Issue.record("Expected documentIdentityMismatch")
        }
    }

    @Test func boundsValidationBlocksExtremeScrollDragChordsAndMenuPaths() {
        // Out-of-range scroll deltas & off-window anchor points
        #expect((try? SmoothScrollRequest(target: validTarget, dy: 5000).validate().get()) == nil)
        #expect((try? SmoothScrollRequest(target: validTarget, dy: 0).validate().get()) == nil)
        #expect((try? SmoothScrollRequest(target: validTarget, dy: 200, steps: 200).validate().get()) == nil)
        #expect((try? SmoothScrollRequest(target: validTarget, dy: 200, anchorPoint: CGPoint(x: 20, y: 20)).validate().get()) == nil)

        // Exact eased sum for pixel scroll and fractional scrollbar scroll
        let pixelSteps = SmoothScrollRequest.stepDeltas(dx: 0, dy: -320, steps: 12, roundToIntegers: true)
        #expect(pixelSteps.count == 12)
        #expect(pixelSteps.map(\.dy).reduce(0, +) == -320)

        let fracSteps = SmoothScrollRequest.stepDeltas(dx: 0, dy: -0.25, steps: 10, roundToIntegers: false)
        #expect(fracSteps.count == 10)
        #expect(abs(fracSteps.map(\.dy).reduce(0, +) - (-0.25)) < 1e-9)
        #expect(fracSteps.allSatisfy { $0.dy < 0 })

        // Drag outside source/dest bounds or non-left button rejected
        #expect((try? DragAndDropRequest(
            sourceTarget: validTarget,
            startPoint: CGPoint(x: 10, y: 10),
            endPoint: CGPoint(x: 300, y: 300)
        ).validate().get()) == nil)
        #expect((try? DragAndDropRequest(
            sourceTarget: validTarget,
            startPoint: CGPoint(x: 200, y: 200),
            endPoint: CGPoint(x: 400, y: 400),
            button: "right"
        ).validate().get()) == nil)

        // Destructive key chords & unbounded repeats rejected
        for badChord in ["cmd+q", "cmd+w", "cmd+backspace", "cmd+shift+delete", "invalid+xyz"] {
            #expect((try? KeyChordRequest(target: validTarget, chord: badChord).validate().get()) == nil)
        }
        #expect((try? KeyChordRequest(target: validTarget, chord: "left", repeatCount: 21).validate().get()) == nil)

        // Menu depth bounds & destructive menu items rejected
        #expect((try? MenuPathRequest(target: validTarget, path: ["View"]).validate().get()) == nil)
        #expect((try? MenuPathRequest(target: validTarget, path: ["A", "B", "C", "D", "E", "F"]).validate().get()) == nil)
        #expect((try? MenuPathRequest(target: validTarget, path: ["File", "Quit TextEdit"]).validate().get()) == nil)
        #expect((try? MenuPathRequest(target: validTarget, path: ["View", "Show Sidebar"]).validate().get()) != nil)
    }

    @Test(arguments: [false, true])
    func driveDriverExecutesTaggedPrimitivesAndReleasesHeldInputsOnMidDragRevocation(correction: Bool) async throws {
        let transport = RecordingEventTransport(initialCursor: CGPoint(x: 150, y: 150))
        let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0)
        let authority = LiveExecutionAuthority(mode: .drive)
        let detector = HumanTakeoverDetector(revoking: authority)
        detector.arm()
        #expect(authority.admit { { detector.isArmed } })

        let target = validTarget

        // 1. Smooth scroll stamps CANOPY magic tag and sends exact total delta
        let scrollOutcome = await driver.smoothScroll(
            SmoothScrollRequest(target: target, dy: -240, steps: 6, durationMs: 120),
            authority: authority,
            verifyTarget: { target }
        )
        #expect(scrollOutcome.ok && !scrollOutcome.verified && scrollOutcome.dispatchCertainty == .dispatched && scrollOutcome.stepsExecuted == 6)
        let scrollEvents = transport.events.compactMap { record -> Int32? in
            if case .scrollWheel(_, let dy, _, let tag) = record {
                #expect(tag == LiveCGEventDriver.defaultMagicTag)
                return dy
            }
            return nil
        }
        #expect(scrollEvents.count == 6)
        #expect(scrollEvents.reduce(0, +) == -240)

        // 2. Key-chord shortcut stamps magic tag and validates target
        transport.clear()
        let chordOutcome = await driver.sendTargetChord(
            KeyChordRequest(target: target, chord: "cmd+k", repeatCount: 1),
            authority: authority,
            verifyTarget: { target }
        )
        #expect(chordOutcome.ok && !chordOutcome.verified)
        try #require(transport.events.count == 2)
        if case .keyDown(40, _, let tag) = transport.events[0],
           case .keyUp(40, _, let upTag) = transport.events[1] {
            #expect(tag == LiveCGEventDriver.defaultMagicTag)
            #expect(upTag == LiveCGEventDriver.defaultMagicTag)
        } else {
            Issue.record("Expected keyDown/keyUp for cmd+k")
        }

        // 3. Drive menu-path traversal succeeds with strict identity check
        let driveMenu = BackgroundMenuNode(
            id: "bar", title: "MenuBar", role: "AXMenuBar",
            children: [
                BackgroundMenuNode(
                    id: "file", title: "File", role: "AXMenuBarItem",
                    children: [
                        BackgroundMenuNode(id: "new", title: "New Document", role: "AXMenuItem")
                    ]
                )
            ]
        )
        let menuOutcome = await driver.traverseMenuPath(
            MenuPathRequest(target: target, path: ["File", "New Document"]),
            menuTree: driveMenu,
            authority: authority,
            verifyTarget: { target },
            invokeLeaf: { $0.id == "new" }
        )
        #expect(menuOutcome.ok && !menuOutcome.verified)

        // 4. Drag-and-drop interrupted mid-drag by authority revocation MUST emit mouseUp immediately
        transport.clear()
        var dragCount = 0
        transport.onPost = { record, _ in
            switch record {
            case .mouseDragged, .mouseDraggedModified:
                dragCount += 1
                if dragCount == 2 {
                    if correction { authority.received(.taskPausing) }
                    else { authority.revoke() }
                }
            default: break
            }
        }
        let dragRequest = DragAndDropRequest(
            sourceTarget: target,
            startPoint: CGPoint(x: 180, y: 180),
            endPoint: CGPoint(x: 700, y: 500),
            modifiers: correction ? ["shift"] : [],
            speed: .calm,
            maxSteps: 20
        )
        let dragOutcome = await driver.dragAndDrop(
            dragRequest,
            authority: authority,
            verifySourceTarget: { target }
        )
        #expect(!dragOutcome.ok && !dragOutcome.verified)
        #expect(dragOutcome.error == .authorityRevoked)
        #expect(dragOutcome.releasedHeldInputs == (correction ? 2 : 1))
        #expect(dragOutcome.dispatchCertainty == .possiblySent)
        #expect(dragCount == 2)
        #expect(driver.releaseAllHeldInputs() == 0)
        if case .mouseUp("left", _, _, _) = transport.events.last {} else {
            Issue.record("Expected emergency mouseUp at end of aborted drag")
        }

        // 5. Drag-and-drop mid-drag window swap MUST also release held button immediately
        let authority2 = LiveExecutionAuthority(mode: .drive)
        let detector2 = HumanTakeoverDetector(revoking: authority2)
        detector2.arm()
        #expect(authority2.admit { { detector2.isArmed } })
        transport.clear()
        var liveSource = target
        var dragSteps2 = 0
        transport.onPost = { record, _ in
            switch record {
            case .mouseDragged, .mouseDraggedModified:
                dragSteps2 += 1
                if dragSteps2 == 1 {
                    liveSource = InputTargetIdentity(
                        bundleID: "com.apple.TextEdit",
                        pid: 4242,
                        windowID: 999,
                        windowBounds: self.validBounds,
                        documentPath: "/tmp/canopy-notes/draft.txt",
                        requireDocumentIdentity: true
                    )
                }
            default: break
            }
        }
        let driftOutcome = await driver.dragAndDrop(
            dragRequest,
            authority: authority2,
            verifySourceTarget: { liveSource }
        )
        #expect(!driftOutcome.ok && driftOutcome.releasedHeldInputs == (correction ? 2 : 1))
        if case .windowIdentityMismatch = driftOutcome.error {} else {
            Issue.record("Expected windowIdentityMismatch when window swapped mid-drag")
        }
        if case .mouseUp("left", _, _, _) = transport.events.last {} else {
            Issue.record("Expected emergency mouseUp after mid-drag window swap")
        }
    }

    @Test func backgroundExecutorRequiresStrictIdentityAndBlocksDragAndProcessOnlyFallback() async {
        let authority = LiveExecutionAuthority(mode: .background)
        #expect(authority.admit(detector: nil))
        let executor = BackgroundExecutor(mode: .background, authority: authority, stepSleepMs: 0)
        let adapter = FakeBackgroundSurfaceAdapter()
        let target = validTarget
        adapter.targetIdentity = target
        adapter.scrollbars = [BackgroundScrollState(id: "sb-1", orientation: "vertical", value: 0.2)]
        adapter.editor = BackgroundEditorState(
            id: "ed-1",
            role: "AXTextArea",
            value: "Bengaluru to Mysuru trains",
            selectedRange: NSRange(location: 0, length: 0)
        )
        adapter.menuBar = BackgroundMenuNode(
            id: "bar",
            title: "MenuBar",
            role: "AXMenuBar",
            children: [
                BackgroundMenuNode(
                    id: "view-item",
                    title: "View",
                    role: "AXMenuBarItem",
                    children: [
                        BackgroundMenuNode(
                            id: "view-menu",
                            title: "View",
                            role: "AXMenu",
                            children: [
                                BackgroundMenuNode(
                                    id: "show-sidebar",
                                    title: "Show Sidebar",
                                    role: "AXMenuItem",
                                    inverseTitle: "Hide Sidebar"
                                ),
                                BackgroundMenuNode(
                                    id: "zoom-sub",
                                    title: "Zoom",
                                    role: "AXMenuItem",
                                    children: [
                                        BackgroundMenuNode(
                                            id: "zoom-menu",
                                            title: "Zoom",
                                            role: "AXMenu",
                                            children: [
                                                BackgroundMenuNode(id: "actual-size", title: "Actual Size", role: "AXMenuItem")
                                            ]
                                        )
                                    ]
                                )
                            ]
                        )
                    ]
                )
            ]
        )

        // 1. Background smooth scroll verifies independent readback
        let scrollRes = await executor.performSmoothScroll(
            SmoothScrollRequest(target: target, dy: -400, steps: 5, durationMs: 100),
            adapter: adapter
        )
        #expect(scrollRes.ok && scrollRes.verified && scrollRes.stepsExecuted == 5)
        #expect(adapter.scrollbars[0].value > 0.2)
        #expect(!authority.hasUnresolvedWrite)

        // 2. Background pointer drag-and-drop is strictly refused
        let dragRes = await executor.performDragAndDrop(
            DragAndDropRequest(sourceTarget: target, startPoint: CGPoint(x: 200, y: 200), endPoint: CGPoint(x: 400, y: 400)),
            adapter: adapter
        )
        #expect(!dragRes.ok && dragRes.dispatchCertainty == .notSent)
        if case .requiresDriveMode = dragRes.error {} else {
            Issue.record("Expected requiresDriveMode for Background drag-and-drop")
        }

        // 3. Background semantic AX selection shortcut succeeds, while arbitrary CGEvent chord is refused
        let selectAll = await executor.performKeyChord(
            KeyChordRequest(target: target, chord: "cmd+a"),
            adapter: adapter
        )
        #expect(selectAll.ok && selectAll.verified)
        #expect(adapter.editor?.selectedRange == NSRange(location: 0, length: "Bengaluru to Mysuru trains".utf16.count))

        let arbitraryShortcut = await executor.performKeyChord(
            KeyChordRequest(target: target, chord: "cmd+k"),
            adapter: adapter
        )
        #expect(!arbitraryShortcut.ok && arbitraryShortcut.dispatchCertainty == .notSent)
        if case .requiresDriveMode = arbitraryShortcut.error {} else {
            Issue.record("Expected requiresDriveMode for arbitrary shortcut in Background")
        }

        // 4. Menu path traversal (2-level with inverse verification and 3-level nested submenu)
        let toggleMenu = await executor.performMenuPath(
            MenuPathRequest(target: target, path: ["View", "Show Sidebar"]),
            adapter: adapter
        )
        #expect(toggleMenu.ok && toggleMenu.verified)

        let nestedMenu = await executor.performMenuPath(
            MenuPathRequest(target: target, path: ["View", "Zoom", "Actual Size"]),
            adapter: adapter
        )
        #expect(nestedMenu.ok && nestedMenu.verified)

        // 5. Process-only fallback (windowID == 0 or changed document) is strictly rejected with zero writes
        let beforeWrites = adapter.scrollWrites
        adapter.targetIdentity = InputTargetIdentity(
            bundleID: "com.apple.TextEdit",
            pid: 4242,
            windowID: 0,
            windowBounds: validBounds,
            documentPath: "/tmp/canopy-notes/draft.txt",
            requireDocumentIdentity: true
        )
        let processOnlyRefusal = await executor.performSmoothScroll(
            SmoothScrollRequest(target: target, dy: -200, steps: 4),
            adapter: adapter
        )
        #expect(!processOnlyRefusal.ok && processOnlyRefusal.dispatchCertainty == .notSent)
        if case .processOnlyFallbackForbidden = processOnlyRefusal.error {} else {
            Issue.record("Expected processOnlyFallbackForbidden")
        }
        #expect(adapter.scrollWrites == beforeWrites)

        // 6. Mid-scroll document swap aborts before completing remaining steps
        adapter.targetIdentity = target
        let writesBeforeSwap = adapter.scrollWrites
        adapter.onStep = { total in
            if total == writesBeforeSwap + 2 {
                adapter.targetIdentity = InputTargetIdentity(
                    bundleID: "com.apple.TextEdit",
                    pid: 4242,
                    windowID: 777,
                    windowBounds: self.validBounds,
                    documentPath: "/tmp/canopy-notes/other.txt",
                    requireDocumentIdentity: true,
                    displayID: 1,
                    captureGeneration: 5
                )
            }
        }
        let swapAbort = await executor.performSmoothScroll(
            SmoothScrollRequest(target: target, dy: -200, steps: 6),
            adapter: adapter
        )
        #expect(!swapAbort.ok && swapAbort.stepsExecuted == 2)
        #expect(authority.hasUnresolvedWrite)
        if case .documentIdentityMismatch = swapAbort.error {} else {
            Issue.record("Expected documentIdentityMismatch mid-scroll")
        }

        // Reset authority in .background mode for remaining menu/modal refusal checks
        let authority2 = LiveExecutionAuthority(mode: .background)
        #expect(authority2.admit(detector: nil))
        let executor2 = BackgroundExecutor(mode: .background, authority: authority2, stepSleepMs: 0)

        // 7. Ambiguous, disabled, secure, and cyclic menus are rejected safely
        adapter.targetIdentity = target
        let dupMenu = BackgroundMenuNode(
            id: "bar", title: "MenuBar", role: "AXMenuBar",
            children: [
                BackgroundMenuNode(
                    id: "view", title: "View", role: "AXMenuBarItem",
                    children: [
                        BackgroundMenuNode(id: "a1", title: "Zoom", role: "AXMenuItem"),
                        BackgroundMenuNode(id: "a2", title: "Zoom", role: "AXMenuItem"),
                        BackgroundMenuNode(id: "dis", title: "Disabled Item", role: "AXMenuItem", enabled: false),
                        BackgroundMenuNode(id: "sec", title: "Show Password", role: "AXMenuItem", isSecure: true),
                        BackgroundMenuNode(
                            id: "bar", title: "Loop", role: "AXMenuItem",
                            children: [BackgroundMenuNode(id: "leaf", title: "Target", role: "AXMenuItem")]
                        )
                    ]
                )
            ]
        )
        adapter.menuBar = dupMenu
        let ambigMenu = await executor2.performMenuPath(MenuPathRequest(target: target, path: ["View", "Zoom"]), adapter: adapter)
        if case .ambiguousControl = ambigMenu.error {} else {
            Issue.record("Expected ambiguousControl for duplicate menu title")
        }
        let disabledMenu = await executor2.performMenuPath(MenuPathRequest(target: target, path: ["View", "Disabled Item"]), adapter: adapter)
        if case .unsupportedControl = disabledMenu.error {} else {
            Issue.record("Expected unsupportedControl for disabled menu item")
        }
        let secureMenu = await executor2.performMenuPath(MenuPathRequest(target: target, path: ["View", "Show Password"]), adapter: adapter)
        if case .modalOrSecureBlocked = secureMenu.error {} else {
            Issue.record("Expected modalOrSecureBlocked for secure menu item")
        }
        let cycleMenu = await executor2.performMenuPath(MenuPathRequest(target: target, path: ["View", "Loop", "Target"]), adapter: adapter)
        if case .invalidBounds = cycleMenu.error {} else {
            Issue.record("Expected cycle detection error for repeated menu node ID")
        }

        // Modal sheet blocks Background execution cleanly with notSent
        adapter.modalOrObscured = true
        let modalBlocked = await executor2.performKeyChord(KeyChordRequest(target: target, chord: "cmd+a"), adapter: adapter)
        #expect(!modalBlocked.ok && modalBlocked.dispatchCertainty == .notSent)
        if case .modalOrSecureBlocked = modalBlocked.error {} else {
            Issue.record("Expected modalOrSecureBlocked when sheet/modal is open")
        }
    }
}
