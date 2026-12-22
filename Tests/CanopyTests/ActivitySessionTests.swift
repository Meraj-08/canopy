import CanopyBrainClient
import CanopyEngine
import Foundation
import Testing
@testable import Canopy

@MainActor
struct ActivitySessionTests {
    @Test func taskScopedReceiptsAndStop() async throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defaults.set(2.0, forKey: "canopy.maxSpendUSD")
        let root = URL.temporaryDirectory.appending(path: domain)
        let directory = root.appending(path: "receipts")
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: root)
        }
        let store = ConversationStore(fileURL: root.appending(path: "history.json"))
        _ = store.newConversation()
        let session = LiveSessionController(defaults: defaults, foreground: { nil }, conversations: store)
        let archive = ReceiptArchive(directory: directory)
        let model = TelemetryDashboardModel(archive: archive)
        func start() throws -> UUID {
            try #require(session.beginTurn(goal: "Sensitive fixture text", target: nil, mode: .drive))
            session.isRunning = true
            return try #require(session.currentTurn?.entryID)
        }
        func budget(_ basis: String) async throws {
            let json = #"{"calls":2,"input_tokens":30,"output_tokens":9,"spent_usd":0.75,"max_usd":2,"remaining_usd":1.25,"cost_basis":"\#(basis)"}"#
            let report = try JSONDecoder().decode(BudgetReport.self, from: Data(json.utf8))
            try #require(report.costBasis != nil)
            await session.handleServerEvent(.budgetUpdate(report))
            #expect(session.spentUSD == 0.75)
        }
        let first = try start()
        let activity = SessionActivity(session: session, model: model,
                                       recorder: ActivityRecorder(archive: archive))
        #expect(SessionActivity.title == "Activity" && model.isTaskActive)
        session.currentTurn?.recordObservation()
        session.currentTurn?.record(id: "a", kind: "open", verified: true, certainty: .observedEffect)
        await session.handleServerEvent(.taskUpdated(status: "completed", summary: "Secret reply"))
        #expect(!model.isTaskActive)
        let second = try start()
        try await budget("estimate")
        #expect(session.isRunning && session.costBasis == .estimate)
        session.currentTurn?.record(id: "b", kind: "click", verified: false, certainty: .dispatched)
        await session.handleServerEvent(.taskUpdated(status: "completed", summary: "Claimed success"))
        try await budget("included in your plan")
        #expect(session.costBasis == .unknown)
        let reopened = try ReceiptArchive(directory: directory).list()
        try #require(reopened.map(\.id) == [second, first])
        #expect(reopened.map(\.observations) == [0, 1])
        #expect(reopened.map(\.phase) == [.uncertain, .complete])
        #expect(reopened.map(\.dispatchCertainty) == [.possiblySent, .observedEffect])
        #expect(reopened.allSatisfy { $0.cost?.basis == .unknown && $0.cost?.microUSD == 0 &&
            $0.route == nil && $0.reason == nil && $0.costText == "Cost unknown" })
        let third = try start()
        #expect(model.isTaskActive)
        activity.stop()
        #expect(!model.isTaskActive && session.currentTurn == nil)
        #expect(model.receipts.first?.id == third && model.receipts.first?.phase == .stopped)
        _ = try start()
        await session.handleServerEvent(.taskUpdated(status: "failed", summary: "Failure"))
        #expect(!model.isTaskActive && model.receipts.first?.phase == .blocked)
        store.setPrivate(true)
        try #require(store.isPrivate)
        _ = try start()
        await session.handleServerEvent(.taskUpdated(status: "completed", summary: "Private"))
        #expect(try ReceiptArchive(directory: directory).list().count == 4)
    }
}
