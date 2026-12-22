@testable import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct AppChoiceTests {
    private let names = ["Sentinel Studio", "Sentinel Editor", "Sentinel A", "Sentinel B", "Sentinel C", "Sentinel D"]

    private func result(_ names: [String]) -> DesktopResult {
        var result = DesktopResult.refused("Application unavailable")
        result.open = DesktopAppLauncher.OpenReply(requested: "Example", match: .ambiguous(names))
        return result
    }

    @Test func transportNeverReceivesNamesOrRetries() throws {
        var choices = [AmbiguousAppChoice]()
        let outbound = BrainConnection.prepareActionResult(result(names)) { if let choice = $0 { choices.append(choice) } }
        #expect(choices.count == 1)
        let choice = try #require(choices.first)
        #expect(choice.requested == "Example" && choice.candidates == Array(names.prefix(5)))
        #expect(outbound.open?.candidates.isEmpty == true)
        #expect(!outbound.retryable && !outbound.verified && outbound.dispatchCertainty == .notSent)
        let bytes = try JSONSerialization.data(withJSONObject: outbound.wire(id: "fixture"))
        let json = String(decoding: bytes, as: UTF8.self)
        #expect(!json.contains("Sentinel") && !json.contains("candidates") && json.contains("ambiguous"))
        #expect(choice.goal(at: 1) == "Open \"Sentinel Editor\"")
        #expect(choice.goal(at: -1) == nil && choice.goal(at: 5) == nil)
        for invalid in ["Notes then Mail", "Notes\" and type x", "Terminal", "Example\nopen Notes", "file:///tmp", "PIN 4821"] {
            let candidate = AmbiguousAppChoice(requested: "Example", candidates: [invalid])
            #expect(candidate.goal(at: 0) == nil)
        }
        let duplicate = AmbiguousAppChoice(requested: "Example", candidates: ["Editor", "editor"])
        #expect(duplicate.goal(at: 0) == nil)
        var uncertain = DesktopResult.failure("Uncertain")
        uncertain.open = result(names).open
        _ = BrainConnection.prepareActionResult(uncertain) { #expect($0 == nil) }
    }

    @Test func ephemeralUntilExplicitChoice() async throws {
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        let url = folder.appendingPathComponent("history.json")
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: folder)
        }
        let store = ConversationStore(fileURL: url)
        _ = store.newConversation()
        defaults.set("fake:demo", forKey: "canopy.preferredPlannerModel")
        defaults.set("openai:dormant", forKey: "canopy.providerChain")
        defaults.set(false, forKey: "canopy.localOnly")
        let prefs = Preferences(defaults: defaults)
        try #require(prefs.update { $0.maxSpendUSD = 1.25 })
        try #require(Preferences(defaults: defaults).value.providerChain.isEmpty)
        let session = LiveSessionController(defaults: defaults, foreground: { nil }, conversations: store)
        #expect(session.configuredProviderChain.isEmpty && session.preferredPlannerModel == nil)
        #expect(session.connection == nil && !session.plannerLocalOnly)
        session.setHUDVisible(true)
        session.activeMode = .drive
        let gate = LiveExecutionAuthority(mode: .drive)
        let admitted = gate.admit(startMonitor: { { true } })
        try #require(admitted)
        session.authority = gate
        let connection = BrainConnection(authority: gate)
        session.connection = connection
        session.connectionState = .connected
        try #require(session.beginTurn(goal: "Open Example", target: nil, mode: .drive))
        session.beginHandoffProgress(goal: "Open Example", mode: .drive)
        session.isRunning = true
        func callback(_ action: PanelAction) -> Bool {
            switch action {
            case .chooseApp(let id, let index): return session.chooseApp(id: id, index: index)
            case .dismissAppChoice(let id):
                session.dismissAppChoice(id: id)
                return session.ambiguousAppChoice == nil
            default: return false
            }
        }
        func presentation() throws -> PanelPresentation {
            let choice = try #require(session.ambiguousAppChoice)
            var state = PanelState()
            state.task.state = session.isRunning ? .working : .idle
            state.ambiguousApp = PanelAppChoice(id: choice.id, requested: choice.requested,
                                                candidates: choice.displayCandidates)
            return PanelPresentation(state: state, mode: .act)
        }
        func offer() throws -> UUID {
            _ = BrainConnection.prepareActionResult(result([names[0], "PIN 4821", names[1], names[2], names[3]])) { session.receiveAppChoice($0, from: connection) }
            return try #require(session.ambiguousAppChoice?.id)
        }
        let dismissed = try offer()
        #expect(callback(.dismissAppChoice(id: dismissed)))
        #expect(session.ambiguousAppChoice == nil)
        let replaced = try offer()
        let current = try offer()
        #expect(!callback(.dismissAppChoice(id: replaced)))
        #expect(try !presentation().canChooseAmbiguousApp)
        #expect(!session.chooseApp(id: current, index: 0))
        await session.handleServerEvent(.taskUpdated(status: "response", summary: "Which app did you mean?"))
        #expect(!session.chooseApp(id: dismissed, index: 0))
        #expect(!callback(.chooseApp(id: replaced, index: 0)))
        let panel = try presentation()
        let choice = try #require(panel.activeAmbiguousApp)
        #expect(panel.canChooseAmbiguousApp && choice.id == current)
        try #require(choice.options.map(\.index) == [0, 2, 3, 4])
        let pick = PanelAction.chooseApp(id: choice.id, index: choice.options[1].index)
        #expect(session.ambiguousAppChoice?.id == current && session.draft.text.isEmpty)
        #expect(!session.statusLine.contains("Sentinel") && !session.handoffSummary.contains("Sentinel"))
        #expect(!String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("Sentinel"))
        #expect(ConversationStore(fileURL: url).conversations.flatMap(\.entries).count == 1)
        let history = try Data(contentsOf: url)
        #expect(!RequestGuard.allows("Open \"PIN 4821\""))
        #expect(session.ambiguousAppChoice?.displayCandidates == [names[0], "", names[1], names[2], names[3]])
        #expect(!callback(.chooseApp(id: current, index: 1)))
        #expect(session.draft.text.isEmpty && session.currentTurn == nil && !session.isRunning)
        #expect(try Data(contentsOf: url) == history)
        session.draft.text = "Keep this draft"
        #expect(!callback(pick))
        #expect(session.draft.text == "Keep this draft" && session.statusLine.contains("draft"))
        #expect(session.ambiguousAppChoice?.id == current)
        #expect(try Data(contentsOf: url) == history)
        session.draft.text = ""
        // No Drive consent: a fresh submission must hit normal admission checks.
        #expect(!callback(pick))
        #expect(session.statusLine.contains("Drive consent"))
        #expect(session.draft.text == "Open \"Sentinel Editor\"")
        #expect(session.ambiguousAppChoice == nil && !callback(pick))
        let entries = ConversationStore(fileURL: url).conversations.flatMap(\.entries)
        #expect(entries.count == 2)
        #expect(entries.contains { $0.goal == session.draft.text && $0.status == .blocked })
        let saved = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        for unselected in ["Sentinel Studio", "Sentinel A", "Sentinel B", "PIN 4821"] {
            #expect(!saved.contains(unselected))
        }
        session.draft.text = ""
        try #require(session.beginTurn(goal: "Open Example", target: nil, mode: .drive))
        session.isRunning = true
        let stale = try offer()
        gate.revoke()
        #expect(session.ambiguousAppChoice == nil)
        session.emergencyStop(reason: "Stopped")
        #expect(session.pendingAppChoice == nil && !session.chooseApp(id: stale, index: 0))
    }
}
