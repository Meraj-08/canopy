import CoreGraphics
import Foundation
import Testing
@testable import CanopyDesktop

struct WindowInspectionTests {
    private let bounds = CGRect(x: -1200, y: 42, width: 700, height: 430)

    private func row(_ number: CGWindowID, owner: pid_t = 42, layer: Int = 0,
                     alpha: Double = 1, onScreen: Bool = true) -> [String: Any] {
        [
            kCGWindowOwnerPID as String: owner,
            kCGWindowNumber as String: number,
            kCGWindowLayer as String: layer,
            kCGWindowBounds as String: bounds.dictionaryRepresentation,
            kCGWindowAlpha as String: alpha,
            kCGWindowIsOnscreen as String: onScreen,
            kCGWindowName as String: "Do not disclose",
        ]
    }

    @Test func usesZOrderForOneAppOnly() throws {
        let windows = [row(8, owner: 10), row(7, layer: 1), row(6, alpha: 0),
                       row(5, onScreen: false), row(4), row(3)]
        let first = try #require(WindowInspection.firstVisible(in: windows, pid: 42))
        #expect(first.number == 4)
        #expect(first.bounds == bounds)
        #expect(WindowInspection.firstVisible(in: windows, pid: 22) == nil)
        #expect(first != WindowInspection.firstVisible(in: [row(3)], pid: 42))
    }

    @Test func rejectsIncompleteAndInvalidBounds() {
        var incomplete = row(1)
        incomplete.removeValue(forKey: kCGWindowBounds as String)
        #expect(WindowInspection.firstVisible(in: [incomplete, row(0)], pid: 42) == nil)
        for rect in [CGRect.zero, .infinite, .null, CGRect(x: 1, y: 1, width: -1, height: 10),
                     CGRect(x: CGFloat.nan, y: 2, width: 3, height: 4)] {
            #expect(!WindowInspection.valid(rect))
        }
    }

    @Test func evidenceReportsOnlyAppGeometryAndFocusConfidence() {
        #expect(WindowInspection.summary(.textEdit, bounds: bounds, focused: false) ==
                "TextEdit · front visible window (focus unconfirmed) · 700 × 430 pt at (-1200, 42)")
        #expect(WindowInspection.summary(.calculator, bounds: bounds, focused: true) ==
                "Calculator · focused window · 700 × 430 pt at (-1200, 42)")
    }

    @Test @MainActor func cancellationBeforeInspection() async {
        let task = Task { @MainActor in try await WindowInspection.inspect(.calculator) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

extension WindowInspectionTests {
    @Test func animationAndWindowReplacementRestartTheStabilityCheck() {
        var samples = WindowInspection.StableGeometry()
        let first = WindowInspection.VisibleWindow(number: 5, bounds: bounds)
        let next = WindowInspection.VisibleWindow(number: 6, bounds: bounds)
        let moved = WindowInspection.VisibleWindow(number: 6, bounds: bounds.offsetBy(dx: 5, dy: 0))
        for item in [first, first, next, next, moved, nil, moved, moved] {
            let observed = samples.record(item)
            #expect(observed == nil)
        }
        let stable = samples.record(moved)
        #expect(stable == moved.bounds)
    }

    @Test func inspectionDoesNotCrossWorkspaceBoundaries() throws {
        #expect(try WorkflowPlan.parse("Open Calculator\nInspect it") == [.open(.calculator, nil), .inspect(.calculator)])
        #expect(throws: WorkflowPlan.Failure.self) {
            try WorkflowPlan.parse("Open Safari and create a poster and inspect it")
        }
    }
}

extension WindowInspectionTests {
    @Test func staleObservationRejectsContextChangesEvenWhenWindowBoundsMatch() throws {
        let initialApp = NativeObservationFreshness.Process(
            pid: 42, bundle: "com.apple.TextEdit", launchDate: Date(timeIntervalSince1970: 10))
        let left = NativeObservationFreshness.Display(
            id: 1, bounds: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
            pixelWidth: 1920, pixelHeight: 1080, rotation: 0, isMain: false)
        let main = NativeObservationFreshness.Display(
            id: 2, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            pixelWidth: 3840, pixelHeight: 2160, rotation: 0, isMain: true)

        func stamp(_ app: NativeObservationFreshness.Process, id: CGWindowID = 5, focused: Bool = true,
                   displays: [NativeObservationFreshness.Display]) -> NativeObservationFreshness? {
            NativeObservationFreshness(process: app, windowID: id, bounds: bounds, focusVerified: focused,
                                      displays: displays)
        }
        let original = try #require(stamp(initialApp, displays: [left, main]))
        #expect(original.matches(stamp(initialApp, displays: [main, left])))
        #expect(!original.matches(stamp(initialApp, id: 6, displays: [left, main])))
        #expect(!original.matches(stamp(initialApp, focused: false, displays: [left, main])))
        #expect(!original.matches(stamp(.init(pid: 44, bundle: initialApp.bundle, launchDate: initialApp.launchDate),
                                        displays: [left, main])))
        #expect(!original.matches(stamp(.init(pid: 42, bundle: initialApp.bundle,
                                              launchDate: Date(timeIntervalSince1970: 11)), displays: [left, main])))
        #expect(!original.matches(stamp(initialApp, displays: [main])))
        #expect(!original.matches(stamp(initialApp, displays: [left, left, main])))
        #expect(!original.matches(nil))

        let rearranged = NativeObservationFreshness.Display(
            id: 1, bounds: left.bounds.offsetBy(dx: 3840, dy: 0),
            pixelWidth: left.pixelWidth, pixelHeight: left.pixelHeight, rotation: 0, isMain: false)
        #expect(!original.matches(stamp(initialApp, displays: [main, rearranged])))

        let scaled = NativeObservationFreshness.Display(
            id: 2, bounds: main.bounds, pixelWidth: 1920, pixelHeight: 1080, rotation: 0, isMain: true)
        #expect(!original.matches(stamp(initialApp, displays: [left, scaled])))
    }

    @Test func focusedAndVisibleGeometryMustDescribeTheSameWindow() {
        #expect(NativeObservationFreshness.sameWindowGeometry(bounds, bounds.offsetBy(dx: 0.5, dy: -1)))
        #expect(!NativeObservationFreshness.sameWindowGeometry(bounds, bounds.offsetBy(dx: 0, dy: 2)))
        #expect(!NativeObservationFreshness.sameWindowGeometry(bounds, bounds.insetBy(dx: 0, dy: 14)))
    }
}
