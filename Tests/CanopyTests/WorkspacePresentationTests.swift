import Foundation
import Testing
@testable import Canopy

@MainActor
struct WorkspacePresentationTests {
    @Test func distinguishesPreviewFromAnUncertainDesktopEffect() throws {
        let history = ConversationStore(inMemory: true)
        let preview = try #require(history.begin(goal: "Scroll down", mode: "dry-run"))
        history.finish(preview, status: .preview)
        let write = try #require(history.begin(goal: "Move the window", target: "com.apple.TextEdit", mode: "drive"))
        history.recordStep(ConversationStep(id: "move", summary: "Window placement needs inspection.",
                                            verification: .uncertain), for: write)
        history.finish(write, status: .uncertain)
        let entries = try #require(history.selectedConversation?.entries)
        #expect(entries.map(\.workspaceStatus) == ["Preview complete", "Uncertain"])
        #expect(entries.map(\.workspaceMode) == ["Preview only, nothing was changed", "Drive"])
        #expect(entries.map(\.hasUncertainEffect) == [false, true])
        #expect(entries.map(\.messageOutcome) == ["Preview complete", "Possible changes · inspect the target"])
        #expect(entries.last?.steps.first?.verification.workspaceLabel == "Uncertain")
    }

    @Test func migratesSavedDryRunModeToNonActingGuide() {
        #expect(LiveSessionController.migratedSavedMode("dry-run") == .guide)
        #expect(LiveSessionController.migratedSavedMode("Dry run") == .guide)
        #expect(LiveSessionController.migratedSavedMode(nil) == .guide)
        #expect(LiveSessionController.migratedSavedMode("unknown") == .guide)
        #expect(LiveSessionController.migratedSavedMode("guide") == .guide)
        #expect(LiveSessionController.migratedSavedMode("background") == .background)
        #expect(LiveSessionController.migratedSavedMode("drive") == .drive)
    }

    @Test func separatesMessagesOnlyAfterMeaningfulGaps() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let beforeMidnight = Date(timeIntervalSince1970: 86_400 - 60)
        #expect(!WorkspaceMessageGrouping.startsNewGroup(at: beforeMidnight, after: beforeMidnight.addingTimeInterval(-7), calendar: calendar))
        #expect(WorkspaceMessageGrouping.startsNewGroup(at: beforeMidnight, after: beforeMidnight.addingTimeInterval(-1_800), calendar: calendar))
        #expect(WorkspaceMessageGrouping.startsNewGroup(at: beforeMidnight.addingTimeInterval(90), after: beforeMidnight, calendar: calendar))
    }

    @Test func restoresPriorContextOnlyWhenExplicitlyStagedForReview() throws {
        let history = ConversationStore(inMemory: true)
        let id = try #require(history.begin(goal: "कैलकुलेटर खोलो", mode: "dry-run"))
        history.recordReply("Preview only", for: id)
        history.finish(id, status: .preview)
        let draft = GoalDraft()

        let previousGoal = try #require(history.reviewForReuse(entryID: id))
        #expect(previousGoal == "कैलकुलेटर खोलो")
        let followup = try #require(history.reviewForReuse(entryID: id, includeReply: true))
        #expect(draft.text.isEmpty)
        draft.load(followup)
        #expect(draft.text.contains("Preview only"))
        #expect(history.selectedConversation?.entries.count == 1)

        history.setPrivate(true)
        #expect(history.reviewForReuse(entryID: id, includeReply: true) == nil)
    }
}
