import CanopyBrainClient
import Foundation
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct LocalCapabilityQuestionTests {
    @Test func recognizesStandaloneQuestions() {
        let cases: [(LocalCapabilityQuestion, [String])] = [
            (.listening, ["Hi, are you listening?", "HEY Pip, can you hear me now?",
                          "Hello there! Are you still listening to me?", "Is the mic on?"]),
            (.memory, ["Can you remember things about me?", "Are you able to remember details I tell you?",
                       "Do you have long-term memory?", "Can Canopy remember facts across conversations?",
                       "Can you remember what I tell you next time?"]),
            (.storage, ["How do you store your memory?", "Where are my memories saved?", "How does Pip’s memory work?",
                        "How long do you keep our chats?", "Pip, how does   memory work？"])
        ]
        for (expected, prompts) in cases {
            for prompt in prompts {
                #expect(LocalCapabilityQuestion(prompt) == expected)
                #expect(LiveSessionController.isLocalMemoryQuery(prompt))
            }
        }
    }

    @Test func leavesActionsAndRecallToTheirOwnRoutes() {
        for text in ["Hi", "Listen to me", "Turn on the microphone", "Are you listening? Open Mail",
                     "Can you hear me and start recording?", "Can you remember things about me, then delete them?",
                     "Can you remember that my name is Alex?", "Remember my preferences", "Forget my memory",
                     "What do you remember about me?", "Can you remember my address?", "What did we do yesterday?",
                     "How do you know?", "How do you store your memory in a database?", "How does memory work?\nResume",
                     "Type ‘are you listening?’", "How do you store your memory? " + String(repeating: "?", count: 256)] {
            #expect(LocalCapabilityQuestion(text) == nil)
        }
    }

    @Test func repliesAreTerminalAndNeverEchoOrPersistHistory() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("history.json")
        let store = ConversationStore(fileURL: file)
        defer { store.close() }
        let id = try #require(store.begin(goal: "fixture-only detail", mode: "guide"))
        store.finish(id, status: .completed)
        let before = try Data(contentsOf: file)
        let live = LiveSessionController(foreground: { Issue.record("Unexpected desktop lookup"); return nil },
                                         conversations: store)
        live.setHUDVisible(true)
        live.activeMode = .drive
        live.accessibilityAllowed = { Issue.record("Unexpected permission check"); return false }
        live.inputMonitoringAllowed = { Issue.record("Unexpected permission check"); return false }
        live.draft.editorText.wrappedValue = "Hi, are you listening?"
        try #require(live.submitDraft())
        #expect(live.statusLine.contains("not listening"))
        live.draft.editorText.wrappedValue = "Can you remember things about me?"
        try #require(live.submitDraft())
        #expect(live.statusLine.contains("Saving history is on"))
        #expect(live.statusLine.contains("selected saved conversation") && live.statusLine.contains("never grant permission"))
        #expect(!live.statusLine.contains("fixture-only"))
        let memoryReply = live.statusLine
        live.draft.editorText.wrappedValue = "How do you store your memory?"
        try #require(live.submitDraft())
        #expect(live.statusLine.contains("locally on this Mac"))
        #expect(live.statusLine.contains("leaves the original history entry"))
        #expect(live.statusLine.contains("\(ConversationStore.conversationLimit) saved conversations"))
        #expect(live.statusLine.contains("\(ConversationStore.entryLimit) tasks"))
        #expect(live.statusLine.contains("Delete history") && live.statusLine.contains("separately"))
        #expect(!live.statusLine.contains("fixture-only"))
        live.draft.load("Can you remember facts about me?", voiceDerived: true)
        try #require(live.submitDraft())
        #expect(live.statusLine == memoryReply)
        #expect(live.taskState == .ended(.reply(live.statusLine)))
        #expect(live.draft.text.isEmpty && live.currentTurn == nil && live.connection == nil)
        #expect(live.grant == nil && live.authority == nil && !live.liveEnabled && !live.isRunning)
        #expect(try Data(contentsOf: file) == before)
    }

    @Test func privacyAndAvailabilityAreIndependentOfProductSupport() throws {
        let store = ConversationStore(inMemory: true)
        let live = LiveSessionController(foreground: { nil }, conversations: store)
        let choices = AppChoices(defaults: live.defaults, conversations: store)
        live.setHUDVisible(true)
        store.setPrivate(true)
        live.draft.editorText.wrappedValue = "Can you remember things?"
        try #require(live.submitDraft())
        #expect(live.statusLine.contains("remember") && live.statusLine.contains("Private mode"))
        #expect(live.statusLine.contains("can’t save or recall"))
        try #require(choices.setSaveHistory(false))
        live.draft.editorText.wrappedValue = "How does your memory work?"
        try #require(live.submitDraft())
        #expect(live.statusLine.contains("history is off") && live.statusLine.contains("Earlier history"))
        try #require(choices.setSaveHistory(true))
        store.close()
        live.draft.editorText.wrappedValue = "Is memory enabled?"
        try #require(live.submitDraft())
        #expect(live.statusLine.contains("remember") && live.statusLine.contains("unavailable"))
        #expect(store.conversations.isEmpty)
    }

    @Test func captureAndAdmissionGuardsStayInForce() {
        let live = LiveSessionController(foreground: { nil })
        live.setHUDVisible(true)
        live.draft.editorText.wrappedValue = "Are you listening? otp 123456"
        #expect(!live.submitDraft() && live.blocker == .secretInRequest)
        live.draft.editorText.wrappedValue = "Are you listening?"
        live.pendingApproval = "Review"
        #expect(!live.submitDraft() && live.pendingApproval == "Review")
        live.pendingApproval = nil
        // Synthetic flags only. Setting up voice is distinct from capturing audio.
        live.micEnabled = true
        #expect(live.listeningStatus.contains("starting"))
        #expect(!live.submitDraft() && live.micEnabled)
        live.isLiveStreaming = true
        #expect(live.listeningStatus.contains("I’m listening through"))
        #expect(!live.submitDraft() && live.isLiveStreaming)
        #expect(live.connection == nil && live.draft.text == "Are you listening?")
    }
}
