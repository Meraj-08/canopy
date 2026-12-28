import Foundation
import Testing
@testable import Canopy
@testable import CanopyBrainClient

@MainActor
struct ReleaseStrokeHistoryTests {
    @Test func queueDetachKeepsTheHistoryNoticeAndConnection() throws {
        let (session, connection, notice, directory) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        session.detachSession(preservingHistoryCheck: true)
        #expect(session.historyCheck == notice)
        #expect(session.connection === connection)
        session.detachSession()
    }

    @Test func foregroundStopDiscardsANoticeWithoutAnInFlightWrite() throws {
        let (session, _, _, directory) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        session.isRunning = true
        session.emergencyStop(reason: "Stopped")
        #expect(!session.isRunning)
        #expect(!session.nativeActionPending)
        #expect(session.historyCheck == nil)
        #expect(session.connection == nil)
    }

    @Test func freshHandoffKeepsTheNoticeActionableUntilAcknowledged() async throws {
        let (session, connection, notice, directory) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        session.activeMode = .drive
        session.isRunning = true
        session.taskStarted = true
        await session.handleServerEvent(.taskUpdated(status: "handoff", summary: "Check the canvas."))
        #expect(!session.isRunning)
        #expect(!session.nativeActionPending)
        #expect(session.historyCheck == notice)
        #expect(session.connection === connection)

        // The benchmark covers the wire exchange. Here the controller consumes
        // its successful acknowledgment, leaving a fresh connection necessary.
        session.receiveHistoryCheck(.result(true))
        #expect(session.historyCheck == notice)
        guard case .check(let token, _, _) = notice else { return }
        session.checkingHistory = token
        session.receiveHistoryCheck(.result(true, token: token))
        #expect(session.historyCheck == nil)
        #expect(session.connection == nil)
    }

    private func fixture() throws -> (LiveSessionController, BrainConnection, HistoryCheck, URL) {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            isolatedWriter: try ExecutionBroker(directory: directory))
        let connection = BrainConnection()
        session.connection = connection
        let id = UUID()
        let wire = #"{"type":"history.check","session":"fixture","data":{"token":"\#(id.uuidString)","app":"com.apple.freeform","kind":"canvas"}}"#
        let notice = try #require(HistoryCheck(wire: wire, session: "fixture"))
        session.receiveHistoryCheck(notice)
        return (session, connection, notice, directory)
    }
}
