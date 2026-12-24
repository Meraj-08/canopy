import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Multidisplay window placement")
struct WindowExecutionTests {
    private let main = WindowDisplay(
        cocoaBounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visible: CGRect(x: 0, y: 50, width: 1440, height: 825), primaryTop: 900)
    private let aboveLeft = WindowDisplay(
        cocoaBounds: CGRect(x: -1920, y: 200, width: 1920, height: 1080),
        visible: CGRect(x: -1860, y: 200, width: 1860, height: 1040), primaryTop: 900)
    private let initial = CGRect(x: 100, y: 80, width: 800, height: 600)

    private func resolve(_ value: String) -> CGRect? {
        WindowDisplay.destination(value, window: initial, displays: [main, aboveLeft])
    }

    @Test func picksUsableAlternativeBeforeFallingBackToSource() {
        let narrow = WindowDisplay(
            cocoaBounds: CGRect(x: 1440, y: 0, width: 800, height: 900),
            visible: CGRect(x: 1520, y: 0, width: 720, height: 865), primaryTop: 900)
        let short = WindowDisplay(
            cocoaBounds: CGRect(x: 2240, y: 0, width: 960, height: 540),
            visible: CGRect(x: 2240, y: 0, width: 960, height: 519), primaryTop: 900)
        let minimum = CGSize(width: 740, height: 520)
        let layout = [main, narrow, short, aboveLeft]
        #expect(main.workAreaPreferringAnotherDisplay(in: layout, minimum: minimum) == aboveLeft.workArea)
        #expect(main.workAreaPreferringAnotherDisplay(in: [main, narrow, short], minimum: minimum) == main.workArea)
        #expect(narrow.workAreaPreferringAnotherDisplay(in: [narrow, short], minimum: minimum) == nil)
    }

    @Test func namedDisplayUsesItsOwnDockAndMenuBar() {
        #expect(main.workArea == CGRect(x: 0, y: 25, width: 1440, height: 825))
        #expect(aboveLeft.workArea == CGRect(x: -1860, y: -340, width: 1860, height: 1040))
        #expect(resolve("left on display 2") == CGRect(x: -1860, y: -340, width: 930, height: 1040))
        #expect(resolve("top right on display 2") == CGRect(x: -930, y: -340, width: 930, height: 520))
        #expect(resolve("maximize on display 1") == main.workArea)
        #expect(resolve("maximize") == main.workArea)
        #expect(resolve("center on display 2") == CGRect(x: -1330, y: -120, width: 800, height: 600))
    }

    @Test func exactFrameIsGlobalAndNeverClamped() {
        #expect(resolve("frame -950 -310 750 550") == CGRect(x: -950, y: -310, width: 750, height: 550))
        #expect(resolve("frame 0 25 1440 825") == main.workArea)
        #expect(resolve("frame 100 80 800 600") == initial)
        #expect(resolve("frame 20 25 160 100") != nil)
    }

    @Test func refuseInvalidPlacement() {
        let invalid = [
            "", "left on display 0", "right on display 3", "center on display -1",
            "left on display 2 extra", "left on display 1.5", "display 1", "frame",
            "frame -400 80 800 600", "frame 20 30 2000 700", "frame 20 20 500 300",
            "frame 300 30 -400 400", "frame 10 25 5 300", "frame 10 25 400 0",
            "frame 50 50 500", "frame 50 50 500 500 trailing", "frame nan 50 500 500",
            "frame 9999999999999999999999999 40 500 500", "left on display 999999999999999999999"
        ]
        for request in invalid {
            #expect(resolve(request) == nil, "Unexpectedly accepted \(request)")
        }
        #expect(WindowDisplay.destination("left", window: initial, displays: []) == nil)
    }

