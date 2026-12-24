import CanopyBrainClient
import Testing
@testable import Canopy

struct PanelSessionFactsTests {
    @Test func notesLineNamesTheAppForTheWholeTask() {
        #expect(PanelNotesLine.sentence(nil) == nil)
        #expect(PanelNotesLine.sentence("  ") == nil)
        #expect(PanelNotesLine.sentence("Editor") == "Using your notes for Editor")
        #expect(PanelNotesLine.notice(nil) == nil)
        #expect(PanelNotesLine.notice("  ") == nil)
        #expect(PanelNotesLine.notice("Your notes were not used for this task.")
                == "Your notes were not used for this task.")
    }

    @Test func savedCompaniesComeFromTheSpec() {
        #expect(PanelSessionFacts.place(providerSpec: nil) == .none)
        #expect(PanelSessionFacts.place(providerSpec: "openai:gpt") == .company("OpenAI"))
        #expect(PanelSessionFacts.place(providerSpec: "anthropic:claude") == .company("Anthropic"))
        #expect(PanelSessionFacts.place(providerSpec: "ollama:llama") == .onThisMac)
        #expect(PanelSessionFacts.place(providerSpec: "not a spec") == .unknown)
        #expect(PanelSessionFacts.place(providerSpec: "custom:model") == .unknown)
    }

    @Test func localOnlyKeepsKnownCompaniesOnThisMac() {
        let saved = PanelSessionFacts.recipients(main: "openai:gpt", backup: "ollama:llama", localOnly: true)
        #expect(saved.main == .onThisMac)
        #expect(saved.backup == .onThisMac)
        let unknown = PanelSessionFacts.recipients(main: "custom:model", backup: "anthropic:claude", localOnly: true)
        #expect(unknown.main == .unknown)
        #expect(unknown.backup == .onThisMac)
    }

    @Test func anEmptyProviderListIsDirectCommands() {
        let missing = PanelSessionFacts.model(connectedProviders: [], active: nil, connectedRoute: "openai:gpt", localOnly: false)
        #expect(missing == nil)
        let route = PanelSessionFacts.model(connectedProviders: ["openai"], active: nil, connectedRoute: "openai:gpt", localOnly: false)
        #expect(route?.company == "OpenAI")
        let active = PanelSessionFacts.model(connectedProviders: ["anthropic"], active: "anthropic:claude",
                                              connectedRoute: "openai:gpt", localOnly: false)
        #expect(active?.company == "Anthropic")
        #expect(active?.name == "claude")
    }

    @Test func aRunningSessionStaysRunningUntilTheTaskSaysOtherwise() {
        let idle = TaskView()
        let working = PanelSessionFacts.task(idle, sessionRunning: true)
        #expect(working.isRunning)
        let ended = TaskView(state: .ended(.stopped))
        #expect(PanelSessionFacts.task(ended, sessionRunning: false).end == .stopped)
    }
}
