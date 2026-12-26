import ApplicationServices
@testable import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

/// The session keeps going when the user leaves the target, and asks for a turn when a step needs it.
@MainActor
struct WorkingBehindSessionTests {
    private func session(front: DesktopTarget?) throws -> (LiveSessionController, () -> Void) {
        let domain = "WorkingBehind." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        let session = LiveSessionController(defaults: defaults, foreground: { front })
        return (session, { defaults.removePersistentDomain(forName: domain) })
    }

    @Test func onlyAnApprovedDriveSessionWorksBehind() throws {
        let (session, clean) = try session(front: nil)
        defer { clean() }
        session.activeMode = .drive
        #expect(!session.worksBehind)
        let executor = DesktopActionExecutor(ownerToken: "fixture")
        session.executor = executor
        #expect(!session.worksBehind)
        executor.worksBehind = true
        #expect(session.worksBehind)
        session.activeMode = .guide
        #expect(!session.worksBehind)
        session.activeMode = .background
        executor.worksBehind = false
        #expect(session.worksBehind)
    }

    @Test func aBusyUserIsToldAndNeverInterrupted() async throws {
        let (session, clean) = try session(front: nil)
        defer { clean() }
        let detector = HumanTakeoverDetector(probe: .init(isFrontmost: { _ in false }, windows: { [] })) { _ in }
        detector.arm(initialCursor: .zero)
        detector.watch(.app(501))
        _ = detector.observeKeyDown(keyCode: 0)
        let step = FrontStep(app: "Notes", opening: false, inFront: { false })
        var checks = 0, told: String?
        let taken = await session.takeTurn(step, detector: detector, within: .seconds(300)) {
            checks += 1
            told = session.taskView.notice ?? told
            _ = detector.observeKeyDown(keyCode: 0)
            return checks < 6
        }
        #expect(!taken && detector.scope == .app(501) && detector.isArmed)
        #expect(told == step.notice && session.taskView.notice == nil)
    }

    @Test func aPauseGivesPipItsTurn() async throws {
        let (session, clean) = try session(front: nil)
        defer { clean() }
        let detector = HumanTakeoverDetector(probe: .init(isFrontmost: { _ in false }, windows: { [] })) { _ in }
        detector.arm(initialCursor: .zero)
        detector.watch(.app(501))
        _ = detector.observeKeyDown(keyCode: 0)
        let began = ContinuousClock.now
        let taken = await session.takeTurn(FrontStep(app: "Notes", opening: false, inFront: { false }),
                                           detector: detector, within: .seconds(300)) { true }
        #expect(taken && detector.scope == .everything)
        #expect(ContinuousClock.now - began >= .milliseconds(1450))
        // Consent withdrawn at the last moment still refuses.
        detector.watch(.app(501))
        let refused = await session.takeTurn(FrontStep(app: "Notes", opening: true, inFront: { true }),
                                             detector: detector) { false }
        #expect(!refused)
    }
}
