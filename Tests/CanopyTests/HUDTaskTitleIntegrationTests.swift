import Foundation
import Testing
@testable import Canopy

@MainActor
struct HUDTaskTitleIntegrationTests {
    @Test func admittedDraftOwnsTitleUntilStopOrSwitch() async throws {
        let domain = "CanopyHUDTaskTitleTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        let previous = session.conversations.newConversation()
        _ = session.conversations.newConversation()
        session.enterPlanOnly()
        session.draft.load("Organize PR failure mail from Fixture Person")
        #expect(session.hudTaskTitle == nil)

        // Stop before yielding the main actor, while submission is still queued.
        try #require(session.submitDraft())
        defer { if session.isRunning { session.emergencyStop(reason: "Stopped") } }
        #expect(session.hudTaskTitle == .organizePRFailureMail)
        session.statusLine = "Fixture status text"
        session.draft.load("Summarize the document Fixture Draft")
        #expect(session.hudTaskTitle == .organizePRFailureMail)

        session.draft.load("Stop")
        try #require(session.submitDraft())
        #expect(session.hudTaskTitle == nil)
        #expect(session.statusLine == "Stopped")
        session.conversations.select(previous)
        #expect(session.conversations.selectedID == previous)
        #expect(session.hudTaskTitle == nil)

        session.enterPlanOnly()
        session.draft.load("Summarize the document Fixture Draft")
        try #require(session.submitDraft())
        #expect(session.hudTaskTitle == .summarizeDocument)
        session.selectMode(.guide)
        #expect(session.activeMode == .guide)
        #expect(session.hudTaskTitle == nil)
        await Task.yield()
        #expect(session.hudTaskTitle == nil)
        #expect(session.connection == nil)
    }

    @Test func privateAndBlockedRequestsDoNotShowTitles() throws {
        let domain = "CanopyHUDTaskTitleTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        defer { if session.isRunning { session.emergencyStop(reason: "Stopped") } }
        let goal = "Organize PR failure mail"

        // Guide requires a target. A blocked history entry cannot become a live title.
        #expect(!session.sendCommand(goal, mode: .guide))
        #expect(session.hudTaskTitle == nil)

        session.conversations.setPrivate(true)
        session.enterPlanOnly()
        session.draft.load(goal)
        try #require(session.submitDraft())
        #expect(session.isRunning)
        #expect(session.hudTaskTitle == nil)
        session.emergencyStop(reason: "Stopped")
        session.conversations.setPrivate(false)
        #expect(session.hudTaskTitle == nil)
        #expect(session.connection == nil)
    }
}
