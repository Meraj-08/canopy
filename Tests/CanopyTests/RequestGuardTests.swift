import CanopyBrainClient
import CanopyDesktop
import Foundation
import Testing
@testable import Canopy

@MainActor
struct RequestGuardTests {
    private let refusal = "Your request seems to contain a password, code or card number, so Canopy stopped. Please type it into the app yourself."

    @Test func blockedBeforeHistoryOrObservation() throws {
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
        let initial = try Data(contentsOf: url)
        var lookups = 0
        let session = LiveSessionController(defaults: defaults, foreground: {
            lookups += 1
            return nil
        }, conversations: store)
        session.setHUDVisible(true)
        #if DEBUG
        let steps = try JSONDecoder().decode([TaskStep].self, from: Data(
            #"[{"request":"Choose date","condition":"Date selected","done":false}]"#.utf8))
        session.seedPausedRequestForTesting(UUID(), steps: steps, correction: nil)
        try #require(session.sendCommand("Actually, use Friday", mode: .drive))
        #endif
        let baseline = lookups
        for mode in BrainExecutionMode.allCases {
            for text in ["type 4111 1111 1111 1111", "my password is blue horse 42",
                         "Actually, use OTP 123456", "आपका OTP 123456 है", "aapka code 123456 hai",
                         "Open TextEdit, create a new blank document, and type PIN: 4821",
                         "run routine example with PIN: 4821", "watch the export, my password is blue horse 42"] {
                session.statusLine = "Ready"
                #expect(!session.sendCommand(text, mode: mode))
                #expect(session.statusLine == refusal)
                #expect(!session.isRunning && session.activeEntryID == nil)
                #expect(session.activeRequest == nil)
            }
        }
        #if DEBUG
        #expect(session.pendingCorrection == "Actually, use Friday")
        let paused = UUID()
        let unsafe = "Actually, use OTP 123456"
        session.seedPausedRequestForTesting(paused, steps: steps, correction: unsafe)
        session.statusLine = "Ready"
        #expect(!session.sendCommand("  ReSuMe ", mode: .drive))
        #expect(session.statusLine == refusal)
        #expect(session.pendingCorrection == unsafe && session.pausedTask == paused)
        #expect(session.taskSteps == steps && session.activeRequest == nil)
        #endif
        let secret = "my password is blue horse 42"
        session.draft.load(secret)
        session.draft.reviewingVoice = true
        #expect(!session.draft.readyToSubmit(isPrivate: false))
        #expect(session.draft.notice == refusal && session.draft.openLookup == nil)
        #expect(!session.submitDraft())
        #expect(session.draft.text == secret)
        #expect(session.reviewAppNotes() == nil)
        #expect(session.buildHandoffPackage(draftGoal: secret, mcpAttached: false, mcpStatus: nil) == nil)
        #expect(lookups == baseline)
        #expect(try Data(contentsOf: url) == initial)
        #expect(store.conversations.flatMap(\.entries).isEmpty)
        session.discardPausedTask()
        // Act would ask about the pointer first. This only checks that the numbers are allowed.
        session.selectMode(.dryRun)
        session.draft.load("open invoice 123456")
        try #require(session.submitDraft())
        #expect(session.activeRequest == "open invoice 123456")
        session.emergencyStop(reason: "Stopped")
        store.close()
        #expect(ConversationStore(fileURL: url).conversations.flatMap(\.entries).count == 1)
    }

    @Test func noSensitiveSavedPromptOrLookup() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let model = PromptLibraryModel(prompts: RoutineLibrary(directory: url, storage: .prompts))
        let draft = GoalDraft()
        draft.load("Open PIN: 4821")
        #expect(!draft.readyToSubmit(isPrivate: false))
        #expect(draft.openLookup == nil && draft.notice == refusal)
        model.name = "Fixture"
        model.save(draft.text)
        #expect(model.notice == refusal)
        model.name = "OTP 123456"
        model.save("Open Notes")
        #expect(model.notice == refusal)
        #expect(try RoutineLibrary(directory: url, storage: .prompts).list().isEmpty)
        model.name = "Fixture"
        model.save("Open Notes")
        #expect(try RoutineLibrary(directory: url, storage: .prompts).list().map(\.source) == ["Open Notes"])
    }

    @Test func externalAgentStopsBeforeLog() async {
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let controller = ClaudeExternalAgentController(defaults: defaults)
        await controller.sendPrompt("my password is blue horse 42")
        #expect(controller.errorMessage == refusal)
        #expect(controller.outputLog.isEmpty && !controller.isTurnRunning)
    }

    @Test func writtenHintRemainsEditable() throws {
        let domain = UUID().uuidString
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        let defaults = UserDefaults(suiteName: domain)!
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: url)
        }
        defaults.set("gemini:fixture", forKey: "canopy.providerChain")
        defaults.set(false, forKey: "canopy.localOnly")
        defaults.set(1.0, forKey: "canopy.maxSpendUSD")
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: ConversationStore(fileURL: url.appendingPathComponent("history.json")))
        session.setHUDVisible(true)
        try #require(session.writtenHintsAllowed)
        let hints = session.writtenHints
        hints.presented = true
        hints.question = "Your code is 123456"
        hints.send(toGoogleWithConsent: session)
        #expect(hints.blocked && hints.question == "Your code is 123456")
        #expect(hints.request == nil && hints.result == nil)
        hints.question = "open invoice 123456"
        #expect(!hints.blocked)
    }
}
