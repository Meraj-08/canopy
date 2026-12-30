import Foundation
import Testing
@testable import Canopy
@testable import CanopyBrainClient

@MainActor
struct MotionIntentTests {
    @Test func terminalWithoutLocalPinCannotMoveOrFinishAnotherTurn() async throws {
        let session = LiveSessionController(foreground: { nil }, conversations: ConversationStore(inMemory: true))
        session.activeMode = .drive
        let raw = #"{"type":"task.updated","session":"ss","data":{"route":"planner","provider":"local:fixture","task":{"task_id":"task_12345678","mode":"drive","commands_dispatched":1,"commands_verified":0,"status":"failed","summary":"Stopped"},"results":[{"cmd_id":"move-task_12345678-c","status":"failed","ok":false,"dispatch_certainty":"not_sent","dispatched":true,"retryable":false,"reason":"Stopped"}]}}"#
        let event = try #require(BrainServerEvent.parse(jsonString: raw, expectedSession: "ss"))
        try #require(session.beginTurn(goal: "Move the pointer", target: nil, mode: .drive))
        session.isRunning = true
        session.taskStarted = true
        session.currentTurn?.record(id: "move-task_12345678-c", kind: "visual_act", verified: false, certainty: .notSent)
        await session.handleServerEvent(event)
        #expect(session.currentTurn == nil && !session.isRunning && session.pendingMotion == nil)
        #expect(session.conversations.selectedConversation?.entries.last?.status == .failed)
        session.draft.editorText.wrappedValue = "Move the pointer to that same target"
        #expect(!session.sendCommand(session.draft.text, mode: .drive))
        #expect(session.draft.notice.contains("Nothing moved"))
        #expect(session.grant == nil && session.connection == nil && session.currentTurn == nil)

        try #require(session.beginTurn(goal: "Another task", target: nil, mode: .drive))
        let replacement = try #require(session.currentTurn)
        session.taskStarted = true
        session.isRunning = true
        await session.handleServerEvent(event)
        #expect(session.currentTurn === replacement && session.isRunning && session.taskStarted)
        #expect(session.pendingMotion == nil && session.grant == nil)
    }
}
