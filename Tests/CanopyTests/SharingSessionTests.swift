@testable import CanopyBrainClient
import ApplicationServices
import Foundation
import Testing
@testable import Canopy

@MainActor
struct SharingSessionTests {
    private let domain = "CanopySharingTests." + UUID().uuidString
    private var settings: UserDefaults { UserDefaults(suiteName: domain)! }

    private func session(provider: String = "openai:gpt-6.2-sol") -> LiveSessionController {
        let session = LiveSessionController(defaults: settings, foreground: { nil })
        session.recordConnectedProviders([provider])
        return session
    }

    private func clean() { settings.removePersistentDomain(forName: domain) }

    @Test func choicesStartOffAndAreSavedPerCompany() {
        defer { clean() }
        let first = session()
        #expect(first.sharingChoices == SharingChoices())
        #expect(first.setSharing(.text, company: "OpenAI", enabled: true))
        #expect(!first.setSharing(.text, company: "Unknown", enabled: true))
        let restarted = session(provider: "gemini:gemini-3.5-flash-lite")
        #expect(restarted.sharingChoices.allows(.text, company: "OpenAI"))
        #expect(!restarted.sharingChoices.allows(.pictures, company: "OpenAI"))
        restarted.beginSharingForTask()
        #expect(!restarted.textAllowed && !restarted.picturesAllowed) // Google was never turned on.
    }

    @Test func newVoiceTurnRefreshesChoicesOnAnExistingConnection() throws {
        defer { clean() }
        let session = session()
        session.beginSharingForTask()
        session.setSharing(.text, company: "OpenAI", enabled: true)
        session.setSharing(.pictures, company: "OpenAI", enabled: true)
        #expect(!session.textAllowed && !session.picturesAllowed)
        try #require(session.beginTurn(goal: "", target: nil, mode: .dryRun, liveVoice: true))
        #expect(session.textAllowed && session.picturesAllowed)
    }

    @Test func automaticFallbackCannotAddPictures() async throws {
        defer { clean() }
        let session = session()
        let routes = ["codex-app-server:first", "claude-code:second"]
        session.recordConnectedProviders(routes)
        session.setSharing(.pictures, company: "Anthropic", enabled: true)
        session.beginSharingForTask()
        #expect(!session.picturesAllowed)
        let backup = try #require(PlannerModelSelection(providerSpec: routes[1]))
        await session.handleServerEvent(.plannerModelActive(backup))
        #expect(session.connectedProviders.first == routes[1])
        #expect(!session.picturesAllowed)
        session.recordConnectedProviders([routes[1]])
        #expect(session.picturesAllowed)
    }

    @Test func freshTaskRestoresPrimaryPicturesAfterTextFallback() async throws {
        defer { clean() }
        let session = session()
        let routes = ["codex-app-server:first", "claude-code:second"]
        session.recordConnectedProviders(routes)
        session.screenCaptureEnabled = true
        session.setSharing(.text, company: "Anthropic", enabled: true)
        session.setSharing(.pictures, company: "Anthropic", enabled: true)
        session.beginSharingForTask()
        session.taskStarted = true
        session.isRunning = true
        let backup = try #require(PlannerModelSelection(providerSpec: routes[1]))
        await session.handleServerEvent(.plannerModelActive(backup))
        session.beginSharingForTask()
        #expect(session.connectedProviders.first == routes[1])
        #expect(session.textAllowed && !session.picturesAllowed)

        await session.handleServerEvent(.taskUpdated(status: "completed", summary: "Done"))
        try #require(!session.taskStarted && !session.isRunning)
        session.setSharing(.pictures, company: "OpenAI", enabled: true)
        session.beginSharingForTask()
        #expect(session.connectedProviders == routes)
        #expect(session.screenCaptureEnabled && session.picturesAllowed)
    }

    @Test func stagedChoicesOnlyIncludeConfiguredRecipientsAndPrimaryImages() {
        defer { clean() }
        let session = session()
        session.recordConnectedProviders(["openai:gpt-6.2-sol", "claude-code:second"])
        for kind in SharingKind.allCases {
            for company in ["Google", "OpenAI", "Anthropic"] {
                session.setSharing(kind, company: company, enabled: true)
            }
        }
        session.beginSharingForTask()
        let staged = session.sharingForBrain()
        #expect(staged.companies == [.openai, .anthropic])
        #expect(staged.allows(.pictures, .openai))
        #expect(!staged.allows(.pictures, .anthropic))
        #expect(staged.allows(.text, .anthropic))
        let scope = session.sharingScope
        session.recordActiveProvider("claude-code:second")
        #expect(scope != session.sharingScope)
        #expect(scope.matches(session.sharingScope, includingPictures: false))
        #expect(!session.sharingForBrain().allows(.pictures, .openai))
        #expect(!session.picturesAllowed)
        session.checkerCompany = .google
        #expect(scope != session.sharingScope)
        let checked = session.sharingForBrain()
        #expect(checked.allows(.text, .google))
        #expect(!checked.allows(.notes, .google) && !checked.allows(.pictures, .google))
    }

