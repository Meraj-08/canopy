import CanopyEngine
import Combine
import Darwin
import Foundation
import Testing
@testable import Canopy

@MainActor
struct SessionActivityTests {
    private struct Fixture {
        let directory: URL
        let archive: ReceiptArchive
        let model: TelemetryDashboardModel
        let live: LiveSessionController
        let activity: SessionActivity
        let store: ConversationStore
        let recorder: ActivityRecorder
    }

    private func fixture() throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Canopy-SessionActivity-" + UUID().uuidString)
        let archive = ReceiptArchive(directory: directory)
        // Creates the lock file so a second holder can contend for it.
        let seed = RunReceipt(id: UUID(), phase: .blocked, actions: 0, observations: 0,
                              timeline: [.init(index: 0, phase: .started, milliseconds: 0),
                                         .init(index: 0, phase: .blocked, milliseconds: 1)],
                              dispatchCertainty: .notSent)
        try archive.append(seed)
        let model = TelemetryDashboardModel(archive: archive)
        let recorder = ActivityRecorder(archive: archive, retryDelays: [.milliseconds(10), .milliseconds(10)],
                                        center: NotificationCenter())
        let live = LiveSessionController()
        let activity = SessionActivity(session: live, model: model, recorder: recorder)
        return Fixture(directory: directory, archive: archive, model: model, live: live,
                       activity: activity, store: ConversationStore(inMemory: true), recorder: recorder)
    }

    private func finishTask(_ f: Fixture) throws {
        let turn = try #require(ConversationTurn(store: f.store, requestID: UUID(), goal: "Task",
                                                 target: nil, mode: .dryRun))
        turn.finish(.completed, summary: "Done", onFinish: f.live.onTaskFinished)
    }

    private func hold(_ directory: URL) -> Int32 {
        let fd = open(directory.appendingPathComponent(".lock").path, O_RDWR)
        _ = flock(fd, LOCK_EX | LOCK_NB)
        return fd
    }

    private func release(_ fd: Int32) { flock(fd, LOCK_UN); close(fd) }

    private func settle(_ done: () -> Bool) async {
        for _ in 0..<200 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func busyArchiveThenReleaseRefreshesTheDashboardOnce() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        f.model.refresh()
        var refreshes = 0
        let watch = f.model.$receipts.dropFirst().sink { _ in refreshes += 1 }
        let fd = hold(f.directory)
        try finishTask(f)
        #expect(f.model.receipts.count == 1)
        release(fd)
        await settle { f.model.receipts.count == 2 }
        try await Task.sleep(for: .milliseconds(60))
        #expect(f.model.receipts.count == 2)
        #expect(refreshes == 1)
        #expect(f.model.notice.isEmpty)
        watch.cancel()
    }

    @Test func persistentFailureShowsAPlainNoticeWithoutTaskText() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let fd = hold(f.directory)
        try finishTask(f)
        await settle { !f.model.notice.isEmpty }
        release(fd)
        #expect(f.model.notice == ActivityRecorder.saveProblemText)
        #expect(!f.model.notice.contains("Task"))
        #expect(try f.archive.list().count == 1)
    }

    @Test func privateTasksAreNeverRecorded() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        f.store.setPrivate(true)
        try finishTask(f)
        try await Task.sleep(for: .milliseconds(40))
        #expect(try f.archive.list().count == 1)
    }

    @Test func onlySessionActivityBindsTheRecorder() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        var found = [String]()
        for case let url as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)! {
            guard url.pathExtension == "swift",
                  let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            found += text.components(separatedBy: "\n").filter { $0.contains(".bind(to:") }.map { _ in url.lastPathComponent }
        }
        #expect(found == ["SessionActivity.swift"])
    }
}
