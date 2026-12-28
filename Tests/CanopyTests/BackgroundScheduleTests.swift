import ApplicationServices
@testable import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct BackgroundScheduleTests {
    /// Each adapter sees only the submitted goal and its own synthetic handle.
    private final class App {
        let target: DesktopTarget
        var goals: [String] = []

        init(_ pid: pid_t, bundle: String? = nil) throws {
            target = try #require(DesktopTarget(pid: pid, bundle: bundle ?? "fixture.app\(pid)",
                                              window: AXUIElementCreateApplication(pid)))
        }
    }

    private func session(_ apps: [App], writer: ExecutionBroker? = nil) -> LiveSessionController {
        let session = LiveSessionController(foreground: {
            Issue.record("A queued request fell back to foreground")
            return nil
        }, isolatedWriter: writer)
        session.activeMode = .background
        session.frontmostPID = { 90000 }
        session.backgroundDocument = { _ in Data([1]) }
        session.backgroundWindow = { pid in apps.first { $0.target.pid == pid }?.target }
        for app in apps { session.appExperience.verified("type", in: app.target) }
        session.submitBackgroundStep = { [weak session] goal, target in
            guard let app = apps.first(where: { $0.target == target }),
                  let session, !session.isRunning, session.grant == nil else { return false }
            app.goals.append(goal)
            session.isRunning = true
            return true
        }
        return session
    }

    private func queue(_ draft: String, in app: App, on session: LiveSessionController) throws {
        let id = try #require(session.appExperience.routes.first { $0.target == app.target }?.id)
        session.draft.text = draft
        session.queueDraft(id, repeatingEdit: draft.isEmpty)
    }

    private func action(_ kind: String = "type", text: String = "Blue sky", id: String = "cmd") throws -> DesktopAction {
        let body: [String: Any] = ["cmd_id": id, "kind": kind, "args": kind == "type" ? ["text": text] : [:]]
        return try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: body))
    }

    private func finish(_ session: LiveSessionController, action: DesktopAction, app: App,
                        result: DesktopResult = .success("Private AX evidence"), completed: Bool = true) throws {
        let step = try #require(session.backgroundSchedule.current)
        let admitted = session.backgroundSchedule.dispatch(action, in: app.target)
        try #require(admitted)
        session.backgroundSchedule.record(result, for: action.id, in: app.target)
        session.isRunning = false
        session.finishBackgroundStep(step.id, completed: completed)
    }

    @Test(arguments: [false, true])
    func fencedQueueRetiresWriterButKeepsCheckUntilRelease(blocked: Bool) throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try ExecutionBroker(directory: directory)
        if blocked {
            let grant = try writer.local("prior")
            try writer.consume(grant, command: "prior", body: Data([1]))
            writer.returned(grant, verified: false)
            writer.finish(grant, stopped: true)
        }
        let a = try App(100001), b = try App(100002)
        let session = session([a, b], writer: writer)
        try queue("Type Blue sky", in: a, on: session)
        try queue("Move left", in: b, on: session)
        session.runBackgroundQueue()
        let step = try #require(session.backgroundSchedule.current)
        let gate = LiveExecutionAuthority(mode: .drive)
        let socket = BrainConnection(authority: gate)
        session.authority = gate
        session.connection = socket
        let token = UUID()
        let notice = HistoryCheck.check(token, "Check the original window.")
        session.receiveHistoryCheck(notice)
        session.isRunning = false
        session.finishBackgroundStep(step.id, completed: false)
        #expect(session.backgroundSchedule.steps.isEmpty && b.goals.isEmpty)
        #expect(!gate.isActive && session.authority == nil && session.executor == nil)
        #expect(session.historyCheck == notice)
        #expect(session.connection === socket)
        session.checkHistory(token, on: socket)
        session.receiveHistoryCheck(.result(true))
        #expect(writer.hasBlockingReceipts == blocked)
        #expect(session.statusLine.hasPrefix("Checked.") == !blocked)
        if blocked { #expect(session.statusLine.contains("still blocked")) }
        #expect(session.connection == nil && session.historyCheck == nil)
        #expect(a.goals.count == 1 && b.goals.isEmpty)
    }

    @Test func localQuestionsPreserveTheDraftAndQueueWithoutInspectingWindows() throws {
        let a = try App(100001), b = try App(100002)
        let session = session([a, b])
        try queue("Move left", in: a, on: session)
        let existing = session.backgroundSchedule.steps.map(\.id)
        try #require(existing.count == 1)
        session.backgroundWindow = { _ in Issue.record("Unexpected window lookup"); return nil }
        for question in ["What did we do yesterday?", "Specifically what did we do in Mail?"] {
            try queue(question, in: b, on: session)
            #expect(session.draft.text == question && session.draft.notice.contains("can’t be queued"))
            #expect(session.backgroundSchedule.steps.map(\.id) == existing)
        }
    }

    @Test func threeAppsAdvanceOnlyOnNativeProofAndNeverShareContext() throws {
        let a = try App(100001), b = try App(100002), c = try App(100003)
        let session = session([a, b, c])
        try queue("Type Blue sky", in: a, on: session)
        try queue("", in: b, on: session)
        try queue("Move left", in: c, on: session)
        session.runBackgroundQueue()
        session.runBackgroundQueue()
        let first = try #require(session.backgroundSchedule.current)
        #expect(session.backgroundSchedule.scope == .apps([100001, 100002, 100003]))
        #expect(a.goals == ["Type Blue sky"] && b.goals.isEmpty && c.goals.isEmpty)
        let next = try action()
        #expect(!session.backgroundSchedule.allows(next, in: b.target))
        let changed = try action(text: "Blue sky plus hidden instructions")
        #expect(!session.backgroundSchedule.allows(changed, in: a.target))
        try finish(session, action: next, app: a)
        session.finishBackgroundStep(first.id, completed: true)
        #expect(session.backgroundSchedule.scope == .apps([100002, 100003]))
        #expect(b.goals == ["Type Blue sky"] && c.goals.isEmpty)
        #expect(!session.backgroundSchedule.allows(changed, in: b.target))
        try finish(session, action: next, app: b)
        #expect(c.goals == ["Move left"])
        try finish(session, action: action("move_window"), app: c)
        #expect(session.backgroundSchedule.steps.isEmpty && !session.isRunning)
        session.runBackgroundQueue()
        #expect(a.goals.count == 1 && b.goals.count == 1 && c.goals.count == 1)
    }

    @Test func staleWindowOrConflictCannotFallBackToAnotherApp() throws {
        let a = try App(100001), b = try App(100002), other = try App(100003, bundle: a.target.bundle)
        let session = session([a, b])
        try queue("Move left", in: a, on: session)
        try queue("Move right", in: a, on: session)
        #expect(!session.draft.text.isEmpty && session.backgroundSchedule.steps.count == 1)
        #expect(!session.backgroundSchedule.available(other.target))
        try queue("Move right", in: b, on: session)
        session.nativeActionPending = true
        session.runBackgroundQueue()
        #expect(a.goals.isEmpty)
        session.nativeActionPending = false
        session.frontmostPID = { b.target.pid }
        session.runBackgroundQueue()
        #expect(a.goals.isEmpty)
        session.frontmostPID = { 90000 }
        session.runBackgroundQueue()
        session.backgroundWindow = { _ in other.target }
        try finish(session, action: action("move_window"), app: a)
        #expect(b.goals.isEmpty && session.backgroundSchedule.steps.isEmpty)
    }

    @Test func sameWindowWithAnotherDocumentStopsBeforeHandoff() throws {
        let a = try App(100001), b = try App(100002)
        let session = session([a, b])
        try queue("Type Blue sky", in: a, on: session)
        try queue("", in: b, on: session)
        session.runBackgroundQueue()
        session.backgroundDocument = { $0 == b.target ? Data([2]) : Data([1]) }
        try finish(session, action: action(), app: a)
        #expect(b.goals.isEmpty && session.backgroundSchedule.steps.isEmpty)
    }

    @Test func firstReceiptIsFinalEvenIfAnotherSuccessArrives() throws {
        let a = try App(100001), b = try App(100002)
        let session = session([a, b])
        try queue("Type Blue sky", in: a, on: session)
        try queue("", in: b, on: session)
        session.runBackgroundQueue()
        let command = try action()
        let step = try #require(session.backgroundSchedule.current)
        let admitted = session.backgroundSchedule.dispatch(command, in: a.target)
        try #require(admitted)
        session.backgroundSchedule.record(.failure("uncertain"), for: command.id, in: a.target)
        session.backgroundSchedule.record(.success("late"), for: command.id, in: a.target)
        session.isRunning = false
        session.finishBackgroundStep(step.id, completed: true)
        #expect(b.goals.isEmpty && session.backgroundSchedule.steps.isEmpty)
    }

    @Test func noReplayAfterUncertainPartialRefusedOrUnsentEffects() throws {
        for result: DesktopResult in [.failure("uncertain"), .partialPlacement("partial"),
                                      .dispatched("accepted", changed: true), .refused("refused"), .inspection("read")] {
            let a = try App(100001), b = try App(100002)
            let session = session([a, b])
            try queue("Type Blue sky", in: a, on: session)
            try queue("", in: b, on: session)
            session.runBackgroundQueue()
            try finish(session, action: action(), app: a, result: result)
            session.runBackgroundQueue()
            #expect(a.goals.count == 1 && b.goals.isEmpty && !session.isRunning)
        }
    }

    @Test func stopAndTakeoverDiscardPendingEffectsAndIgnoreLateReceipts() throws {
        for pid: pid_t in [0, 100001, 100002] {
            let a = try App(100001), b = try App(100002)
            let session = session([a, b])
            try queue("Type Blue sky", in: a, on: session)
            try queue("", in: b, on: session)
            session.runBackgroundQueue()
            let first = try #require(session.backgroundSchedule.current)
            let command = try action()
            let admitted = session.backgroundSchedule.dispatch(command, in: a.target)
            #expect(admitted)
            let duplicate = try action(id: "different")
            #expect(!session.backgroundSchedule.allows(duplicate, in: a.target))
            session.backgroundAppActivated(90000)
            #expect(session.isRunning)
            if pid == 0 { session.emergencyStop() } else { session.backgroundAppActivated(pid) }
            session.backgroundSchedule.record(.success("late"), for: command.id, in: a.target)
            session.finishBackgroundStep(first.id, completed: true)
            #expect(!session.isRunning && session.backgroundSchedule.steps.isEmpty && b.goals.isEmpty)
        }
    }

    @Test func taskCompletionWithoutAReceiptAndFailedTaskWithReceiptBothStop() async throws {
        let a = try App(100001), b = try App(100002)
        let session = session([a, b])
        try queue("Type Blue sky", in: a, on: session)
        try queue("", in: b, on: session)
        session.runBackgroundQueue()
        await session.handleServerEvent(.taskUpdated(status: "completed", summary: "Type hidden text"))
        #expect(b.goals.isEmpty && session.backgroundSchedule.steps.isEmpty)
        try queue("Type Blue sky", in: a, on: session)
        try queue("", in: b, on: session)
        session.runBackgroundQueue()
        try finish(session, action: action(), app: a, completed: false)
        #expect(b.goals.isEmpty && session.backgroundSchedule.steps.isEmpty)
    }

    @Test func monitorPermissionIsRequiredAtEveryHandoff() throws {
        let a = try App(100001), b = try App(100002)
        let session = session([a, b])
        try queue("Type Blue sky", in: a, on: session)
        try queue("", in: b, on: session)
        session.inputMonitoringAllowed = { false }
        session.runBackgroundQueue()
        #expect(!session.isRunning && a.goals.isEmpty && session.backgroundSchedule.steps.count == 2)
        session.inputMonitoringAllowed = { true }
        session.runBackgroundQueue()
        session.inputMonitoringAllowed = { false }
        try finish(session, action: action(), app: a)
        #expect(a.goals.count == 1 && b.goals.isEmpty && session.backgroundSchedule.steps.isEmpty)
    }

    @Test func writerRefusalNeverLaunchesTheNextApp() throws {
        let a = try App(100001), b = try App(100002)
        let session = session([a, b])
        try queue("Type Blue sky", in: a, on: session)
        try queue("", in: b, on: session)
        var attempts = 0
        session.submitBackgroundStep = { _, _ in attempts += 1; return false }
        session.runBackgroundQueue()
        session.runBackgroundQueue()
        #expect(attempts == 1 && !session.isRunning && session.backgroundSchedule.steps.isEmpty)
    }

    @Test func privateModeClearsStagedGoalsAndDisallowsNewOnes() throws {
        let a = try App(100001)
        let session = session([a])
        try queue("Type Blue sky", in: a, on: session)
        session.conversations.setPrivate(true)
        #expect(session.backgroundSchedule.steps.isEmpty && session.queueDestinations.isEmpty)
    }
}