    @Test(arguments: ["openai:fallback", "claude-code:second"])
    func activeFallbackCannotInheritOrReleaseAnImage(_ backup: String) async {
        defer { clean() }
        let session = session()
        session.recordConnectedProviders(["openai:primary", backup])
        session.setSharing(.pictures, company: "OpenAI", enabled: true)
        session.beginSharingForTask()
        session.taskStarted = true
        session.isRunning = true
        #expect(session.sharingForBrain().allows(.pictures, .openai))
        session.recordActiveProvider(backup)
        #expect(!session.picturesAllowed)
        await session.handleServerEvent(.budgetReservation(UUID(), committedUSD: 0.01))
        #expect(!session.isRunning && !session.unreportedReservation && session.committedUSD == 0)

        session.recordConnectedProviders(["openai:primary", backup])
        session.beginSharingForTask()
        session.recordActiveProvider(backup)
        #expect(!session.sharingForBrain().allows(.pictures, .openai))
    }

    @Test func newObservationIdentityInvalidatesEvenAnAXOnlyScope() {
        defer { clean() }
        let initial = session().sharingScope
        let replacement = SharingScope(session: initial.session, task: initial.task, screen: initial.screen,
            stream: initial.stream, consent: initial.consent, providers: initial.providers, target: initial.target,
            observation: UUID(), capture: initial.capture, active: initial.active, primary: initial.primary,
            checker: initial.checker)
        #expect(!initial.matches(replacement, includingPictures: false))
        #expect(initial.matches(initial, includingPictures: false))
    }

    @Test func textOnlyTurnKeepsExplicitBackupAccessWithoutImagePermission() {
        defer { clean() }
        let session = session()
        session.recordConnectedProviders(["openai:primary", "claude-code:second"])
        session.setSharing(.text, company: "Anthropic", enabled: true)
        session.setSharing(.pictures, company: "OpenAI", enabled: true)
        session.beginSharingForTask()
        let staged = session.sharingForBrain(includePictures: false)
        #expect(staged.allows(.text, .anthropic) && !staged.allows(.pictures, .openai))
        session.recordActiveProvider("claude-code:second")
        #expect(!session.stopIfBrainHasWithdrawnSharing())
    }