    @Test func disconnectedMonitorBlocksUndo() {
        let original = CGRect(x: -1000, y: -150, width: 600, height: 400)
        #expect(WindowDisplay.canRestore(original, displays: [main, aboveLeft]))
        #expect(!WindowDisplay.canRestore(original, displays: [main]))
        #expect(!WindowDisplay.canRestore(original, displays: []))
        #expect(!WindowDisplay.canRestore(initial.offsetBy(dx: 0, dy: -80), displays: [main]))
    }

    @Test @MainActor func undoRequiresExactSessionWindowProcessAndPlacement() {
        // Construct handles only. No calls into the accessibility server or other apps.
        let window = AXUIElementCreateApplication(getpid())
        let different = AXUIElementCreateSystemWide()
        let history = WindowHistory()
        let bundle = "com.example.test"
        let frame = main.workArea
        let launchedAt = Date(timeIntervalSince1970: 100)
        let change = WindowHistory.Change(originID: "placement", sessionID: "test", window: window, pid: getpid(), bundle: bundle,
                                          original: initial, applied: frame, launchedAt: launchedAt, windowID: 42)
        history.record(change)
        func pending(_ history: WindowHistory, _ target: AXUIElement? = nil, pid: pid_t = getpid(),
                     app: String? = nil, geometry: CGRect? = nil, launch: Date? = nil,
                     windowID: UInt32 = 42) -> WindowHistory.Change? {
            history.pending(originID: "placement", sessionID: "test", window: target ?? window, pid: pid, bundle: app ?? bundle,
                            frame: geometry ?? frame, launchedAt: launch ?? launchedAt, windowID: windowID)
        }
        #expect(pending(history, different) == nil)
        #expect(pending(history, pid: 0) == nil)
        #expect(pending(history, app: "*") == nil)
        #expect(pending(history, geometry: initial) == nil)
        #expect(pending(history, launch: launchedAt.addingTimeInterval(1)) == nil)
        #expect(pending(history, windowID: 43) == nil)
        #expect(pending(WindowHistory()) == nil)
        #expect(pending(history)?.original == initial)
        history.restored()
        #expect(pending(history) == nil)
    }

    @Test @MainActor func onlyOneWindowOperationCanBeInFlight() {
        let history = WindowHistory()
        #expect(history.begin())
        #expect(!history.begin())
        history.finish()
        #expect(history.begin())
        history.finish()
    }

    @Test @MainActor func crossSessionHistoriesAndDisplayReorderRemainIsolated() {
        let reordered = WindowDisplay.destination("left on display 2", window: initial, displays: [aboveLeft, main])
        #expect(reordered == CGRect(x: 0, y: 25, width: 720, height: 825))
        #expect(WindowDisplay.canRestore(CGRect(x: -1000, y: -150, width: 600, height: 400), displays: [aboveLeft, main]))

        let window = AXUIElementCreateApplication(getpid())
        let context = WindowHistory.Context(displays: [main, aboveLeft], focusedWindow: window)
        let sessionA = WindowHistory(capture: { context })
        let sessionB = WindowHistory(capture: { context })
        let bundle = "com.example.test"
        let applied = main.workArea
        let origin = "placement-a"
        sessionA.record(.init(originID: origin, sessionID: "a", window: window, pid: getpid(),
                              bundle: bundle, original: initial, applied: applied))

        #expect(sessionA.begin())
        #expect(sessionB.pending(originID: origin, sessionID: "b", window: window, pid: getpid(),
                                 bundle: bundle, frame: applied) == nil)
        #expect(sessionB.begin())
        sessionB.finish()
        sessionA.finish()

        sessionB.restored()
        #expect(sessionA.pending(originID: origin, sessionID: "b", window: window, pid: getpid(),
                                 bundle: bundle, frame: applied) == nil)
        #expect(sessionA.pending(originID: origin, sessionID: "a", window: window, pid: getpid(),
                                 bundle: bundle, frame: applied)?.original == initial)
        sessionA.restored()
        #expect(sessionA.pending(originID: origin, sessionID: "a", window: window, pid: getpid(),
                                 bundle: bundle, frame: applied) == nil)
    }
}
