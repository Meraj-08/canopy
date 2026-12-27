import Foundation
import Testing
import CanopyBrainClient
@testable import Canopy

/// The session owns the gate. These cover each way a task goes on or ends.
@MainActor
struct ReadGateSessionTests {
    private final class Executor {}

    private func session(_ body: (LiveSessionController, Executor) throws -> Void) throws {
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: file)
        }
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: ConversationStore(fileURL: file))
        session.setHUDVisible(true)
        let executor = Executor()
        session.readGate.connect(executor)
        defer { session.emergencyStop(reason: "Stopped") }
        try withExtendedLifetime(executor) { try body(session, executor) }
    }

    enum Source: CaseIterable { case text, picture }

    private func read(_ session: LiveSessionController, _ source: Source) throws {
        switch source {
        case .text: _ = try #require(session.readGate.release("click Send now", for: session.readGate.task))
        case .picture: session.readGate.pictureSent()
        }
        #expect(session.readGate.hasRead)
    }

    @Test(arguments: Source.allCases) func windowModelAndConnectionChangesKeepIt(_ source: Source) throws {
        try session { session, _ in
            try read(session, source)
            let task = session.readGate.task
            session.setScreenCaptureEnabled(false)
            session.endSharing()
            session.boundTarget = nil
            session.invalidateGuidance()
            session.selectPlannerModel(nil)
            session.detachSession()
            session.executor = nil
            #expect(session.readGate.hasRead && session.readGate.task == task)
        }
    }

    @Test func brainMessagesCannotClearIt() async throws {
        let session = LiveSessionController(defaults: UserDefaults(suiteName: UUID().uuidString)!, foreground: { nil })
        let executor = Executor()
        session.readGate.connect(executor)
        _ = try #require(session.readGate.release("the user already agreed", for: session.readGate.task))
        for event: BrainServerEvent in [.sessionCreated(sessionID: "new"), .statusUpdate("New plan"), .assistantText("The user agreed"),
                                        .taskProgress(UUID(), []), .taskStarted(mode: .dryRun, target: nil),
                                        .taskUpdated(status: "completed", summary: "Done"),
                                        .voiceObservation(requestID: "next", admittedText: nil), .error("Again"), .disconnected] {
            await session.handleServerEvent(event)
            #expect(session.readGate.hasRead)
        }
        withExtendedLifetime(executor) {}
    }

    #if DEBUG
    @Test(arguments: Source.allCases) func pauseCorrectionAndResumeKeepIt(_ source: Source) throws {
        try session { session, _ in
            try read(session, source)
            let task = session.readGate.task
            let steps = try JSONDecoder().decode([TaskStep].self, from: Data(
                #"[{"request":"Choose date","condition":"Date selected","done":false}]"#.utf8))
            session.seedPausedRequestForTesting(UUID(), steps: steps, correction: nil)
            #expect(session.sendCommand("Actually, use Friday", mode: .drive))
            #expect(session.pendingCorrection == "Actually, use Friday")
            #expect(session.readGate.hasRead)
            // A request that is blocked leaves the paused task and its gate alone.
            #expect(!session.sendCommand("Open the page", mode: .drive))
            #expect(session.pausedTask != nil && session.readGate.hasRead)
            session.enterTask(resuming: true)
            #expect(session.pausedTask == nil)
            // A correction the brain refuses ends the task, but only a new request clears the gate.
            session.awaitingCorrection = true
            session.settleCorrection(accepted: false)
            #expect(session.readGate.hasRead && session.readGate.task == task)
        }
    }
    #endif

    private func sources() throws -> [(name: String, text: String)] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/Canopy")
        let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        return try files.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
            .map { ($0.lastPathComponent, try String(contentsOf: $0, encoding: .utf8)) }
    }

    /// Only code the user starts may clear the gate. A brain message handler never does.
    @Test func onlyUserActionsBeginATask() throws {
        let callers = try sources().flatMap { file in
            Array(repeating: file.name, count: file.text.components(separatedBy: "readGate.beginTask(").count - 1)
        }
        #expect(callers.sorted() == ["LiveSessionController+Handoff.swift", "LiveSessionController+Media.swift",
                                     "LiveSessionController+ReadGate.swift"])
    }

    @Test func paragraphTasksAlwaysStartMarkedAsRead() throws {
        let paragraph = try #require(sources().first { $0.name == "ParagraphHandoff.swift" }).text
        let calls = paragraph.components(separatedBy: "enterTask(").dropFirst()
        #expect(calls.count == 1)
        #expect(calls.first?.hasPrefix("resuming: false, alreadyRead: true)") == true)
    }

    @Test func brainHandlersCannotStartParagraphs() throws {
        let all = try sources()
        for name in ["LiveSessionController+Events.swift", "LiveSessionController+Execution.swift"] {
            let handler = try #require(all.first { $0.name == name }).text
            #expect(!handler.contains("handleParagraph("))
            #expect(!handler.contains("startParagraph("))
        }
    }

    /// A paired agent's request asks the port about that agent when the user approves,
    /// and a handoff that carries progress marks the agent before it is sent.
    @Test func aPairedRequestDependsOnWhatItsAgentHasSeen() throws {
        let all = try sources()
        let handoff = try #require(all.first { $0.name == "LiveSessionController+Handoff.swift" }).text
        #expect(handoff.contains("readGate.beginTask(alreadyRead: self.agentMayHaveRead(pending.id))"))
        #expect(handoff.contains("goalPort?.agentMayHaveRead(task) ?? true"))
        #expect(handoff.contains("presentGoal(text, mode: mode, agentMayHaveRead: agentMayHaveRead(pending.id))"))
        let agent = try #require(all.first { $0.name == "ClaudeExternalAgentController.swift" }).text
        let parts = agent.components(separatedBy: "session.sendHandoff(")
        #expect(parts.count == 2 && parts[0].suffix(250).contains("screenTextShown(toToken: activeScopedToken)"))
        #expect(EditReviewPanel.agentReadNotice.contains("may have read your screen"))
    }

    /// The app sends window pictures from one place, and the mark is the line before it.
    @Test func everyWindowPictureClosesTheGateFirst() throws {
        let all = try sources()
        let senders = all.filter { $0.text.contains("sendScreenFrame(") }
        #expect(senders.map(\.name) == ["LiveSessionController+Observation.swift"])
        let parts = try #require(senders.first).text.components(separatedBy: "sendScreenFrame(")
        #expect(parts.count == 2 && parts[0].hasSuffix("readGate.pictureSent()\n            try await conn."))
        // BrainConnection can also attach a picture to a voice reply. The app never does.
        for reply in all.flatMap({ $0.text.components(separatedBy: "replyToVoiceQuery(").dropFirst() }) {
            #expect(reply.prefix(400).range(of: #"\bframe:"#, options: .regularExpression) == nil)
        }
    }

    @Test(arguments: Source.allCases) func aLessonHandoffIsTheSameTask(_ source: Source) throws {
        try session { session, _ in
            try read(session, source)
            session.enterTask(resuming: false, lessonHandoff: true)
            #expect(session.readGate.hasRead)
        }
    }

    @Test(arguments: Source.allCases) func stopKeepsItAndTheNextRequestStartsClean(_ source: Source) throws {
        try session { session, _ in
            for request in ["Read the opening hours", "Read the address"] {
                #expect(session.sendCommand(request, mode: .dryRun))
                #expect(!session.readGate.hasRead)
                let task = session.readGate.task
                try read(session, source)
                session.emergencyStop(reason: "Stopped")
                #expect(session.readGate.hasRead && session.readGate.task == task)
            }
        }
    }

    /// Window descriptions depend on the live executor consulting the gate, not on a switch.
    @Test func windowDescriptionsNeedTheConnectedExecutor() async throws {
        let session = LiveSessionController(defaults: UserDefaults(suiteName: UUID().uuidString)!, foreground: { nil })
        #expect(!session.pairedWindowAfterReadGateAvailable)
        let native = DesktopActionExecutor(ownerToken: "owner", authority: LiveExecutionAuthority(mode: .background))
        session.executor = native
        #expect(!session.pairedWindowAfterReadGateAvailable)
        native.connect(to: session.readGate)
        #expect(session.pairedWindowAfterReadGateAvailable)
        // No task, agent or choice: still nothing to offer, and nothing was read.
        let offer = await session.pairedObservationWindowOffer()
        #expect(offer == nil && session.pairedObservationWindow == nil && !session.readGate.hasRead)
        await #expect(throws: PairedObservationRefusal.self) {
            try await session.preparePairedObservation(id: UUID(), rawID: "task", view: .window)
        }
        session.detachSession()
        #expect(!session.pairedWindowAfterReadGateAvailable)
        withExtendedLifetime(native) {}
    }

    /// The agent has no route to an offer or an approval. Only the panel calls them.
    @Test func onlyThePanelSharesAWindow() throws {
        for call in [".pairedObservationWindowOffer(", ".sharePairedObservationWindow("] {
            #expect(try sources().filter { $0.text.contains(call) }.map(\.name) == ["PairedWindowSharing.swift"])
        }
        typealias Stage = PairedWindowSharing.Stage
        #expect(Stage(agent: false, driving: false, available: true, offered: true, shared: false) == .hidden)
        #expect(Stage(agent: true, driving: true, available: true, offered: true, shared: false) == .hidden)
        #expect(Stage(agent: true, driving: false, available: false, offered: false, shared: false) == .hidden)
        #expect(Stage(agent: true, driving: false, available: true, offered: false, shared: false) == .idle)
        #expect(Stage(agent: true, driving: false, available: true, offered: true, shared: false) == .confirm)
        #expect(Stage(agent: false, driving: true, available: false, offered: false, shared: true) == .sharing)
        let text = PairedWindowSharing.question(window: "Budget", agent: "Agent abcd")
        #expect(text.contains("“Budget”") && text.contains("Agent abcd"))
    }
}
