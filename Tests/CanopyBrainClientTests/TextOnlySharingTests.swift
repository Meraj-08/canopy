import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

/// Sharing names and text without pictures. Window facts are supplied here. No real window is read.
@MainActor
final class SuppliedWindow {
    static let display = DisplayGeometry(id: 1, widthPt: 1440, heightPt: 900, scale: 2, originX: 0, originY: 0)
    let target: DesktopTarget
    var permitted = true
    var focused = true
    var id: UInt32 = 15
    var title = "Holiday plan"
    var bounds = CGRect(x: 10, y: 20, width: 800, height: 600)
    var whileFinding: () -> Void = {}
    private(set) var lookups = 0

    init() {
        target = DesktopTarget(pid: 42, bundle: "com.example.app", window: AXUIElementCreateApplication(42))!
    }

    var scope: WindowCaptureScope {
        WindowCaptureScope(pid: 42, bundle: "com.example.app", bounds: bounds, display: Self.display)
    }

    func stream() -> WindowFrameStream {
        WindowFrameStream(target: target, authorized: { true }, lostConsent: {}, windows: WindowFacts(
            permitted: { self.permitted },
            focused: { _, _ in self.focused ? self.scope : nil },
            listed: { asked in
                guard asked == self.id else { return [] }
                return [[kCGWindowIsOnscreen as String: true, kCGWindowOwnerPID as String: Int32(42),
                         kCGWindowNumber as String: asked, kCGWindowName as String: self.title]]
            },
            find: { _ in
                self.lookups += 1
                self.whileFinding()
                return (self.id, Self.display)
            }))
    }
}

enum WindowProblem: String, CaseIterable, Sendable {
    case permissionWithdrawn, titleTurnedPrivate, windowClosed, windowReplaced, windowMoved

    @MainActor func happen(to window: SuppliedWindow) {
        switch self {
        case .permissionWithdrawn: window.permitted = false
        case .titleTurnedPrivate: window.title = "Your verification code is 482913"
        case .windowClosed: window.focused = false
        case .windowReplaced: window.id = 16
        case .windowMoved: window.bounds.origin.x += 200
        }
    }
}

@MainActor
struct TextOnlySharingTests {
    private let elements = [AXElementSnapshot(ref: 1, role: "AXLink", label: "Name", frame: [0, 0, 10, 10])]

    @Test(arguments: [true, false])
    func suspendedVoiceSendRequiresAStillValidWindow(_ lost: Bool) async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        let verified = try #require(await stream.verifyForText())
        var confirmed = false
        let released = try await WindowFrameStream.sendVoiceText(
            stage: {
                let change = Task { @MainActor in
                    if lost { WindowProblem.windowClosed.happen(to: window) }
                }
                await change.value
            },
            stillCurrent: {
                stream.allowsText(of: elements, from: window.target, scope: window.scope, verified: verified)
            },
            confirm: { confirmed = true }
        )
        #expect(confirmed == !lost)
        #expect(released == !lost)
    }

    @Test func anOrdinaryWindowIsCheckedWithoutAPicture() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        let verified = try #require(await stream.verifyForText())
        #expect(verified.windowID == 15)
        #expect(stream.allowsText(of: elements, from: window.target, scope: window.scope, verified: verified))
        #expect(!stream.isStreaming && stream.latest() == nil)
        #expect(stream.metrics.admittedCount == 0 && stream.metrics.publishedCount == 0)
    }

    @Test(arguments: WindowProblem.allCases)
    func aProblemAfterTheCheckBlocksText(_ problem: WindowProblem) async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        let verified = try #require(await stream.verifyForText())
        let before = window.scope
        problem.happen(to: window)
        #expect(!stream.allowsText(of: elements, from: window.target, scope: before, verified: verified))
        #expect(!stream.allowsText(of: elements, from: window.target, scope: window.scope, verified: verified))
        // Only the same window in a new place can be checked again.
        #expect((await stream.verifyForText() != nil) == (problem == .windowMoved))
    }

    @Test(arguments: WindowProblem.allCases)
    func aProblemDuringTheCheckBlocksText(_ problem: WindowProblem) async {
        let window = SuppliedWindow()
        window.whileFinding = { problem.happen(to: window) }
        // A window seen for the first time has no earlier number to differ from.
        #expect((await window.stream().verifyForText() != nil) == (problem == .windowReplaced))
    }

    @Test func privateContentAnotherWindowOrAnEndedShareBlocksText() async throws {
        let window = SuppliedWindow()
        let stream = window.stream()
        let verified = try #require(await stream.verifyForText())
        let secret = AXElementSnapshot(ref: 2, role: "AXSecureTextField", label: "", frame: [0, 0, 1, 1], secure: true)
        #expect(!stream.allowsText(of: [secret], from: window.target, scope: window.scope, verified: verified))
        #expect(!stream.allowsText(of: elements, from: nil, scope: window.scope, verified: verified))
        #expect(!stream.allowsText(of: elements, from: window.target, scope: nil, verified: verified))
        stream.close()
        #expect(!stream.allowsText(of: elements, from: window.target, scope: window.scope, verified: verified))
        #expect(await stream.verifyForText() == nil)
        #expect(window.lookups == 1)
    }
}