    @Test(arguments: ["before", "staleBefore", "window", "recipient", "staleDuring", "unchanged"])
    func voiceAXReplyChecksWindowAndRecipientAcrossSuspension(_ change: String) async throws {
        defer { clean() }
        let session = session()
        session.beginSharingForTask()
        let first = try #require(DesktopTarget(pid: 100001, bundle: "example.editor",
                                              window: AXUIElementCreateApplication(100001)))
        let other = try #require(DesktopTarget(pid: 100001, bundle: "example.editor",
                                              window: AXUIElementCreateApplication(100002)))
        session.boundTarget = first
        let scope = session.sharingScope
        if change == "before" { session.boundTarget = other }
        let observation = session.observationGeneration
        func captureIsCurrent() -> Bool { session.observationGeneration == observation }
        if change == "staleBefore" { session.observationGeneration &+= 1 }
        var sent = 0
        let valid = try await session.sendVoiceAXReply(scope: scope, stillCurrent: { captureIsCurrent() }) { _ in
            sent += 1
            await Task.yield()
            if change == "staleDuring" { session.observationGeneration &+= 1 }
            if change == "window" { session.boundTarget = other }
            if change == "recipient" { session.recordConnectedProviders(["gemini:replacement"]) }
        }
        #expect(sent == (change == "before" || change == "staleBefore" ? 0 : 1))
        #expect(valid == (change == "unchanged"))
    }

    @Test(arguments: ["recipient", "window", "checker", "axTarget"])
    func changedScopeStopsBeforeCostConfirmation(_ change: String) async {
        defer { clean() }
        let session = session()
        for company in ["OpenAI", "Google"] { session.setSharing(.text, company: company, enabled: true) }
        session.beginSharingForTask()
        session.taskStarted = true
        session.isRunning = true
        #expect(session.sharingForBrain().allows(.text, .openai))
        switch change {
        case "recipient": session.recordConnectedProviders(["gemini:gemini-3.5-flash-lite"])
        case "checker": session.checkerCompany = .google
        case "axTarget": session.boundTarget = DesktopTarget(pid: 100001, bundle: "example.editor", window: nil)
        default: session.endSharing()
        }
        await session.handleServerEvent(.budgetReservation(UUID(), committedUSD: 0.01))
        #expect(!session.isRunning && !session.unreportedReservation && session.committedUSD == 0)
    }

    @Test func idleChartPairingExpiresEvenWhenSharingIsRestored() {
        var gate = SharingGate()
        var saved = SharingChoices()
        saved.set(.pictures, .openai, true)
        let paired = gate.choiceRevision
        let task = gate.revision
        gate.turn(.pictures, .openai, on: false)
        gate.turn(.pictures, .openai, on: true)
        #expect(gate.choices(saved: saved) == saved)
        #expect(gate.revision == task)
        #expect(gate.choiceRevision > paired)

        let fresh = gate.choiceRevision
        gate.savedChoicesWillChange(from: saved, to: saved)
        #expect(gate.choiceRevision == fresh)
        gate.savedChoicesWillChange(from: saved, to: nil)
        gate.savedChoicesWillChange(from: nil, to: saved)
        #expect(gate.choiceRevision > fresh)
    }

    @Test func restoringPermissionDoesNotReviveTheCurrentTask() {
        var saved = SharingChoices()
        saved.set(.text, .openai, true)
        var gate = SharingGate()
        gate.beginTask(saved: saved)
        gate.turn(.text, .openai, on: false)
        gate.turn(.text, .openai, on: true)
        #expect(!gate.duringTask(saved: saved).allows(.text, .openai))
        gate.beginTask(saved: saved)
        #expect(gate.duringTask(saved: saved).allows(.text, .openai))
    }

    @Test func turningOnWaitsForTheNextTask() {
        defer { clean() }
        let session = session()
        session.beginSharingForTask()
        session.taskStarted = true
        #expect(session.setSharing(.pictures, company: "OpenAI", enabled: true))
        session.beginSharingForTask() // Reusing the connection during a task changes nothing.
        #expect(session.sharingChoices.allows(.pictures, company: "OpenAI") && !session.picturesAllowed)
        session.taskStarted = false
        session.beginSharingForTask()
        #expect(session.picturesAllowed && !session.textAllowed)
    }

    @Test func turningOffStopsTheTaskThatUsesThatCompany() {
        defer { clean() }
        for (company, stops) in [("Google", false), ("OpenAI", true)] {
            let session = session()
            for name in ["Google", "OpenAI"] { session.setSharing(.text, company: name, enabled: true) }
            session.beginSharingForTask()
            #expect(session.textAllowed)
            session.isRunning = true
            #expect(session.setSharing(.text, company: company, enabled: false))
            #expect(session.isRunning != stops)
            #expect(!session.taskSharing.allows(.text, company: company))
            if stops { #expect(session.statusLine.contains("OpenAI")) }
            session.isRunning = false
        }
    }

    @Test func turningOffAppliesEvenWhenItCannotBeSaved() {
        defer { clean() }
        let session = session()
        #expect(session.setSharing(.text, company: "OpenAI", enabled: true))
        session.beginSharingForTask()
        settings.set(Data("changed elsewhere".utf8), forKey: Preferences.key)
        #expect(!session.setSharing(.text, company: "OpenAI", enabled: false))
        #expect(!session.sharingChoices.allows(.text, company: "OpenAI") && !session.taskSharing.allows(.text, company: "OpenAI"))
        session.beginSharingForTask()
        #expect(!session.textAllowed)
        #expect(!session.setSharing(.text, company: "OpenAI", enabled: true))
        #expect(!session.sharingChoices.allows(.text, company: "OpenAI"))
    }

    @Test func anotherWriterStopsTheTaskAndNothingStaleIsUsed() throws {
        defer { clean() }
        for company in ["Google", "OpenAI"] {
            clean()
            let session = session()
            for name in ["Google", "OpenAI"] { session.setSharing(.text, company: name, enabled: true) }
            session.beginSharingForTask()
            session.taskStarted = true
            session.isRunning = true
            #expect(!session.stopIfSharingWithdrawn() && session.textAllowed)

            // A second copy of the app settings, as another process would have.
            #expect(Preferences(defaults: settings).update { record in
                record.sharing?.set(.text, SharingCompany(name: company)!, false)
            })
            #expect(!session.textAllowed) // The old copy is never trusted, whatever was changed.
            #expect(session.sharingChoices == SharingChoices())
            #expect(session.stopIfSharingWithdrawn())
            #expect(!session.isRunning)
            #expect(!session.stopIfSharingWithdrawn()) // Reported once.
            #expect(session.statusLine.contains("OpenAI"))
        }
    }

    @Test func aLostChoiceIsReportedOnceAndOnlyForThisTask() {
        var saved = SharingChoices()
        saved.set(.text, .openai, true)
        saved.set(.pictures, .google, true)
        var gate = SharingGate()
        #expect(gate.newlyLost(saved: SharingChoices()) == SharingChoices())
        gate.beginTask(saved: saved)
        #expect(gate.newlyLost(saved: saved).companies.isEmpty)
        var next = saved
        next.set(.pictures, .google, false)
        #expect(gate.newlyLost(saved: next).companies == [.google])
        #expect(gate.newlyLost(saved: next).companies.isEmpty)
        #expect(gate.newlyLost(saved: SharingChoices()).companies == [.openai])
        gate.beginTask(saved: next)
        #expect(gate.newlyLost(saved: next).companies.isEmpty)
    }

    @Test func damagedChoicesAreOffAndKeepOtherSettings() throws {
        defer { clean() }
        #expect(session().setSharing(.text, company: "OpenAI", enabled: true))
        let data = try #require(settings.data(forKey: Preferences.key))
        var record = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for damaged in ["yes", ["openai": "text"], NSNull(), nil] as [Any?] {
            record["sharing"] = damaged
            settings.set(try JSONSerialization.data(withJSONObject: record), forKey: Preferences.key)
            let session = session()
            #expect(!session.preferences.unreadable)
            #expect(session.sharingChoices == SharingChoices())
        }
    }

    @Test(arguments: SharingKind.allCases) func everyWithdrawnKindStopsBeforeTheCostIsRecorded(_ kind: SharingKind) async {
        defer { clean() }
        let session = session()
        session.setSharing(kind, company: "OpenAI", enabled: true)
        session.beginSharingForTask()
        session.taskStarted = true
        session.isRunning = true
        #expect(session.sharingForBrain().allows(kind, company: "OpenAI"))
        #expect(Preferences(defaults: settings).update { $0.sharing?.set(kind, .openai, false) })
        await session.handleServerEvent(.budgetReservation(UUID(), committedUSD: 0.01))
        #expect(!session.isRunning && !session.unreportedReservation && session.committedUSD == 0)
        #expect(session.statusLine.contains("OpenAI"))
    }

    nonisolated private static let python = ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"]

    @Test(.enabled(if: python != nil), arguments: ["external", "primaryOnly", "recipient", "window", "unchanged"])
    func voiceConfirmationChecksEachStagedCompany(_ change: String) async throws {
        defer { clean() }
        try await withRecordedBrain(voice: true) { url, token, requests in
            let session = session()
            let providers = ["codex-acp:model", "antigravity-acp:model"]
            session.recordConnectedProviders(providers)
            for name in ["OpenAI", "Google"] { session.setSharing(.text, company: name, enabled: true) }
            session.beginSharingForTask()
            let gate = LiveExecutionAuthority(mode: .dryRun)
            let admitted = gate.admit(startMonitor: { { true } })
            try #require(admitted)
            let conn = BrainConnection(url: url, ownerToken: token, authority: gate)
            try await conn.connect(reportTaskStarts: true, refreshVoice: true, localOnly: false,
                                   expectedProviders: providers, trackReservations: false)
            session.connection = conn
            session.authority = gate
            session.isRunning = true
            let events = await conn.eventStream()
            try await conn.setLive(true, route: VoiceRoute(selection: UUID(), language: "en"))
            let folder = requests.deletingLastPathComponent()
            func received(_ type: String) -> Bool {
                FileManager.default.fileExists(atPath: folder.appending(path: type).path)
            }
            var ready = false
            var staged = false
            for await event in events {
                if case .budgetReservation = event { Issue.record("Unexpected cost request"); break }
                if case .taskUpdated = event.lifecycleEvent { break }
                if case .voiceReady = event { ready = true }
                guard case .voiceObservation(let query, _) = event else { continue }
                try #require(ready && gate.isActive)
                let released = try await session.sendSharedVoiceText(on: conn, query: query, stage: { choices in
                    let item = AXElementSnapshot(ref: 1, role: "AXLink", label: "PrivateWidget", frame: [0, 0, 10, 10])
                    let observation = DesktopObservation(bundleID: "com.example.app", elements: [item], scopeID: UUID())
                    try await conn.replyToVoiceQuery(query, observation: observation, micAuthorized: true,
                                                     screenAuthorized: true, sharing: choices)
                    for _ in 0..<100 where !received("ax.text.pending") {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    try #require(received("ax.text.pending"))
                    staged = true
                    if change == "external" {
                        let writer = Preferences(defaults: settings)
                        try #require(writer.update { $0.sharing?.set(.text, .openai, false) })
                        #expect(writer.effective.sharing?.allows(.text, .google) == true)
                    } else if change == "window" {
                        session.boundTarget = DesktopTarget(pid: 100001, bundle: "example.editor", window: nil)
                    } else if change == "recipient" {
                        session.recordConnectedProviders(Array(providers.reversed()))
                    } else if change == "primaryOnly" {
                        // An external write currently invalidates the whole cached record.
                        // Also exercise partial loss without the settings observer stopping us first.
                        session.sharingGate.turn(.text, .openai, on: false)
                        #expect(session.textAllowed && session.taskSharing.allows(.text, .google))
                    }
                }, stillCurrent: { true })
                #expect(released == (change == "unchanged"))
                if !released { break }
            }
            try await Task.sleep(for: .milliseconds(100))
            await conn.stopAndDisconnect()
            #expect(staged)
            #expect(session.isRunning == (change == "unchanged"))
            #expect(received("ax.text.confirm") == (change == "unchanged"))
            let sent = try String(contentsOf: requests, encoding: .utf8)
            #expect(sent.contains("PrivateWidget") == (change == "unchanged"))
            #expect(sent.isEmpty == (change != "unchanged"))
        }
    }

    /// The brain already holds an observation and asks to confirm the cost. Another writer changes the
    /// saved choices first, and the 250 ms check has not run.
    @Test(.enabled(if: python != nil), arguments: [nil, "OpenAI", "Google"] as [String?])
    func costIsNotConfirmedAfterAnotherWriterWithdrawsSharing(_ withdrawn: String?) async throws {
        defer { clean() }
        try await withRecordedBrain { url, token, requests in
            // OpenAI only checks steps. Enable just one company so a stale settings
            // record cannot make the test pass by withdrawing the other choice.
            let session = session(provider: "gemini:gemini-3.5-flash-lite")
            session.setSharing(.text, company: withdrawn ?? "Google", enabled: true)
            session.beginSharingForTask()
            let gate = LiveExecutionAuthority(mode: .dryRun)
            let admitted = gate.admit(startMonitor: { { true } })
            try #require(admitted)
            let connection = BrainConnection(url: url, ownerToken: token, authority: gate)
            try await connection.connect(reportTaskStarts: true, localOnly: false,
                                         expectedProviders: ["gemini:gemini-3.5-flash-lite"], trackReservations: true)
            let handshake = await connection.routeHandshake
            #expect(handshake?.checkerCompany == .openai)
            #expect(session.textAllowed == (withdrawn != "OpenAI"))
            session.checkerCompany = handshake?.checkerCompany
            #expect(session.textAllowed && !session.picturesAllowed)
            session.connection = connection
            session.authority = gate
            session.taskStarted = true
            session.isRunning = true
            let events = await connection.eventStream()
            try await connection.sendAXElements(
                [AXElementSnapshot(ref: 1, role: "AXLink", label: "WithheldName", frame: [0, 0, 10, 10])],
                activeApp: "com.example.app", screenAuthorized: session.textAllowed, sharing: session.sharingForBrain())
            try await connection.sendTextRequest("Describe the current layout")
            var asked = false
            for await event in events {
                if case .budgetReservation = event {
                    asked = true
                    if let withdrawn {
                        #expect(Preferences(defaults: settings).update { record in
                            record.sharing?.set(.text, SharingCompany(name: withdrawn)!, false)
                        })
                    }
                    await session.handleServerEvent(event)
                    if withdrawn != nil { break }
                }
                if case .taskUpdated = event.lifecycleEvent { break }
            }
            #expect(asked)
            if let withdrawn { #expect(session.statusLine.contains(withdrawn)) }
            #expect(session.isRunning == (withdrawn == nil))
            #expect(session.unreportedReservation == (withdrawn == nil)) // Set before confirming.
            #expect((session.committedUSD > 0) == (withdrawn == nil))
            // Longer than the round trip, so a wrongly confirmed request would show up.
            try await Task.sleep(for: .milliseconds(400))
            await connection.stopAndDisconnect()
            let sent = try String(contentsOf: requests, encoding: .utf8)
            #expect(sent.contains("WithheldName") == (withdrawn == nil))
            #expect(sent.isEmpty == (withdrawn != nil))
        }
    }

    @Test(.enabled(if: python != nil))
    func switchedRequestRechecksChoiceAndAuthorityAtTheSocket() async throws {
        defer { clean() }
        try await withRecordedBrain(answer: true) { url, token, requests in
            let gate = LiveExecutionAuthority(mode: .dryRun)
            try #require(gate.admit(detector: nil))
            let conn = BrainConnection(url: url, ownerToken: token, authority: gate)
            let selected = PlannerModelSelection(routeID: "gemini", modelID: "gemini-3.5-flash-lite")
            try await conn.connect(reportTaskStarts: true, localOnly: false,
                                   expectedProviders: [selected.providerSpec])
            let events = await conn.eventStream()
            let wrong = PlannerModelSelection(routeID: "ollama", modelID: "old")
            do {
                try await conn.sendReviewedRequest("WrongRecipient", to: wrong) { true }
                Issue.record("Sent to a different model")
            } catch is CancellationError {}
            do {
                try await conn.sendReviewedRequest("Withdrawn", to: selected) { false }
                Issue.record("Sent after withdrawal")
            } catch is CancellationError {}
            let chat = session(provider: selected.providerSpec)
            chat.setHUDVisible(true)
            chat.activeMode = .dryRun
            try #require(chat.beginTurn(goal: "Explain sorting", target: nil, mode: .dryRun))
            chat.isRunning = true
            try await conn.sendAXElements([])
            try await conn.sendReviewedRequest("Explain sorting", to: selected) { true }
            for await event in events {
                await chat.handleServerEvent(event)
                if case .taskUpdated = event.lifecycleEvent { break }
            }
            let entry = try #require(chat.conversations.selectedConversation?.entries.last)
            #expect(entry.status == .preview && entry.reply == "ok")
            #expect(entry.steps.isEmpty && !chat.isRunning)
            do {
                try await conn.sendReviewedRequest("Stopped", to: selected) {
                    gate.revoke()
                    return true
                }
                Issue.record("Sent after the session ended")
            } catch is CancellationError {}
            await conn.stopAndDisconnect()
            let sent = try String(contentsOf: requests, encoding: .utf8)
            #expect(sent.contains("Explain sorting"))
            for denied in ["WrongRecipient", "Withdrawn", "Stopped"] {
                #expect(!sent.contains(denied))
            }
        }
    }

    @Test(.enabled(if: python != nil))
    func firstTypedQuestionWithMicrophoneDeniedReturnsACloudReply() async throws {
        defer { clean() }
        try await withRecordedBrain(answer: true) { url, token, requests in
            let selected = PlannerModelSelection(routeID: "gemini", modelID: "gemini-3.5-flash-lite")
            let gate = LiveExecutionAuthority(mode: .dryRun)
            try #require(gate.admit(detector: nil))
            let connection = BrainConnection(url: url, ownerToken: token, authority: gate)
            try await connection.connect(reportTaskStarts: true, localOnly: false,
                                         expectedProviders: [selected.providerSpec])
            let chat = session(provider: selected.providerSpec)
            chat.setHUDVisible(true)
            chat.microphoneAllowed = { false }
            chat.accessibilityAllowed = { false }
            try #require(chat.preparePreviewTyping())
            chat.connectedMode = .dryRun
            chat.connectionState = .connected
            chat.connection = connection
            chat.authority = gate
            chat.executor = DesktopActionExecutor(ownerToken: token)
            defer { chat.emergencyStop() }

            let events = await connection.eventStream()
            let pump = Task { @MainActor in
                for await event in events { await chat.handleServerEvent(event) }
            }
            defer { pump.cancel() }
            let goal = "Explain sorting in one short sentence."
            let panel = PanelConnection(session: chat, stopPending: false, mode: .guide, openPip: {},
                                        openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {})
            panel.draftText.wrappedValue = goal
            _ = panel.perform(.submit(goal))
            try #require(chat.activeRequest == goal)
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while chat.isRunning && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(!chat.isRunning && !chat.liveEnabled && chat.confirmedVoice == nil)
            #expect(chat.compactConversationBubble(dismissed: nil)?.text == "ok")
            #expect(chat.conversations.selectedConversation?.entries.last?.reply == "ok")
            #expect(try String(contentsOf: requests, encoding: .utf8).contains(goal))
        }
    }

    #if DEBUG
    @Test(.enabled(if: python != nil))
    func freshSetupAnswersFromSharedSyntheticNotesWithMicrophoneDenied() async throws {
        let mac = TestMac()
        defer { mac.erase() }
        let pid = pid_t.max
        let target = try #require(DesktopTarget(pid: pid, bundle: "com.apple.Notes",
                                                window: AXUIElementCreateApplication(pid)))
        let run = mac.launch(foreground: { target })
        let host = try #require(run.introduction)
        let chat = run.session
        let delegate = CanopyAppDelegate()
        chat.microphoneAllowed = { false }
        CanopyAppDelegate.configureActivation(host, choices: run.choices, shortcut: delegate.shortcut) {
            chat.setHUDVisible(true)
            chat.listenOnDeliberateOpen(optedIn: run.choices.listenOnOpen)
        }
        host.send(.next)
        host.send(.next)
        try #require(host.screen.step == .model)
        await run.connections.look().value
        let key = try #require(APIKeyCandidate(company: "Google", model: "gemini-3.5-flash-lite"))
        host.send(.addKey(nil))
        let keyError = await host.testAndUseKey(key, "fixture-key")
        try #require(keyError == nil)
        host.keyRequest = nil
        await run.connections.look().value
        host.refresh()
        try #require(host.screen.models.canContinue)
        host.send(.next)
        host.send(.next)
        host.send(.listenOnOpen(true))
        host.send(.activate)
        #expect(chat.hudVisible == true && !run.choices.listenOnOpen && mac.asked.isEmpty)

        try await withRecordedBrain(answer: true, notes: true) { url, token, requests in
            // Inject the already authenticated socket, window facts and the selected AX row.
            // The panel, task admission, text sharing, planner dispatch and reply are real.
            let gate = LiveExecutionAuthority(mode: .dryRun)
            try #require(gate.admit(detector: nil))
            let connection = BrainConnection(url: url, ownerToken: token, authority: gate)
            try await connection.connect(reportTaskStarts: true, screenAuthorized: true, localOnly: false,
                                         expectedProviders: [key.model.providerSpec], trackReservations: false)
            try #require(chat.preparePreviewTyping())
            chat.connectedMode = .dryRun
            chat.connectionState = .connected
            chat.connection = connection
            chat.authority = gate
            chat.recordConnectedProviders([key.model.providerSpec])
            let executor = DesktopActionExecutor(ownerToken: token, authority: gate)
            chat.executor = executor
            executor.connect(to: chat.readGate)
            let display = DisplayGeometry(id: 3, widthPt: 1440, heightPt: 900, scale: 2)
            let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
            let scope = WindowCaptureScope(pid: pid, bundle: target.bundle, windowID: 15, bounds: bounds, display: display)
            var row = AXElementSnapshot(ref: 1, role: "AXRow", label: "Rehearsal is Friday at 4 PM.",
                                        frame: [10, 15, 320, 30])
            row.selected = true
            executor.syntheticWindow = .init(target: target, scope: scope, observation: DesktopObservation(
                bundleID: target.bundle, elements: [row]))
            try #require(chat.setSharing(.text, company: "Google", enabled: true))
            let stream = chat.makeWindowStream(for: target, windows: WindowFacts(
                permitted: { true }, focused: { _, _ in scope },
                listed: { [[kCGWindowIsOnscreen as String: true, kCGWindowOwnerPID as String: pid,
                            kCGWindowNumber as String: $0, kCGWindowName as String: "Notes"]] },
                find: { _ in (id: 15, display: display) }
            ))
            chat.windowStream = stream
            chat.screenCaptureEnabled = true

            let events = await connection.eventStream()
            let pump = Task { @MainActor in
                for await event in events { await chat.handleServerEvent(event) }
            }
            defer {
                pump.cancel()
                chat.emergencyStop()
            }
            let goal = "When is the rehearsal in the selected note?"
            let panel = PanelConnection(session: chat, stopPending: false, mode: .guide, openPip: {},
                                        openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {})
            panel.draftText.wrappedValue = goal
            _ = panel.perform(.submit(goal))
            try #require(chat.activeRequest == goal)
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while chat.isRunning && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(!chat.isRunning, "\(chat.statusLine)")
            #expect(chat.compactConversationBubble(dismissed: nil)?.text == "Friday at 4 PM.")
            #expect(chat.conversations.selectedConversation?.entries.last?.reply == "Friday at 4 PM.")
            #expect(!chat.micEnabled && chat.confirmedVoice == nil && chat.verifiedActions.isEmpty)
            let sent = try String(contentsOf: requests, encoding: .utf8)
            #expect(sent.contains(goal) && sent.contains("Rehearsal is Friday at 4 PM."))
        }
        let relaunched = mac.launch()
        #expect(relaunched.introduction == nil)
        #expect(relaunched.session.preferredPlannerModel == key.model)
        #expect(!relaunched.choices.listenOnOpen)
    }
    #endif

    /// The real brain on this Mac. Requests to companies are only written to a file.
    func withRecordedBrain(voice: Bool = false, answer: Bool = false, localOnly: Bool = false, canvas: Bool = false,
                                   notes: Bool = false,
                                   _ body: (URL, String, URL) async throws -> Void) async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let requests = folder.appending(path: "requests")
        try Data().write(to: requests)
        let token = BrainProcessManager.generateOwnerToken()
        let server = Process()
        server.executableURL = URL(fileURLWithPath: try #require(Self.python))
        server.currentDirectoryURL = folder
        server.environment = ["HOME": folder.path, "CANOPY_OWNER_TOKEN": token,
                              "PYTHONPATH": root.appending(path: "brain/src").path]
        if voice {
            server.environment?["PYTHONPATH"] = root.appending(path: "brain/src").path + ":" + root.appending(path: "brain/tests").path
            server.environment?["TEST_VOICE"] = "1"
        }
        if canvas {
            server.environment?["TEST_CANVAS"] = "1"
            server.environment?["PYTHONPATH"] = root.appending(path: "brain/src").path + ":" + root.appending(path: "brain/tests").path
        }
        if localOnly { server.environment?["TEST_LOCAL"] = "1" }
        if answer { server.environment?["TEST_ANSWER"] = "1" }
        if notes { server.environment?["TEST_NOTES"] = "1" }
        server.arguments = ["-B", "-s", "-c", """
        import asyncio, json, os, signal, httpx, websockets
        from pathlib import Path
        signal.alarm(60)
        from canopy_brain.decider import DecisionConfig
        from canopy_brain.providers import parse_provider_spec
        from canopy_brain.server import CanopyBrainServer

        def record(request):
            with open("requests", "ab") as output:
                output.write(request.content)
            if os.getenv("TEST_ANSWER") and request.url.host == "generativelanguage.googleapis.com":
                answer = "ok"
                if os.getenv("TEST_NOTES"):
                    answer = "Friday at 4 PM." if b"Rehearsal is Friday at 4 PM." in request.content else "The note was unavailable."
                candidate = {"content": {"parts": [{"text": "answer " + json.dumps(answer)}]}, "finishReason": "STOP"}
                content = "data: " + json.dumps({"candidates": [candidate]}) + "\\n\\n"
                return httpx.Response(200, content=content)
            return httpx.Response(503)

        async def serve():
            os.environ["GEMINI_API_KEY"] = "mock"
            checker = DecisionConfig("openai:gpt-6-luna", allow_text=True, allow_paid=True)
            brain = CanopyBrainServer(owner_token=os.environ["CANOPY_OWNER_TOKEN"], local_only=False,
                                      decider_backend=checker, providers=[parse_provider_spec("gemini:gemini-3.5-flash-lite")])
            create = brain._create
            def offline(*args, **kwargs):
                session, reply = create(*args, **kwargs)
                session.decider.transport = httpx.MockTransport(record)
                for adapter in session.router.adapters:
                    adapter.transport = httpx.MockTransport(record)
                return session, reply
            brain._create = offline
            if os.getenv("TEST_LOCAL"):
                brain = CanopyBrainServer(owner_token=os.environ["CANOPY_OWNER_TOKEN"], local_only=True,
                                          journal_db=Path("journal.sqlite"),
                                          providers=[parse_provider_spec("ollama:fixture")])
            if os.getenv("TEST_CANVAS"):
                from test_lost_receipts import observe
                lines = iter(["canvas draw 10 20 30 40 100 120", "canvas draw 30 40 200 230"])
                original = brain._create
                def drawing(*args, **kwargs):
                    session, reply = original(*args, **kwargs)
                    # Each fixture owns a fresh helper and directory. Count successful
                    # issuance across reconnects without recording any permit or payload.
                    issue = session.permits.issue
                    def counted_issue(**kwargs):
                        permit = issue(**kwargs)
                        with open("canvas-issuances", "ab") as counts:
                            counts.write(b"+")
                        return permit
                    session.permits.issue = counted_issue
                    send = session.desktop.send
                    async def counted_send(raw):
                        event = json.loads(raw)
                        if (event["type"] == "action.execute" and event["session"] == session.session_id
                                and event["data"]["permit"]["signature"]):
                            with open("canvas-actions", "ab") as counts:
                                counts.write(b"+")
                        await send(raw)
                    session.desktop.send = counted_send
                    observe(session, "com.figma.Desktop")
                    session.enable_general_act()
                    plans = iter([next(lines), 'done "Finished"'])
                    async def scripted(**kwargs):
                        return "local:fixture", [next(plans)], 1.0
                    session.router.stream_plan = scripted
                    return session, reply
                brain._create = drawing
            if os.getenv("TEST_VOICE"):
                from record_voice_sharing import recorded_voice_brain
                brain = recorded_voice_brain(os.environ["CANOPY_OWNER_TOKEN"])
            async with websockets.serve(brain.handle_connection, "127.0.0.1", 0) as listener:
                with open("bound", "w") as output:
                    output.write(str(listener.sockets[0].getsockname()[1]))
                os.replace("bound", "port")
                await asyncio.Future()

        asyncio.run(serve())
        """]
        try server.run()
        defer {
            if server.isRunning { server.terminate() }
            server.waitUntilExit()
        }
        let port = folder.appending(path: "port")
        for _ in 0..<600 where server.isRunning && !FileManager.default.fileExists(atPath: port.path) {
            try await Task.sleep(for: .milliseconds(25))
        }
        let url = try #require(URL(string: "ws://127.0.0.1:\(String(contentsOf: port, encoding: .utf8))/v1/session"))
        try await body(url, token, requests)
    }
}
