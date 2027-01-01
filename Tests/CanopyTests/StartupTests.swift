import AppKit
import CanopyBrainClient
import CanopySpeech
import CoreServices
import SwiftUI
import Testing
@testable import Canopy

/// Answers from a script. It never starts a process or opens a connection.
final class ScriptedChecks: ModelChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var _findings: ModelFindings
    private var _lookups = 0
    private var _failLookup = false
    var lookups: Int { lock.withLock { _lookups } }
    func failLookup() { lock.withLock { _failLookup = true } }
    private var _answer: Result<Double, any Error> = .success(0)
    private var _asked: [String] = []
    private var _localOnly: [Bool] = []
    private var waiting: CheckedContinuation<Void, Never>?
    private var delayReply = false
    func pauseNextReply() { lock.withLock { delayReply = true } }
    var isWaiting: Bool { lock.withLock { waiting != nil } }
    func releaseReply() {
        lock.withLock {
            delayReply = false
            waiting?.resume()
            waiting = nil
        }
    }
    private var _budgets: [Double] = []
    init(_ findings: ModelFindings = ModelFindings()) { _findings = findings }
    var findings: ModelFindings { get { lock.withLock { _findings } } set { lock.withLock { _findings = newValue } } }
    var answer: Result<Double, any Error> { get { lock.withLock { _answer } } set { lock.withLock { _answer = newValue } } }
    private var _planAnswer: Result<Void, any Error> = .success(())
    var planAnswer: Result<Void, any Error> { get { lock.withLock { _planAnswer } } set { lock.withLock { _planAnswer = newValue } } }
    var asked: [String] { lock.withLock { _asked } }
    var localOnly: [Bool] { lock.withLock { _localOnly } }
    var budgets: [Double] { lock.withLock { _budgets } }

    func look(askAbout plan: ModelAccountCheck?, saved: PlannerModelSelection?) async throws -> ModelFindings {
        try lock.withLock {
            _lookups += 1
            if let plan { _asked.append("account " + plan.rawValue) }
            if _failLookup { throw ModelConnectionError.helperUnavailable }
            return _findings
        }
    }
    func testKey(_ key: String, candidate: APIKeyCandidate, limit: Double) async throws -> Double {
        try await reply(from: candidate.model, localOnly: false, remainingUSD: limit)
    }
    func reply(from model: PlannerModelSelection, localOnly: Bool, remainingUSD: Double) async throws -> Double {
        lock.withLock { _asked.append(model.providerSpec); _localOnly.append(localOnly); _budgets.append(remainingUSD) }
        // Simulate a reply that arrives despite cancellation.
        await withCheckedContinuation { continuation in
            lock.withLock {
                if delayReply { waiting = continuation } else { continuation.resume() }
            }
        }
        return try answer.get()
    }
    func signIn(_ plan: ModelAccountCheck, withCode: Bool, progress: @escaping PlanSignIn.Progress) async throws { lock.withLock { _asked.append("sign in " + plan.rawValue) }; try planAnswer.get() }
    func disconnect(_ plan: ModelAccountCheck) async throws { lock.withLock { _asked.append("disconnect " + plan.rawValue) }; try planAnswer.get() }
    func signOut(_ plan: ModelAccountCheck) async throws -> String? { lock.withLock { _asked.append("sign out " + plan.rawValue) }; try planAnswer.get(); return nil }

    static func connection(_ json: String) -> ModelConnection {
        try! JSONDecoder().decode(ModelConnection.self, from: Data(json.utf8))
    }
    static let ollama = connection(#"{"route_id":"ollama-local","name":"Ollama","recipient":"This Mac","local":true,"installed":true,"usable":true,"code":"ready","detail":"Listed","models":["qwen3-vl:8b","text-embed"],"provider_spec":"ollama:qwen3-vl:8b"}"#)
    static let google = connection(#"{"route_id":"gemini-api","name":"Gemini API","recipient":"Google","local":false,"key_stored":true,"usable":false,"code":"key_unverified","detail":"Key saved","models":["gemini-3.5-flash-lite","gemini-4-carbon"]}"#)
    static let openAI = connection(#"{"route_id":"openai-api","name":"OpenAI API","recipient":"OpenAI","local":false,"key_stored":true,"usable":false,"code":"key_unverified","detail":"Key saved","models":["gpt-6-luna"]}"#)
    static let claude = connection(#"{"route_id":"anthropic-api","name":"Anthropic API","recipient":"Anthropic","local":false,"key_stored":false,"usable":false,"code":"key_missing","detail":"Save a key","models":["claude-sonnet-5-6"]}"#)
    static let codex = connection(#"{"route_id":"codex-app-server","name":"Codex","recipient":"OpenAI","local":false,"installed":true,"usable":false,"code":"tools_unverified","detail":"Canopy can't yet confirm that Codex's own tools are off","models":[]}"#)
    static let claudePlan = connection(#"{"route_id":"claude-code","name":"Claude Code","recipient":"Anthropic","local":false,"installed":true,"usable":false,"code":"unsupported","detail":"No","models":[]}"#)
    static let everything = ModelFindings(connections: [ollama, codex, claudePlan, openAI, google, claude],
                                          confirmedLocal: ["ollama-local": ["qwen3-vl:8b"]], recommended: ollama,
                                          reason: "This model answered on this Mac.")
}

struct FakeLogin: LoginItemControlling {
    final class Box: @unchecked Sendable { var on = false }
    let box = Box()
    func currentStatus() -> OpenAtLoginStatus { box.on ? .enabled : .off }
    func register() throws { box.on = true }
    func unregister() throws { box.on = false }
    func openLoginItemsSettings() {}
}

@MainActor
final class FakeRunner: FirstTaskRunning {
    var started: [OnboardingRequest] = []
    var works = true
    var stops = 0
    var waitForFocus = false
    var waitingForFocus: CheckedContinuation<Void, Never>?
    func start(_ request: OnboardingRequest) async -> Bool {
        if waitForFocus {
            await withCheckedContinuation { waitingForFocus = $0 }
            waitingForFocus = nil
            guard !Task.isCancelled else { return false }
        }
        started.append(request)
        return works
    }
    func stop() { stops += 1 }
}

/// One Mac with its own settings, keys and history. `launch()` is Canopy starting again on it.
@MainActor
final class TestMac {
    let suite = "Canopy.StartupTests." + UUID().uuidString
    let defaults: UserDefaults
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("canopy-startup-" + UUID().uuidString)
    let notesStore = InMemorySecretStore()
    let keys = InMemorySecretStore()
    let login = FakeLogin()
    let checks = ScriptedChecks(ScriptedChecks.everything)
    var granted: Set<CanopyPermission> = []
    var asked: [CanopyPermission] = []
    var windowNames = false
    var microphoneDenied = false

    private let profile: UserDefaults?

    init(profile: UserDefaults? = nil) {
        self.profile = profile
        defaults = profile ?? UserDefaults(suiteName: suite)!
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    func erase() {
        if profile == nil { defaults.removePersistentDomain(forName: suite) }
        try? FileManager.default.removeItem(at: folder)
    }

    struct Run {
        let session: LiveSessionController
        let connections: ModelConnections
        let permissions: PermissionWatcher
        let choices: AppChoices
        let settings: SettingsHost
        let runner: FakeRunner
        let introduction: OnboardingHost?
    }

    private weak var previousStore: ConversationStore?

    func launch(signature: String = "one", voiceChoice: VoiceChoice? = nil,
                foreground: @escaping @MainActor () -> DesktopTarget? = { nil }) -> Run {
        let profile = self.profile ?? UserDefaults(suiteName: suite)!
        let preferences = Preferences(defaults: profile, hasPriorData: FileManager.default.fileExists(atPath: folder.path), modelExists: RetiredModels.exists)
        previousStore?.close()
        let directory = folder.appendingPathComponent("Conversations")
        let conversations = ConversationStore(fileURL: directory.appendingPathComponent("history.json"))
        previousStore = conversations
        let session = LiveSessionController(defaults: defaults, foreground: foreground, conversations: conversations,
                                            preferences: preferences, voiceChoice: voiceChoice,
                                            appNotes: AppNotes(storage: notesStore), isolatedKeys: keys)
        let connections = ModelConnections(session: session, checks: checks)
        let permissions = PermissionWatcher(history: PermissionGrantHistory(defaults: defaults, signature: signature), read: { [unowned self] in
            PermissionSnapshot(screenRecording: granted.contains(.screenRecording), accessibility: granted.contains(.accessibility),
                               microphone: granted.contains(.microphone), inputMonitoring: granted.contains(.inputMonitoring),
                               microphoneDenied: microphoneDenied)
        }, request: { [unowned self] in asked.append($0) }, windowNames: { [unowned self] in windowNames })
        let choices = AppChoices(defaults: defaults, conversations: conversations)
        let store = OnboardingStore(defaults: defaults), runner = FakeRunner()
        let place = OnboardingHost.placeAtLaunch(preferences: preferences, store: store)
        let introduction = place.map {
            OnboardingHost(session: session, connections: connections, permissions: permissions, store: store, runner: runner, startingAt: $0)
        }
        let removal = DataRemovalService(store: DataRemovalStore(anchorDirectory: folder, conversationsDirectory: directory,
            runHistoryDirectory: folder.appendingPathComponent("RunHistory"), notesStore: notesStore, apiKeysStore: session.keychain),
            notificationCenter: NotificationCenter())
        let settings = SettingsHost(session: session, shortcut: nil, connections: connections, permissions: permissions, choices: choices,
                                    login: OpenAtLoginService(controller: login),
                                    updates: UpdateCheckService(currentVersionString: "0.1", openURL: { _ in false }),
                                    removal: removal, hasActivity: { false })
        settings.actions.openURL = { _ in }
        introduction?.openURL = { _ in }
        return Run(session: session, connections: connections, permissions: permissions, choices: choices, settings: settings,
                   runner: runner, introduction: introduction)
    }
}

extension TestMac.Run {
    @MainActor func checkSetupModel() async throws {
        await connections.look().value
        let check = try #require(connections.use("ollama:qwen3-vl:8b", agreed: false))
        await check.value
        introduction?.refresh()
        try #require(introduction?.screen.models.canContinue == true)
    }
}

@MainActor
struct StartupTests {
    @Test func listeningRequiresAnExplicitForegroundOpenEvent() {
        func event(_ id: AEEventID) -> NSAppleEventDescriptor {
            NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: id,
                                   targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                   transactionID: AETransactionID(kAnyTransactionID))
        }
        #expect(!CanopyOpenEvent.allowsListening(nil, active: true))
        let open = event(AEEventID(kAEOpenApplication))
        #expect(CanopyOpenEvent.allowsListening(open, active: true))
        #expect(!CanopyOpenEvent.allowsListening(open, active: false))
        open.setParam(NSAppleEventDescriptor(boolean: false), forKeyword: AEKeyword(kAEApplicationActivationExpected))
        #expect(!CanopyOpenEvent.allowsListening(open, active: true))
        for key in [keyAELaunchedAsLogInItem, keyAELaunchedAsServiceItem] {
            let automatic = event(AEEventID(kAEOpenApplication))
            automatic.setParam(NSAppleEventDescriptor(boolean: true), forKeyword: AEKeyword(key))
            #expect(!CanopyOpenEvent.allowsListening(automatic, active: true))
        }
        let reopen = event(AEEventID(kAEReopenApplication))
        #expect(!CanopyOpenEvent.allowsListening(reopen, active: false))
        reopen.setParam(NSAppleEventDescriptor(boolean: true), forKeyword: AEKeyword(kAEApplicationActivationExpected))
        #expect(CanopyOpenEvent.allowsListening(reopen, active: false))
        reopen.setParam(NSAppleEventDescriptor(boolean: false), forKeyword: AEKeyword(kAEApplicationActivationExpected))
        #expect(!CanopyOpenEvent.allowsListening(reopen, active: true))
    }

    @Test func voiceSettingsRejectUnverifiedLaunchOptInWithoutStartingCapture() {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        #expect(!run.choices.listenOnOpen && !run.settings.content.listenOnOpen)
        #expect(OnboardingStep.welcome.title == "Hi, I’m Canopy.")
        var content = run.settings.content
        content.listenOnOpen = true
        run.settings.apply(content)
        #expect(!run.choices.listenOnOpen && !run.session.liveEnabled)
        mac.granted = [.microphone]
        run.settings.apply(content)
        #expect(!run.settings.content.canChangeLaunchListening)
        #expect(!mac.launch().settings.content.listenOnOpen && mac.asked.isEmpty)
    }

    private func mac(_ body: (TestMac) async throws -> Void) async rethrows {
        let mac = TestMac()
        defer { mac.erase() }
        try await body(mac)
    }
    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    // MARK: Opens once

    @Test func firstLaunchOpensOnceAndQuittingKeepsTheStep() async throws {
        try await mac { mac in
            var current = mac.launch()
            var host = try #require(current.introduction)
            #expect(host.screen.step == .welcome)
            for step in [OnboardingStep.model, .permissions, .firstTask] {
                if step == .permissions { try await current.checkSetupModel() }
                host.send(.next)
                #expect(host.screen.step == step)
                let lookups = mac.checks.lookups
                current = mac.launch()
                host = try #require(current.introduction)
                #expect(host.screen.step == step)
                if step != .model {
                    try #require(await until { host.screen.savedModelState == .ready })
                    #expect(mac.checks.lookups == lookups + 1)
                    #expect(mac.checks.asked == ["ollama:qwen3-vl:8b"])
                }
            }
            var closed = 0
            host.close = { closed += 1 }
            host.send(.activate)
            #expect(closed == 1)
            #expect(mac.launch().introduction == nil)
            #expect(mac.launch().introduction == nil)
        }
    }

    @Test(arguments: [OnboardingStep.permissions, .firstTask], [false, true])
    func resumeRejectsMissingOrUnconfirmedModel(step: OnboardingStep, empty: Bool) async throws {
        try await mac { mac in
            let run = mac.launch()
            let host = try #require(run.introduction)
            host.send(.next)
            try await run.checkSetupModel()
            host.send(.next)
            if step == .firstTask { host.send(.next) }
            mac.checks.findings = empty ? ModelFindings() : ModelFindings(connections: [ScriptedChecks.ollama])
            let resumed = mac.launch()
            let intro = try #require(resumed.introduction)
            let action: OnboardingAction = step == .firstTask ? .activate : .next
            #expect(intro.screen.savedModelState == .checking)
            intro.send(action)
            #expect(intro.screen.step == step)
            try #require(await until { intro.screen.savedModelState != .checking })
            #expect(intro.screen.savedModelState == .unavailable)
            #expect(resumed.connections.search == .found && resumed.connections.entries.isEmpty == empty)
            intro.send(action)
            #expect(intro.screen.step == .model && intro.problem != nil)
            #expect(resumed.session.preferences.value.step == .model)
            #expect(mac.checks.asked == ["ollama:qwen3-vl:8b"] && mac.asked.isEmpty)
        }
    }

    @Test func failedResumeOffersModelReviewAndReplayNeverDiscovers() async throws {
        try await mac { mac in
            let run = mac.launch()
            let host = try #require(run.introduction)
            host.send(.next)
            try await run.checkSetupModel()
            host.send(.next)
            mac.checks.failLookup()
            let resumed = mac.launch()
            let intro = try #require(resumed.introduction)
            try #require(await until { intro.screen.savedModelState == .unavailable })
            #expect(resumed.connections.search == .failed)
            intro.send(.fixModel)
            #expect(intro.screen.step == .model)
            #expect(mac.checks.asked == ["ollama:qwen3-vl:8b"] && mac.asked.isEmpty)
        }
        await mac { mac in
            mac.defaults.set(true, forKey: "canopy.setup.completed")
            let run = mac.launch()
            let host = OnboardingHost(session: run.session, connections: run.connections, permissions: run.permissions,
                                      store: OnboardingStore(defaults: mac.defaults), runner: run.runner, startingAt: .permissions)
            host.send(.next)
            #expect(host.screen.showsActivation && host.screen.savedModelState == .ready)
            host.send(.activate)
            await settle()
            #expect(mac.checks.lookups == 0 && mac.checks.asked.isEmpty && mac.asked.isEmpty)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func resumeChecksExactKeyOnRelaunchAndAtStart(hosted: Bool, removedBeforeLaunch: Bool) async throws {
        try await mac { mac in
            let run = mac.launch()
            let host = try #require(run.introduction)
            let candidate = try #require(APIKeyCandidate(company: hosted ? "DeepSeek" : "OpenAI",
                                                         model: hosted ? "deepseek-flash" : "gpt-6-luna"))
            host.send(.next)
            host.send(.addKey(nil))
            let failure = await host.testAndUseKey(candidate, "fixture")
            try #require(failure == nil)
            await run.connections.look().value
            host.keyRequest = nil
            host.send(.next)
            try #require(host.screen.step == .permissions)
            let before = mac.checks.asked
            if hosted { mac.checks.findings = ModelFindings() }
            if removedBeforeLaunch { try mac.keys.deleteSecret(for: candidate.account) }
            let resumed = mac.launch()
            let intro = try #require(resumed.introduction)
            try #require(await until { intro.screen.savedModelState != .checking })
            if removedBeforeLaunch {
                #expect(intro.screen.savedModelState == .unavailable)
                intro.send(.next)
            } else {
                #expect(intro.screen.savedModelState == .ready)
                intro.send(.next)
                try #require(intro.screen.showsActivation)
                try resumed.session.keychain.deleteSecret(for: candidate.account)
                intro.send(.activate)
            }
            #expect(intro.screen.step == .model && intro.problem != nil)
            #expect(resumed.session.preferences.value.step == .model)
            #expect(mac.checks.asked == before && mac.asked.isEmpty)
        }
    }

    @Test func onlyPreviouslySavedSkipsAreFinal() async throws {
        try await mac { mac in
            let host = try #require(mac.launch().introduction)
            host.send(.next)
            host.send(.skipSetup)
            #expect(mac.launch().introduction?.screen.step == .model)
            mac.defaults.removePersistentDomain(forName: mac.suite)
            var state = OnboardingState()
            state.skip()
            #expect(OnboardingStore(defaults: mac.defaults).save(state))
            #expect(mac.launch().introduction == nil)
        }
    }

    @Test func finishedOrEarlierUseNeverOpensAfterAnUpgrade() async throws {
        for old in [["canopy.setup.completed": true], ["canopy.providerChain": "ollama:qwen3-vl:8b"]] as [[String: Any]] {
            await mac { mac in
                old.forEach { mac.defaults.set($1, forKey: $0) }
                #expect(mac.launch().introduction == nil)
                #expect(mac.launch().introduction == nil)
            }
        }
    }

    @Test func oldFolderAndUnrelatedPreferencesDoNotSkipSetup() async {
        await mac { mac in
            mac.defaults.set(3.0, forKey: "canopy.maxSpendUSD")
            let run = mac.launch()
            #expect(run.introduction?.screen.step == .welcome)
            #expect(run.session.preferences.value.maxSpendUSD == 3)
            #expect(!run.session.hasPlannerModel && mac.asked.isEmpty)
        }
    }

    @Test func recoversEmptyFirstMigrationAndRejectsPrematureFinish() async throws {
        try await mac { mac in
            var empty = Preferences.Record()
            empty.step = .finished
            var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(empty)) as? [String: Any])
            json["revision"] = 1
            mac.defaults.set(try JSONSerialization.data(withJSONObject: json), forKey: Preferences.key)
            mac.defaults.set(true, forKey: "canopy.setup.completed")
            let host = try #require(mac.launch().introduction)
            #expect(host.screen.step == .welcome)
            #expect(!mac.defaults.bool(forKey: "canopy.setup.completed"))
            host.send(.next)
            let resumed = try #require(mac.launch().introduction)
            #expect(resumed.screen.step == .model)
            resumed.send(.finish)
            #expect(mac.launch().introduction?.screen.step == .model)
            #expect(mac.asked.isEmpty)
        }
    }

    @Test func verifiedReplyCanFinishWithoutPermissionsOrVoice() async throws {
        try await mac { mac in
            let run = mac.launch()
            let host = try #require(run.introduction)
            host.send(.next)
            try #require(await until { !host.screen.models.choices.isEmpty })
            host.send(.choose("ollama:qwen3-vl:8b"))
            try #require(await until { host.screen.models.working != nil })
            host.send(.finish)
            #expect(run.session.preferences.value.step == .model)
            host.send(.next)
            host.send(.next)
            host.send(.activate)
            let reopened = mac.launch()
            #expect(reopened.introduction == nil && reopened.session.hasPlannerModel)
            #expect(mac.asked.isEmpty && !reopened.session.preferences.value.driveConsent)
        }
    }

    enum SetupPlanChange: CaseIterable, Sendable {
        case none, failedCheck, disconnect, changedSelection
    }

    @Test(arguments: [ModelAccountCheck.codex, .antigravity], SetupPlanChange.allCases)
    func voiceSettingsKeepsOnlyTheVerifiedSetupPlan(_ plan: ModelAccountCheck, change: SetupPlanChange) async throws {
        try await mac { mac in
            let ready = plan == .codex ? Self.readyCodex : Self.readyAntigravity
            let unchecked = ScriptedChecks.connection(#"{"route_id":"\#(plan.rawValue)","name":"\#(plan.toolName)","recipient":"\#(plan.recipient)","local":false,"installed":true,"usable":false,"code":"consent_required","detail":"Not checked","models":[]}"#)
            mac.checks.findings = ModelFindings(connections: [unchecked])
            let run = mac.launch()
            let host = try #require(run.introduction)
            host.send(.next)
            await run.connections.look().value
            mac.checks.findings = ModelFindings(connections: [ready])
            await run.connections.look(askAbout: plan.rawValue).value
            host.send(.choose(plan.rawValue))
            host.send(.use(plan.rawValue, sendNamesAndText: false))
            try #require(await until { host.screen.models.working != nil })
            let model = try #require(run.session.preferredPlannerModel)
            host.send(.next)
            host.send(.next)
            try #require(host.screen.showsActivation && host.screen.savedModelState == .ready)

            let calls = mac.checks.asked
            let lookups = mac.checks.lookups
            mac.checks.findings = ModelFindings(connections: [unchecked])
            host.openVoice = {
                run.session.requestVoiceSettings()
                run.settings.open()
            }
            host.send(.openVoice)
            try #require(await until { !run.connections.discovering })
            host.refresh()
            #expect(run.session.requestedSettingsPage == .voice)
            #expect(host.screen.showsActivation && host.screen.savedModelState == .ready)
            #expect(run.connections.entry(plan.rawValue)?.row.state == .working)
            #expect(mac.checks.asked == calls && mac.checks.lookups == lookups)
            #expect(mac.asked.isEmpty)

            switch change {
            case .none: break
            case .failedCheck:
                let signedOut = ScriptedChecks.connection(#"{"route_id":"\#(plan.rawValue)","name":"\#(plan.toolName)","recipient":"\#(plan.recipient)","local":false,"installed":true,"usable":false,"code":"signed_out","detail":"Signed out","models":[]}"#)
                mac.checks.findings = ModelFindings(connections: [signedOut])
                await run.connections.look(askAbout: plan.rawValue).value
                #expect(run.connections.entry(plan.rawValue)?.row.state == .signedOut)
            case .disconnect:
                await run.connections.disconnect(plan.recipient)?.value
                try #require(await until { !run.connections.discovering })
                #expect(run.session.preferredPlannerModel == nil)
            case .changedSelection:
                try #require(run.session.saveChosenModel(PlannerModelSelection(routeID: "ollama", modelID: "qwen3-vl:8b")))
            }
            host.refresh()
            host.send(.activate)
            if change == .none {
                #expect(run.session.preferences.value.step == .finished)
                #expect(run.session.preferredPlannerModel == model)
            } else {
                #expect(host.screen.step == .model && host.problem != nil)
                #expect(run.session.preferences.value.step == .model)
            }
        }
    }

    @Test func voiceSetupRequiresAnExplicitRequestAndKeepsProgress() async throws {
        try await mac { mac in
            let run = mac.launch()
            let host = try #require(run.introduction)
            let before = run.session.voiceChoice.selection
            var opened = 0
            host.openVoice = { opened += 1 }
            host.send(.next)
            host.send(.back)
            #expect(opened == 0)
            host.send(.openVoice)
            #expect(opened == 1 && host.screen.step == .welcome)
            #expect(run.session.voiceChoice.selection == before && mac.asked.isEmpty)
            host.send(.fixModel)
            #expect(host.screen.step == .model && !run.session.hasPlannerModel)
            #expect(mac.launch().introduction?.screen.step == .model)
        }
    }

    @Test func dockEntryTargetsTheSingleSettingsWindow() throws {
        let delegate = CanopyAppDelegate()
        let menu = try #require(delegate.applicationDockMenu(NSApplication.shared))
        #expect(menu.items.map(\.title) == ["Settings…"])
        let item = try #require(menu.item(withTitle: "Settings…"))
        #expect(item.target === delegate)
        #expect(item.action == #selector(CanopyAppDelegate.openSettings))
    }

    @Test func oldIntroductionPreservesSkipAndImportsPartialProgressOnlyOnce() async throws {
        await mac { mac in
            var state = OnboardingState()
            state.skip()
            OnboardingStore(defaults: mac.defaults).save(state)
            #expect(mac.launch().introduction == nil)
            #expect(mac.launch().introduction == nil)
        }
        try await mac { mac in
            var state = OnboardingState()
            state.go(to: .model)
            OnboardingStore(defaults: mac.defaults).save(state)
            let host = try #require(mac.launch().introduction)
            #expect(host.screen.step == .model)
            host.send(.back)
            #expect(mac.launch().introduction?.screen.step == .welcome)
        }
    }

    @Test func unreadableSettingsNeverOpenIt() async {
        await mac { mac in
            let broken = Data("not a record".utf8)
            mac.defaults.set(broken, forKey: Preferences.key)
            let run = mac.launch()
            #expect(run.introduction == nil && run.session.preferences.unreadable)
            #expect(mac.defaults.data(forKey: Preferences.key) == broken)
        }
    }

    @Test func showingItAgainChangesNothingAndReopensOnlyAfterReopenCanopy() async throws {
        try await mac { mac in
            mac.defaults.set(true, forKey: "canopy.setup.completed")
            let run = mac.launch()
            let store = OnboardingStore(defaults: mac.defaults)
            let host = OnboardingHost(session: run.session, connections: run.connections, permissions: run.permissions, store: store, runner: run.runner)
            let before = run.session.preferences.value
            #expect(host.screen.step == .welcome)
            host.send(.next)
            host.send(.addKey(nil))
            let candidate = try #require(APIKeyCandidate(company: "DeepSeek", model: "deepseek-flash"))
            let error = await host.testAndUseKey(candidate, "replay-fixture")
            #expect(error != nil && host.keyRequest == nil && mac.checks.asked.isEmpty)
            host.send(.next)
            #expect(run.session.preferences.value == before)
            #expect(mac.launch().introduction == nil)
            var reopened = 0
            host.reopen = { reopened += 1 }
            host.send(.reopenCanopy)
            #expect(reopened == 1)
            #expect(mac.launch().introduction?.screen.step == .permissions)
            #expect(mac.launch().introduction == nil)
        }
    }

    // MARK: Nothing without a click

    @Test func walkingThroughGrantsNothing() async throws {
        try await mac { mac in
            let run = mac.launch()
            let host = try #require(run.introduction)
            await run.connections.look().value
            for _ in 0..<4 { host.send(.next) }
            host.send(.finish)
            let saved = run.session.preferences.value
            #expect(saved.localOnly && !saved.driveConsent && !saved.subscriptionAllowCloud)
            #expect(saved.preferredPlannerModel == nil && saved.plannerFallback == nil)
            #expect(mac.asked.isEmpty && mac.checks.asked.isEmpty && !mac.login.box.on)
        }
    }

    @Test(arguments: [false, true])
    func hostedRoutesAwaitingLaunchApprovalHaveNoSetupRow(keyStored: Bool) {
        let code = keyStored ? "key_unverified" : "key_missing"
        let hosted = ["deepseek-api", "compatible-api"].map { route in
            ScriptedChecks.connection(#"{"route_id":"\#(route)","name":"Hosted","recipient":"DeepSeek","local":false,"key_stored":\#(keyStored),"usable":false,"code":"\#(code)","detail":"Check key","models":["chat"]}"#)
        }
        let findings = ModelFindings(connections: hosted + [ScriptedChecks.claude])
        let entries = ModelConnections.entries(from: findings)
        #expect(entries.map(\.id) == ["anthropic-api"])
    }

    @Test func liveCandidateOnlyHandsTheTypedKeyToTheApprovedHelper() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = root.appending(path: ".venv/bin/python3")
        try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"""
        #!/bin/sh
        [ -z "$OPENAI_API_KEY$GEMINI_API_KEY$ANTHROPIC_API_KEY$DEEPSEEK_API_KEY" ] || exit 1
        [ "$CANOPY_COMPATIBLE_API_KEY" = "typed-fixture" ] || exit 2
        /usr/bin/sed 's|^{|{"recipient":"https://one.example/v1/chat/completions","schema_version":1,"code":"answered","reserved_usd":0.002,|'
        """#.utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        let server = try #require(CompatibleServer(baseURL: "https://one.example/v1", model: "chat",
                                                   inputPerMillion: 1, outputPerMillion: 2))
        let candidate = try #require(APIKeyCandidate(company: APIKeyCandidate.custom, model: "chat", server: server))
        let saved = InMemorySecretStore()
        try saved.setSecret("old-fixture", for: candidate.account)
        let checks = LiveModelChecks(root: root, secrets: saved)
        let cost = try await checks.testKey("typed-fixture", candidate: candidate, limit: 0.01)
        #expect(cost == 0.002)
        let previous = try saved.getSecret(for: candidate.account)
        #expect(previous == "old-fixture")
    }

    @Test func cancelledKeyTestDoesNotSaveALateReply() async throws {
        try await mac { mac in
            let run = mac.launch()
            let candidate = try #require(APIKeyCandidate(company: "DeepSeek", model: "deepseek-flash"))
            mac.checks.pauseNextReply()
            let test = Task { await run.connections.testAndUse(candidate, key: "fixture") }
            defer { mac.checks.releaseReply() }
            try #require(await until { mac.checks.isWaiting })
            test.cancel()
            mac.checks.releaseReply()
            let failure = await test.value
            #expect(failure != nil)
            let saved = try run.session.keychain.getSecret(for: candidate.account)
            #expect(saved == nil && run.session.preferredPlannerModel == nil)
        }
    }

    @Test func testedDestinationSurvivesFailureAndRelaunch() async throws {
        try await mac { mac in
            let run = mac.launch()
            let server = try #require(CompatibleServer(baseURL: "https://example.test/v1", model: "chat",
                                                       inputPerMillion: 1, outputPerMillion: 2))
            let candidate = try #require(APIKeyCandidate(company: APIKeyCandidate.custom, model: "chat", server: server))
            #expect(APIKeyCandidate(company: "OpenAI", model: "chat", server: server) == nil)
            #expect(APIKeyCandidate(company: APIKeyCandidate.custom, model: "other", server: server) == nil)
            let host = try #require(run.introduction)
            host.send(.next)
            host.send(.addKey(nil))
            let success = await host.testAndUseKey(candidate, "original-fixture")
            #expect(success == nil)
            await run.connections.look().value
            #expect(run.connections.entry("compatible:chat")?.row.state == .working)
            host.keyRequest = nil
            host.refresh()
            #expect(host.screen.models.canContinue)
            host.send(.next)
            #expect(host.screen.step == .permissions)
            #expect(run.session.preferences.value.setupCheckedModel == candidate.model.providerSpec)
            #expect(run.connections.hasSetupModel(candidate.model))
            #expect(run.session.plannerRoutes.companies == [server.recipient])
            #expect(!run.session.plannerLocalOnly)
            #expect(!run.session.canSelectPlannerModel(server.selection))
            #expect(!run.session.saveBackupModel(.init(routeID: "openai", modelID: "gpt-6-luna")))
            mac.checks.answer = .failure(ModelReplyCheckError.rejected("auth_required"))
            let failure = await run.connections.testAndUse(candidate, key: "rejected-fixture")
            #expect(failure != nil && failure?.contains("fixture") == false)
            let saved = try run.session.keychain.getSecret(for: candidate.account)
            #expect(saved == "original-fixture")
            let after = mac.launch()
            #expect(after.session.preferences.effective.approvedHostedModel == candidate.hosted)
            #expect(after.session.plannerRoutes.companies == [server.recipient])
            #expect(!after.session.plannerLocalOnly)
            #expect(after.connections.entry("compatible:chat") == nil)
            #expect(!after.connections.hasSetupModel(candidate.model))
            let calls = mac.checks.asked
            await after.connections.look().value
            #expect(after.connections.hasSetupModel(candidate.model))
            let restored = try #require(after.connections.entry(candidate.model.providerSpec))
            #expect(restored.company == server.recipient && restored.keyCompany == APIKeyCandidate.custom)
            #expect(restored.row.state == .keySaved && restored.selection == candidate.model)
            #expect(restored.charge?.contains(candidate.taskDisclosure) == true)
            #expect(after.connections.use(restored.id, agreed: false) == nil)
            #expect(mac.checks.asked == calls)
            mac.checks.answer = .success(0.001)
            await after.connections.use(restored.id, agreed: true)?.value
            #expect(after.connections.entry(restored.id)?.row.state == .working)
            #expect(after.session.preferences.effective.approvedHostedModel == candidate.hosted)
            let other = try #require(CompatibleServer(baseURL: "https://second.test/v1", model: "chat",
                                                      inputPerMillion: 1, outputPerMillion: 2))
            #expect(after.session.preferences.update { $0.hostedModel = .compatible(other) })
            #expect(after.session.preferences.value.setupCheckedModel == nil)
            #expect(!after.connections.hasSetupModel(candidate.model))
        }
    }

    @Test func removingCustomKeyImmediatelyRevokesReadiness() async throws {
        try await mac { mac in
            let run = mac.launch()
            let server = try #require(CompatibleServer(baseURL: "https://example.test/v1", model: "chat",
                                                       inputPerMillion: 1, outputPerMillion: 2))
            let candidate = try #require(APIKeyCandidate(hosted: .compatible(server)))
            let failure = await run.connections.testAndUse(candidate, key: "fixture")
            #expect(failure == nil)
            await run.connections.look().value
            let id = candidate.model.providerSpec
            #expect(run.connections.entry(id)?.row.state == .working)
            #expect(run.connections.removeKey(for: APIKeyCandidate.custom))
            #expect(run.connections.entry(id) == nil)
            #expect(!run.connections.canRetry(id))
            #expect(!run.connections.savedKeys.contains(APIKeyCandidate.custom))
            #expect(run.session.preferences.effective.approvedHostedModel == nil)
            let key = try run.session.keychain.getSecret(for: candidate.account)
            #expect(key == nil)
            await run.connections.look().value
            #expect(run.connections.entry(id) == nil)
            let calls = mac.checks.asked
            let after = mac.launch()
            await after.connections.look().value
            #expect(after.connections.entry(id) == nil)
            #expect(after.session.preferredPlannerModel == nil)
            #expect(!after.connections.hasSetupModel(candidate.model))
            #expect(mac.checks.asked == calls)
        }
    }

    @Test func hostedPresenceAndRevisionMustMatchDiscovery() async throws {
        try await mac { mac in
            let run = mac.launch()
            let candidate = try #require(APIKeyCandidate(hosted: .deepSeekFlash))
            let failure = await run.connections.testAndUse(candidate, key: "fixture")
            try #require(failure == nil)
            let calls = mac.checks.asked
            let scan = run.connections.look()
            #expect(run.connections.discovering && !run.connections.hasSetupModel(candidate.model))
            await scan.value
            #expect(run.connections.hasSetupModel(candidate.model))
            #expect(!run.connections.hasSetupModel(HostedModel.deepSeekPro.selection))
            let cancelled = run.connections.look()
            cancelled.cancel()
            await cancelled.value
            #expect(!run.connections.discovering && !run.connections.hasSetupModel(candidate.model))
            await run.connections.look().value
            #expect(run.connections.hasSetupModel(candidate.model))
            try run.session.keychain.setSecret("replacement-fixture", for: candidate.account)
            #expect(!run.connections.hasSetupModel(candidate.model))
            await run.connections.look().value
            #expect(run.connections.entry(candidate.model.providerSpec)?.row.state == .keySaved)
            #expect(!run.connections.hasSetupModel(candidate.model))
            try run.session.keychain.deleteSecret(for: candidate.account)
            #expect(!run.connections.hasSetupModel(candidate.model))
            await run.connections.look().value
            #expect(run.connections.entry(candidate.model.providerSpec) == nil)
            #expect(mac.checks.asked == calls)
        }
    }

    @Test func explicitRecheckBeforeRediscoveryAcceptsOnlyTheVerifiedReplacement() async throws {
        try await mac { mac in
            let run = mac.launch()
            let host = try #require(run.introduction)
            host.send(.next)
            try #require(host.screen.step == .model)
            let candidate = try #require(APIKeyCandidate(hosted: .deepSeekFlash))
            let id = candidate.model.providerSpec
            let failure = await run.connections.testAndUse(candidate, key: "fixture")
            try #require(failure == nil)
            await run.connections.look().value
            let calls = mac.checks.asked
            try mac.keys.setSecret("replacement-fixture", for: candidate.account)
            #expect(!run.connections.hasSetupModel(candidate.model))
            #expect(run.connections.use(id, agreed: false) == nil)
            let check = try #require(run.connections.use(id, agreed: true))
            await check.value
            #expect(run.connections.entry(id)?.row.state == .working)
            #expect(run.connections.hasSetupModel(candidate.model))
            host.refresh()
            host.send(.next)
            try #require(host.screen.step == .permissions && host.screen.savedModelState == .ready)
            host.send(.next)
            #expect(host.screen.showsActivation)
            #expect(mac.checks.asked == calls + [id])
            await run.connections.look().value
            #expect(run.connections.hasSetupModel(candidate.model))
            #expect(mac.checks.asked == calls + [id])
        }
    }

    @Test func lateReplyCannotApproveReplacementAcrossLaunches() async throws {
        try await mac { mac in
            let run = mac.launch()
            let candidate = try #require(APIKeyCandidate(hosted: .deepSeekFlash))
            let id = candidate.model.providerSpec
            let failure = await run.connections.testAndUse(candidate, key: "fixture")
            try #require(failure == nil)
            await run.connections.look().value
            mac.checks.pauseNextReply()
            defer { mac.checks.releaseReply() }
            let pending = try #require(run.connections.use(id, agreed: true))
            try #require(await until { mac.checks.isWaiting })
            let calls = mac.checks.asked
            try mac.keys.setSecret("replacement-fixture", for: candidate.account)
            await run.connections.look().value
            mac.checks.releaseReply()
            await pending.value
            #expect(!run.connections.hasSetupModel(candidate.model))
            #expect(!run.connections.canRetry(id))
            let after = mac.launch()
            await after.connections.look().value
            #expect(!after.connections.hasSetupModel(candidate.model))
            #expect(after.connections.use(id, agreed: false) == nil)
            #expect(mac.checks.asked == calls)
            await after.connections.use(id, agreed: true)?.value
            #expect(mac.checks.asked == calls + [id])
            #expect(after.connections.hasSetupModel(candidate.model))
            let unchanged = mac.launch()
            await unchanged.connections.look().value
            #expect(unchanged.connections.hasSetupModel(candidate.model))
            #expect(mac.checks.asked == calls + [id])
            let data = try #require(mac.defaults.data(forKey: Preferences.key))
            #expect(data.range(of: Data("fixture".utf8)) == nil)
        }
    }

    @Test func delayedCustomReplacementCannotRestoreRemovedKey() async throws {
        try await mac { mac in
            let run = mac.launch()
            let server = try #require(CompatibleServer(baseURL: "https://example.test/v1", model: "chat",
                                                       inputPerMillion: 1, outputPerMillion: 2))
            let candidate = try #require(APIKeyCandidate(hosted: .compatible(server)))
            let failure = await run.connections.testAndUse(candidate, key: "fixture")
            try #require(failure == nil)
            await run.connections.look().value
            mac.checks.pauseNextReply()
            let late = Task { await run.connections.testAndUse(candidate, key: "replacement-fixture") }
            defer { mac.checks.releaseReply() }
            try #require(await until { mac.checks.isWaiting })
            try #require(run.connections.removeKey(for: APIKeyCandidate.custom))
            mac.checks.releaseReply()
            let result = await late.value
            #expect(result != nil)
            let key = try run.session.keychain.getSecret(for: candidate.account)
            #expect(key == nil && run.session.preferredPlannerModel == nil)
            #expect(run.connections.entry(candidate.model.providerSpec) == nil)
        }
    }

    @Test func grokCannotUseAStaleReadyReport() async throws {
        try await mac { mac in
            let run = mac.launch()
            let stale = ScriptedChecks.connection(#"{"route_id":"grok-acp","name":"Grok","recipient":"xAI","local":false,"installed":true,"signed_in":true,"usable":true,"code":"ready","detail":"Plan","models":["fixture"]}"#)
            mac.checks.findings = ModelFindings(connections: [stale])
            await run.connections.look().value
            let row = try #require(run.connections.entry("grok-acp"))
            #expect(row.toolsUnverified && !row.canUse && row.selection == nil)
            #expect(run.connections.signIn(row.id) == nil)
            #expect(run.connections.use(row.id, agreed: true) == nil)
            #expect(mac.checks.asked.isEmpty)
        }
    }

    @Test func planReadinessRequiresReplyAndExpiresOnSignOut() async throws {
        try await mac { mac in
            let run = mac.launch()
            for (id, model) in [("codex-app-server", "gpt-6-luna"), ("antigravity-acp", "gemini-4-neon-high")] {
                let signed = ScriptedChecks.connection(#"{"route_id":"\#(id)","name":"Plan","recipient":"Company","local":false,"installed":true,"signed_in":true,"usable":false,"code":"billing_unverified","detail":"Plan","models":["\#(model)"]}"#)
                mac.checks.findings = ModelFindings(connections: [signed])
                await run.connections.look(askAbout: id).value
                #expect(run.connections.entry(id)?.row.state == .signedIn)
                #expect(run.connections.use(id, agreed: false) == nil)
                await run.connections.use(id, agreed: true)?.value
                #expect(run.connections.entry(id)?.row.state == .working)
                #expect(mac.checks.asked.last == id + ":" + model)
                let expired = ScriptedChecks.connection(#"{"route_id":"\#(id)","name":"Plan","recipient":"Company","local":false,"installed":true,"signed_in":false,"usable":false,"code":"signed_out","detail":"Expired","models":[]}"#)
                mac.checks.findings = ModelFindings(connections: [expired])
                await run.connections.look().value
                #expect(run.connections.entry(id)?.row.state == .signedOut)
                #expect(!run.connections.canRetry(id))
            }
        }
    }

    @Test func onlineModelIsSavedOnlyAfterUseAndARealAnswer() async throws {
        try await mac { mac in
            let run = mac.launch()
            let host = try #require(run.introduction)
            await run.connections.look().value
            let id = "gemini:gemini-3.5-flash-lite"
            host.send(.choose(id))
            #expect(host.screen.models.askingChoice?.id == id)
            #expect(mac.checks.asked.isEmpty)
            host.send(.cancelUse)
            host.send(.use(id, sendNamesAndText: false))
            #expect(mac.checks.asked.isEmpty && run.session.plannerLocalOnly)

            mac.checks.answer = .failure(ModelReplyCheckError.rejected("auth_required"))
            await run.connections.use(id, agreed: true)?.value
            await settle()
            #expect(run.session.preferredPlannerModel == nil && run.session.plannerLocalOnly)
            #expect(host.screen.models.problem?.title == "Google didn’t accept your key")

            #expect(!run.connections.canRetry(id))
            mac.checks.answer = .success(0.01)
            let google = try #require(APIKeyCandidate(company: "Google", model: "gemini-3.5-flash-lite"))
            let failure = await run.connections.testAndUse(google, key: "replacement")
            #expect(failure == nil)
            await run.connections.look().value
            await settle()
            #expect(host.screen.models.working?.id == id)
            #expect(run.session.preferredPlannerModel?.providerSpec == id && !run.session.plannerLocalOnly)
            let after = mac.launch()
            #expect(after.session.preferredPlannerModel?.providerSpec == id && !after.session.plannerLocalOnly)
            await after.connections.look().value
            #expect(after.connections.hasSetupModel(google.model))
            let calls = mac.checks.asked
            try mac.keys.setSecret("different-fixture", for: google.account)
            await after.connections.look().value
            #expect(!after.connections.hasSetupModel(google.model))
            #expect(mac.checks.asked == calls)
        }
    }

    @Test func aModelOnThisMacNeedsNoSheetAndStaysLocal() async throws {
        try await mac { mac in
            let run = mac.launch()
            let host = try #require(run.introduction)
            await run.connections.look().value
            host.send(.choose("ollama:qwen3-vl:8b"))
            #expect(host.screen.models.asking == nil)
            #expect(await until { host.screen.models.working != nil })
            #expect(mac.checks.localOnly == [true])
            #expect(run.session.plannerLocalOnly && run.session.preferredPlannerModel?.providerSpec == "ollama:qwen3-vl:8b")
            // Not confirmed to run here, so never usable.
            #expect(run.connections.use("ollama:text-embed", agreed: true) == nil)
        }
    }

    @Test func pointerIsAskedOnceAndOnlyAllowTurnsItOn() async throws {
        try await mac { mac in
            mac.granted = [.accessibility]
            let run = mac.launch()
            let host = try #require(run.introduction)
            host.send(.start(.act))
            #expect(host.screen.task.phase == .askingPointer)
            host.send(.declinePointer)
            #expect(host.screen.task.phase == .choosing && !run.session.preferences.value.driveConsent)
            host.send(.allowPointer)
            #expect(!run.session.preferences.value.driveConsent)
            // Asked once. A task that can stay inside one app goes on, and still grants nothing.
            let inside = OnboardingRequest(text: "Scroll down", mode: .act)
            host.send(.start(inside))
            #expect(await until { run.runner.started == [inside] })
            #expect(!run.session.preferences.value.driveConsent)
        }
    }

    @Test func theExampleSaysItNeedsThePointerAfterNotNow() async throws {
        try await mac { mac in
            mac.granted = [.accessibility, .inputMonitoring]
            let run = mac.launch()
            let host = try #require(run.introduction)
            var opened = 0
            host.openSettings = { opened += 1 }
            host.send(.start(.act))
            host.send(.declinePointer)

            host.send(.start(.act))
            #expect(host.screen.task.phase == .needsPointer)
            // It explains. It is not the question again, so Allow means nothing here.
            host.send(.allowPointer)
            #expect(host.screen.task.phase == .needsPointer && !run.session.preferences.value.driveConsent)
            host.send(.openSettings)
            #expect(opened == 1 && !run.session.preferences.value.driveConsent)
            #expect(run.runner.started.isEmpty && !run.session.isRunning && run.session.grant == nil)
            #expect(mac.asked.isEmpty)

            host.send(.tryAnotherTask)
            #expect(host.screen.task.phase == .choosing)
            host.send(.start(.act))
            #expect(host.screen.task.phase == .needsPointer)

            // Only the user's own switch in Settings changes it, and Start is still theirs to press.
            var next = run.settings.content
            next.pointer = true
            run.settings.apply(next)
            #expect(run.session.preferences.value.driveConsent)
            #expect(await until { host.screen.task.phase == .choosing })
            #expect(run.runner.started.isEmpty)
            host.send(.start(.act))
            #expect(await until { run.runner.started == [.act] })
        }
    }

    @Test func firstTaskWaitsForAccessibilityAndExplicitRetryAcrossUpgrade() async throws {
        try await mac { mac in
            let run = mac.launch()
            let host = try #require(run.introduction)
            host.send(.next)
            try await run.checkSetupModel()
            host.send(.next)
            host.send(.next)
            #expect(host.screen.step == .firstTask)
            #expect(LiveSessionController.isNewTextEditSubmission(OnboardingRequest.act.text))
            host.send(.start(.act))
            #expect(!host.screen.task.hasAccessibility && host.screen.task.phase == .choosing)
            host.send(.fixAccessibility)
            #expect(host.screen.step == .permissions)
            await run.permissions.ask(.accessibility)
            host.send(.next)
            #expect(host.screen.permissions.accessibility == .waiting)
            mac.granted = [.accessibility, .inputMonitoring]
            run.permissions.refresh()
            host.refresh()
            #expect(host.screen.task.hasAccessibility && run.runner.started.isEmpty)
            host.send(.start(.act))
            #expect(host.screen.task.phase == .askingPointer)
            mac.granted.remove(.accessibility) // revoked before the next watcher tick
            host.send(.allowPointer)
            #expect(!run.session.preferences.value.driveConsent && run.runner.started.isEmpty)
            #expect(host.screen.task.phase == .choosing)
            let upgraded = mac.launch(signature: "two")
            let resumed = try #require(upgraded.introduction)
            #expect(resumed.screen.step == .firstTask && resumed.screen.permissions.accessibility == .olderCopy)
            mac.granted.insert(.accessibility)
            upgraded.permissions.refresh()
            #expect(await until { resumed.screen.task.hasAccessibility })
            resumed.send(.allowPointer)
            #expect(!upgraded.session.preferences.value.driveConsent && upgraded.runner.started.isEmpty)
            resumed.send(.start(.act))
            resumed.send(.allowPointer)
            // Allowing pointer access saves the preference and returns to explicit Start without auto-running.
            #expect(upgraded.session.preferences.value.driveConsent && resumed.screen.task.phase == .choosing)
            #expect(upgraded.runner.started.isEmpty)
            resumed.send(.start(.act))
            #expect(await until { upgraded.runner.started == [.act] })
            let result = TaskView(request: OnboardingRequest.act.text, started: Date(), state: .ended(.checked("Hello from Pip")))
            upgraded.session.taskView = result
            #expect(await until { resumed.screen.task.phase == .task(result) })
            resumed.send(.finish)
            resumed.send(.activate)
            #expect(mac.launch(signature: "three").introduction == nil)
            #expect(mac.asked == [.accessibility])
        }
    }

    @Test func allowingThePointerStillNeedsInputMonitoring() async throws {
        try await mac { mac in
            mac.granted = [.accessibility]
            let run = mac.launch()
            let host = try #require(run.introduction)
            host.send(.start(.act))
            host.send(.allowPointer)
            #expect(run.session.preferences.value.driveConsent)
            #expect(host.screen.task.phase == .choosing && run.runner.started.isEmpty && mac.asked.isEmpty)
            // Explicit Start now checks macOS Input Monitoring without prompting macOS automatically.
            host.send(.start(.act))
            #expect(host.screen.task.phase == .inputMonitoring(.missing) && run.runner.started.isEmpty && mac.asked.isEmpty)
            mac.granted.insert(.inputMonitoring)
            run.permissions.refresh()
            #expect(await until { host.screen.task.phase == .choosing })
            // Allowed later. The task still waits for the user's own Start.
            #expect(run.runner.started.isEmpty)
            host.send(.start(.act))
            #expect(await until { run.runner.started == [.act] })
            host.send(.stopTask)
            #expect(run.runner.stops == 1)
        }
    }

    @Test func onboardingPointerChoiceProtectsFailedSaveAndStaleDecline() async throws {
        try await mac { mac in
            mac.granted = [.accessibility, .inputMonitoring]
            let run = mac.launch()
            let host = try #require(run.introduction)

            // Outside .askingPointer, .declinePointer must not persist pointerAnswered.
            host.send(.declinePointer)
            #expect(run.session.preferences.value.pointerAnswered == nil && !run.session.preferences.value.driveConsent)

            // Enter .askingPointer, then corrupt saved preferences before choosing.
            host.send(.start(.act))
            #expect(host.screen.task.phase == .askingPointer)
            mac.defaults.set(Data("broken".utf8), forKey: Preferences.key)

            host.send(.allowPointer)
            #expect(host.screen.task.phase == .askingPointer)
            #expect(host.problem == "Canopy couldn’t save your choice. Nothing was changed.")
            #expect(!run.session.preferences.effective.driveConsent && run.runner.started.isEmpty && mac.asked.isEmpty)

            host.problem = nil
            host.send(.declinePointer)
            #expect(host.screen.task.phase == .askingPointer)
            #expect(host.problem == "Canopy couldn’t save your choice. Nothing was changed.")
            #expect(!run.session.preferences.effective.driveConsent && run.runner.started.isEmpty && mac.asked.isEmpty)
        }
    }

    @Test(arguments: ["Resume", "Continue after restart", "What did we do yesterday in Mail?", "Do it"])
    func rejectedFirstTaskRestoresPanelDraft(text: String) async {
        await mac { mac in
            let session = mac.launch().session
            let runner = PanelTaskRunner(session: session, showPanel: {}, lastApp: { nil })
            session.draft.text = "My unsent draft"
            session.draft.notice = "Keep this notice"
            let status = session.statusLine
            let task = session.taskView
            #expect(!runner.submit(.init(text: text, mode: .act)))
            #expect(session.draft.text == "My unsent draft")
            #expect(session.draft.notice == "Keep this notice")
            #expect(session.statusLine == status && session.taskView == task)
            #expect(!session.isRunning)
        }
    }

    @Test func stopWhileWaitingForFocusCancelsSubmission() async throws {
        try await mac { mac in
            mac.granted = [.accessibility]
            let run = mac.launch()
            let host = try #require(run.introduction)
            run.runner.waitForFocus = true
            host.send(.start(.guide))
            try #require(await until { run.runner.waitingForFocus != nil })
            host.send(.stopTask)
            run.runner.waitingForFocus?.resume()
            #expect(await until { run.runner.waitingForFocus == nil })
            #expect(run.runner.started.isEmpty && run.runner.stops == 1)
            #expect(!host.screen.task.isRunning)
        }
    }

    @Test func aTaskThatDidNotStartSaysSo() async throws {
        try await mac { mac in
            mac.granted = [.accessibility]
            let run = mac.launch()
            let host = try #require(run.introduction)
            run.runner.works = false
            host.send(.start(.guide))
            #expect(await until { !host.screen.task.isRunning })
            guard case .task(let view) = host.screen.task.phase, case .ended(.notPossible(let why)) = view.state else {
                Issue.record("No result"); return
            }
            #expect(why.contains("Nothing was changed"))
        }
    }

    // MARK: Permissions

    @Test func permissionStatesFollowMacOS() async {
        await mac { mac in
            let run = mac.launch(), watcher = run.permissions
            #expect(PermissionWatcher.interval <= .seconds(2))
            #expect(watcher.state(.screenRecording) == .missing)
            await watcher.ask(.screenRecording)
            #expect(mac.asked == [.screenRecording] && watcher.state(.screenRecording) == .waiting)
            mac.windowNames = true
            watcher.refresh()
            #expect(watcher.state(.screenRecording) == .needsReopen)
            mac.granted = [.screenRecording, .accessibility]
            let watching = Task { await watcher.watch() }
            #expect(await until { run.settings.content.permissions[.accessibility] == .allowed })
            watching.cancel()
            mac.granted = []
            #expect(mac.launch(signature: "two").permissions.state(.accessibility) == .olderCopy)
        }
    }

    // MARK: Settings rows

    @Test func everyRowSurvivesARestart() async {
        await mac { mac in
            var run = mac.launch()
            @MainActor func check<Value: Equatable>(_ field: WritableKeyPath<SettingsContent, Value>, _ value: Value) {
                var next = run.settings.content
                #expect(next[keyPath: field] != value)
                next[keyPath: field] = value
                run.settings.apply(next)
                #expect(run.settings.content[keyPath: field] == value)
                run = mac.launch()
                #expect(run.settings.content[keyPath: field] == value)
            }
            check(\.login, true)
            check(\.showPip, false)
            check(\.saveHistory, false)
            #expect(run.session.conversations.isPrivate)
            check(\.saveHistory, true)
            #expect(!run.session.conversations.isPrivate)
            check(\.pointer, true)
            check(\.speed, .quick)
            check(\.steady, true)
            check(\.limit, 4.5)
            check(\.language, .us)
            if ClaudeExternalAgentController.available {
                check(\.externalTools, true)
                #expect(mac.defaults.bool(forKey: ClaudeExternalAgentController.optInDefaultsKey))
            } else {
                var attempted = run.settings.content
                attempted.externalTools = true
                run.settings.apply(attempted)
                #expect(!run.settings.content.externalTools)
                #expect(!mac.defaults.bool(forKey: ClaudeExternalAgentController.optInDefaultsKey))
            }
            let other = TestMac()
            defer { other.erase() }
            #expect(!other.launch().settings.content.externalTools)
            run.settings.send(.localOnly(false))
            run = mac.launch()
            #expect(run.settings.content.localOnly == false)
        }
    }

    @Test func leavingAPrivateTaskDoesNotStartSaving() async {
        await mac { mac in
            let run = mac.launch()
            #expect(run.choices.setSaveHistory(false))
            run.session.conversations.setPrivate(false)
            #expect(await until { run.session.conversations.isPrivate })
        }
    }

    @Test func historyChoiceWaitsForARunningTask() async {
        await mac { mac in
            let run = mac.launch()
            run.session.isRunning = true
            var next = run.settings.content
            next.saveHistory = false
            run.settings.apply(next)
            #expect(run.settings.content.saveHistory && run.settings.content.notice != nil)
            run.settings.send(.clearHistory)
            #expect(run.settings.content.notice?.contains("nothing was deleted") == true)
        }
    }

    // MARK: Models in Settings

    @Test func backupMessageComesOnceAndGoes() async throws {
        await mac { mac in
            let run = mac.launch()
            await run.connections.look().value
            await run.connections.use("gemini:gemini-4-carbon", agreed: true)?.value
            #expect(run.connections.use("openai:gpt-6-luna", agreed: false, as: .backup) == nil)
            await run.connections.use("openai:gpt-6-luna", agreed: true, as: .backup)?.value
            #expect(run.session.plannerFallback?.providerSpec == "openai:gpt-6-luna")
            #expect(run.session.effectiveFallback(for: run.session.preferredPlannerModel!) == run.session.plannerFallback)
            #expect(run.session.preferredPlannerModel?.providerSpec == "gemini:gemini-4-carbon")

            // A model that doesn't answer changes nothing.
            mac.checks.answer = .failure(ModelReplyCheckError.rejected("offline"))
            await run.connections.use("ollama:qwen3-vl:8b", agreed: false)?.value
            #expect(run.session.plannerFallback != nil && run.connections.droppedBackup == nil)

            mac.checks.answer = .success(0)
            await run.connections.use("ollama:qwen3-vl:8b", agreed: false)?.value
            #expect(run.session.plannerFallback == nil)
            run.settings.refresh()
            #expect(run.settings.content.droppedBackup == "GPT 6 Luna")
            var next = run.settings.content
            next.droppedBackup = nil
            run.settings.apply(next)
            run.settings.refresh()
            #expect(run.settings.content.droppedBackup == nil)
        }
    }

    @Test func backupsNeverMoveToAnotherKindOfCost() {
        func model(_ spec: String) -> PlannerModelSelection { PlannerModelSelection(providerSpec: spec)! }
        let local = model("ollama:a"), key = model("openai:b"), plan = model("grok-acp:c")
        #expect(!LiveSessionController.canBackUp(local, with: key) && !LiveSessionController.canBackUp(local, with: plan))
        #expect(!LiveSessionController.canBackUp(plan, with: key) && !LiveSessionController.canBackUp(key, with: plan))
        #expect(!LiveSessionController.canBackUp(key, with: key))
        #expect(LiveSessionController.canBackUp(key, with: local) && LiveSessionController.canBackUp(plan, with: local))
        #expect(LiveSessionController.canBackUp(key, with: model("gemini:d")))
    }

    @Test func antigravityRequiresVerificationAgreementAndHandlesSuspendedAccess() async throws {
        try await mac { mac in
            let id = ModelAccountCheck.antigravity.rawValue
            let unverified = ScriptedChecks.connection(#"{"route_id":"antigravity-acp","name":"Antigravity","recipient":"Google","local":false,"installed":true,"usable":false,"code":"tools_unverified","detail":"Unverified","models":[]}"#)
            mac.checks.findings = ModelFindings(connections: [unverified])
            let run = mac.launch()
            await run.connections.look().value
            let blocked = try #require(run.connections.entry(id))
            #expect(blocked.toolsUnverified && !blocked.canUse)
            #expect(blocked.selection == nil)
            #expect(run.connections.signIn(id) == nil)
            #expect(run.connections.use(id, agreed: true) == nil)
            run.settings.refresh()
            #expect(run.settings.content.status(blocked.row).contains(ModelAccountCheck.antigravityUnavailable))
            #expect(!run.settings.content.canChoose(blocked.row))

            let suspended = ScriptedChecks.connection(#"{"route_id":"antigravity-acp","name":"Antigravity","recipient":"Google","local":false,"installed":true,"signed_in":true,"usable":false,"code":"access_denied","detail":"Your Google Antigravity access is suspended. Check your account or appeal with Google.","models":[]}"#)
            mac.checks.findings = ModelFindings(connections: [suspended])
            await run.connections.look(askAbout: id).value
            let denied = try #require(run.connections.entry(id))
            #expect(!denied.canUse)
            #expect(denied.note == ModelAccountCheck.antigravitySuspended)

            let ready = ScriptedChecks.connection(#"{"route_id":"antigravity-acp","name":"Antigravity","recipient":"Google","local":false,"installed":true,"signed_in":true,"usable":false,"code":"billing_unverified","detail":"Plan","models":["gemini-4-neon-high"]}"#)
            mac.checks.findings = ModelFindings(connections: [ready])
            await run.connections.look(askAbout: id).value
            let signedIn = try #require(run.connections.entry(id))
            #expect(signedIn.canUse)
            #expect(signedIn.charge?.contains("overages") == true)
            #expect(signedIn.charge?.contains("improve products") == true)
            #expect(signedIn.charge?.contains("Antigravity sign-in on this Mac") == true)
        }
    }

    @Test func antigravityDisconnectNeverSignsOutAndBothWithdrawTheAgreement() async throws {
        try await mac { mac in
            let id = ModelAccountCheck.antigravity.rawValue
            mac.checks.findings = ModelFindings(connections: [ScriptedChecks.connection(#"{"route_id":"antigravity-acp","name":"Antigravity","recipient":"Google","local":false,"installed":true,"signed_in":true,"usable":false,"code":"billing_unverified","detail":"Plan","models":["fixture"]}"#)])
            let run = mac.launch()
            for signOut in [false, true] {
                await run.connections.look(askAbout: id).value
                await run.connections.use(id, agreed: true)?.value
                #expect(run.session.preferredPlannerModel?.providerSpec == "antigravity-acp:fixture")
                let before = mac.checks.asked.count
                if signOut {
                    await run.connections.signOut(.antigravity).value
                } else {
                    await run.connections.disconnect("Google")?.value
                }
                let asked = mac.checks.asked.dropFirst(before)
                #expect(asked.contains("disconnect " + id) == !signOut)
                #expect(asked.contains("sign out " + id) == signOut)
                #expect(run.session.preferredPlannerModel == nil)
                #expect(run.session.preferences.value.providerManagedPlannerModel == nil)
                #expect(run.connections.use(id, agreed: false) == nil)
                #expect(run.connections.planMessage?.contains(signOut ? "Signed out" : "stay signed in") == true)
            }
        }
    }

    @Test func codexRequiresAgreementAndWithdrawalClearsIt() async throws {
        try await mac { mac in
            let unsupported = ScriptedChecks.connection(#"{"route_id":"codex-app-server","name":"Codex","recipient":"OpenAI","local":false,"installed":true,"signed_in":true,"usable":false,"code":"account_address_unsupported","detail":"fixture","models":[]}"#)
            let blocked = try #require(ModelConnections.entries(from: ModelFindings(connections: [unsupported])).first)
            #expect(!blocked.canUse)
            #expect(blocked.note == CodexDevice.unsupportedAddress)
            let locked = ScriptedChecks.connection(#"{"route_id":"codex-app-server","name":"Codex","recipient":"OpenAI","local":false,"installed":true,"usable":false,"code":"busy","detail":"Another Codex check is running. Try again when it finishes.","models":[]}"#)
            let busy = try #require(ModelConnections.entries(from: ModelFindings(connections: [locked])).first)
            #expect(!busy.canUse && busy.row.state == .blocked(.busy))
            let id = "codex-app-server"
            let plan = ScriptedChecks.connection(#"{"route_id":"codex-app-server","name":"Codex","recipient":"OpenAI","local":false,"installed":true,"signed_in":true,"usable":false,"code":"billing_unverified","detail":"Plan","models":["fixture"]}"#)
            mac.checks.findings = ModelFindings(connections: [locked])
            let run = mac.launch()
            await run.connections.look(askAbout: id).value
            run.settings.refresh()
            #expect(run.settings.content.status(busy.row) == "Another Codex check is running. Try again when it finishes.")
            mac.checks.findings = ModelFindings(connections: [plan])
            await run.connections.look(askAbout: id).value
            let row = try #require(run.connections.entry(id))
            #expect(row.charge?.contains("extra credits") == true)
            #expect(row.charge?.contains("signed-in tool list") == true)
            #expect(row.charge?.contains("OpenAI’s servers") == true)
            #expect(row.charge?.contains("one extra request") == true)
            #expect(row.charge?.contains("Stop can’t undo") == true)
            #expect(run.connections.use(id, agreed: false) == nil)
            #expect(run.session.preferences.value.providerManagedPlannerModel == nil)
            await run.connections.use(id, agreed: true)?.value
            #expect(run.session.preferredPlannerModel?.providerSpec == "codex-app-server:fixture")
            #expect(run.session.preferences.value.providerManagedPlannerModel == "codex-app-server:fixture")
            run.connections.removePlan("OpenAI")
            #expect(run.session.preferredPlannerModel == nil)
            #expect(run.session.preferences.value.providerManagedPlannerModel == nil)
            #expect(run.connections.use(id, agreed: false) == nil)
        }
    }

    @Test func unverifiedPlansStayPausedAndClaudePlanIsNotListed() async {
        await mac { mac in
            let run = mac.launch()
            await run.connections.look().value
            #expect(run.connections.entry("claude-code") == nil)
            #expect(run.connections.entry("codex-app-server")?.canUse == false)
            #expect(run.connections.use("codex-app-server", agreed: true) == nil)
            run.settings.refresh()
            #expect(run.settings.content.toolsUnverified == ["codex-app-server"])
            #expect(run.connections.entry("ollama:qwen3-vl:8b")?.row.recommended == "This model answered on this Mac")
            #expect(run.connections.entries.filter { $0.row.recommended != nil }.count == 1)
        }
    }

    @Test(arguments: ["codex-acp", "codex-app-server"])
    func disconnectAndSignOutAreSeparate(route: String) async throws {
        try await mac { mac in
            let run = mac.launch()
            await run.connections.look().value
            @MainActor func usePlan() {
                #expect(run.session.preferences.update {
                    $0.localOnly = false
                    $0.subscriptionAllowCloud = true
                    $0.preferredPlannerModel = route + ":chat"
                })
                run.settings.refresh()
                #expect(run.settings.content.agreements == ["OpenAI"])
                #expect(run.settings.content.active?.id == "codex-app-server")
            }
            @MainActor func forgotten() -> Bool {
                run.session.preferredPlannerModel == nil && !run.session.preferences.value.subscriptionAllowCloud
            }
            usePlan()
            run.settings.send(.removePlan("OpenAI"))
            #expect(forgotten())
            #expect(await until { run.connections.planMessage != nil })
            #expect(mac.checks.asked == ["disconnect codex-app-server"])
            run.settings.refresh()
            #expect(run.settings.content.planMessage == ModelAccountCheck.codex.disconnectedMessage)

            usePlan()
            await run.connections.signOut(.codex).value
            #expect(forgotten())
            #expect(mac.checks.asked == ["disconnect codex-app-server", "sign out codex-app-server"])
            #expect(run.connections.planMessage == ModelAccountCheck.codex.signedOutMessage)
        }
    }

    private static let readyCodex = ScriptedChecks.connection(#"{"route_id":"codex-app-server","name":"Codex","recipient":"OpenAI","local":false,"installed":true,"signed_in":true,"usable":true,"code":"ready","detail":"OpenAI may charge for extra usage.","models":["chat"],"provider_spec":"codex-app-server:chat"}"#)

    @Test func failedDisconnectAndSignOutCanBeTriedAgain() async throws {
        await mac { mac in
            let run = mac.launch()
            await run.connections.look().value
            @MainActor func refreshed() -> SettingsContent { run.settings.refresh(); return run.settings.content }
            #expect(run.session.preferences.update {
                $0.localOnly = false
                $0.subscriptionAllowCloud = true
                $0.preferredPlannerModel = "codex-app-server:chat"
            })
            mac.checks.planAnswer = .failure(PlanProblem(message: "Codex is still busy."))
            let first = run.connections.disconnect("OpenAI")
            // Busy, not gone, and a second press joins the first.
            #expect(refreshed().endingPlans == ["OpenAI"] && refreshed().planCompanies == ["OpenAI"])
            _ = run.connections.disconnect("OpenAI")
            await first?.value
            await run.connections.look().value
            #expect(mac.checks.asked == ["disconnect codex-app-server"])
            #expect(run.session.preferredPlannerModel == nil)
            #expect(refreshed().endingPlans.isEmpty && refreshed().planMessage == "Codex is still busy.")
            #expect(refreshed().planCompanies == ["OpenAI"] && refreshed().canDisconnect("OpenAI"))

            // Only the part that failed stays: a later Disconnect does not finish a failed Sign out.
            await run.connections.signOut(.codex).value
            mac.checks.planAnswer = .success(())
            await run.connections.disconnect("OpenAI")?.value
            #expect(refreshed().planCompanies == ["OpenAI"] && !refreshed().canDisconnect("OpenAI"))
            await run.connections.signOut(.codex).value
            #expect(refreshed().planCompanies.isEmpty)
        }
    }

    @Test func aPlanMessageGoesWhenThatPlanIsUsedAgain() async throws {
        await mac { mac in
            mac.checks.findings = ModelFindings(connections: [Self.readyCodex])
            let run = mac.launch()
            await run.connections.look().value
            @MainActor func shown() -> String? { run.settings.refresh(); return run.settings.content.planMessage }

            await run.connections.signOut(.codex).value
            await run.connections.look().value
            #expect(shown() == ModelAccountCheck.codex.signedOutMessage)
            await run.connections.signIn("codex-app-server")?.value
            #expect(shown() == nil)

            await run.connections.disconnect("OpenAI")?.value
            await run.connections.look().value
            #expect(shown() != nil)
            await run.connections.use("codex-app-server", agreed: true)?.value
            #expect(run.connections.planMessage == nil && shown() == nil)

            // Chosen in the panel's picker instead of Settings.
            await run.connections.disconnect("OpenAI")?.value
            #expect(shown() != nil)
            #expect(run.session.preferences.update {
                $0.localOnly = false
                $0.subscriptionAllowCloud = true
                $0.preferredPlannerModel = "codex-acp:chat"
            })
            #expect(shown() == nil)

            // Another company's message stays.
            await run.connections.signOut(.grok).value
            await run.connections.signIn("codex-app-server")?.value
            #expect(shown() == ModelAccountCheck.grok.signedOutMessage)
        }
    }

    @Test func signInDuringATaskOrLiveCaptureSaysWhatToDo() async throws {
        await mac { mac in
            mac.checks.findings = ModelFindings(connections: [Self.readyCodex])
            let run = mac.launch()
            await run.connections.look().value
            @MainActor func shown() -> String? { run.settings.refresh(); return run.settings.content.codexMessage }

            run.session.isRunning = true
            #expect(run.connections.signIn("codex-app-server") == nil)
            #expect(shown() == "Finish or stop the current task, then sign in to Codex.")
            run.session.isRunning = false

            for live in [\LiveSessionController.micEnabled, \.screenCaptureEnabled] {
                run.session[keyPath: live] = true
                #expect(run.connections.signIn("codex-app-server") == nil)
                #expect(shown() == "Turn off live voice and screen, then sign in to Codex.")
                run.session[keyPath: live] = false
            }
            #expect(mac.checks.asked.isEmpty)

            await run.connections.signIn("codex-app-server")?.value
            #expect(mac.checks.asked == ["sign in codex-app-server", "account codex-app-server"])
            #expect(shown() == nil)
        }
    }

    private static let readyAntigravity = ScriptedChecks.connection(#"{"route_id":"antigravity-acp","name":"Antigravity","recipient":"Google","local":false,"installed":true,"signed_in":true,"usable":true,"code":"ready","detail":"Uses your Google plan.","models":["gemini"],"provider_spec":"antigravity-acp:gemini"}"#)

    @Test func antigravitySignInFeedbackStaysVisibleWhenGoogleIsInUse() async throws {
        await mac { mac in
            mac.checks.findings = ModelFindings(connections: [Self.readyAntigravity])
            let run = mac.launch()
            await run.connections.look().value
            @MainActor func refreshed() -> SettingsContent { run.settings.refresh(); return run.settings.content }

            // Google as main model.
            #expect(run.session.preferences.update {
                $0.localOnly = false
                $0.subscriptionAllowCloud = true
                $0.preferredPlannerModel = "antigravity-acp:gemini"
                $0.plannerFallback = nil
            })
            #expect(refreshed().agreements == ["Google"])

            run.session.isRunning = true
            #expect(run.connections.signIn("antigravity-acp") == nil)
            #expect(refreshed().planMessage == "Finish or stop the current task, then sign in to Antigravity.")
            run.session.isRunning = false

            for live in [\LiveSessionController.micEnabled, \.screenCaptureEnabled] {
                run.session[keyPath: live] = true
                #expect(run.connections.signIn("antigravity-acp") == nil)
                #expect(refreshed().planMessage == "Turn off live voice and screen, then sign in to Antigravity.")
                run.session[keyPath: live] = false
            }

            // Google as fallback model.
            #expect(run.session.preferences.update {
                $0.localOnly = false
                $0.subscriptionAllowCloud = true
                $0.preferredPlannerModel = "ollama:llama3"
                $0.plannerFallback = "antigravity-acp:gemini"
            })
            #expect(refreshed().agreements == ["Google"])

            run.session.isRunning = true
            #expect(run.connections.signIn("antigravity-acp") == nil)
            #expect(refreshed().planMessage == "Finish or stop the current task, then sign in to Antigravity.")
            run.session.isRunning = false
            #expect(mac.checks.asked.isEmpty)

            // Normal sign-in clears the message.
            await run.connections.signIn("antigravity-acp")?.value
            #expect(mac.checks.asked == ["sign in antigravity-acp", "account antigravity-acp"])
            #expect(refreshed().planMessage == nil)

            // Disconnect/Sign out messages still hide once Google is chosen again.
            await run.connections.disconnect("Google")?.value
            #expect(refreshed().planMessage == ModelAccountCheck.antigravity.disconnectedMessage)
            #expect(run.session.preferences.update {
                $0.localOnly = false
                $0.subscriptionAllowCloud = true
                $0.preferredPlannerModel = "antigravity-acp:gemini"
            })
            #expect(refreshed().agreements == ["Google"])
            #expect(refreshed().planMessage == nil)
        }
    }

    @Test func aFailedSignOutNeverSaysItWorked() async throws {
        await mac { mac in
            let run = mac.launch()
            mac.checks.planAnswer = .failure(PlanProblem(message: "You’re still signed in on this Mac."))
            await run.connections.signOut(.antigravity).value
            #expect(run.connections.planMessage == "You’re still signed in on this Mac.")
            mac.checks.planAnswer = .failure(ModelConnectionError.helperUnavailable)
            await run.connections.signOut(.antigravity).value
            #expect(run.connections.planMessage?.contains("couldn’t finish") == true)
            // Disconnect never reaches the shared sign-in.
            mac.checks.planAnswer = .success(())
            await run.connections.disconnect("Google")?.value
            #expect(mac.checks.asked == ["sign out antigravity-acp", "sign out antigravity-acp", "disconnect antigravity-acp"])
        }
    }

    @Test func clearingBackupDiscardsLateReplacement() async throws {
        try await mac { mac in
            let run = mac.launch()
            await run.connections.look().value
            let main = "gemini:gemini-4-carbon", backup = "openai:gpt-6-luna"
            await run.connections.use(main, agreed: true)?.value
            await run.connections.use("ollama:qwen3-vl:8b", agreed: true, as: .backup)?.value
            try #require(run.session.plannerFallback != nil)
            mac.checks.pauseNextReply()
            defer { mac.checks.releaseReply() }
            let replacement = try #require(run.connections.use(backup, agreed: true, as: .backup))
            try #require(await until { mac.checks.isWaiting })
            run.settings.send(.alternative(nil))
            #expect(replacement.isCancelled && !run.connections.canRetry(backup))
            mac.checks.releaseReply()
            await replacement.value
            #expect(run.session.preferredPlannerModel?.providerSpec == main)
            #expect(run.session.plannerFallback == nil && mac.launch().session.plannerFallback == nil)
        }
    }

    @Test func taskCanReserveWhileReplyIsPending() async throws {
        try await mac { mac in
            let run = mac.launch()
            await run.connections.look().value
            mac.checks.pauseNextReply()
            defer { mac.checks.releaseReply() }
            let check = try #require(run.connections.use("openai:gpt-6-luna", agreed: true))
            try #require(await until { mac.checks.isWaiting })
            let session = run.session
            #expect(mac.checks.budgets == [0.01] && session.remainingAllowance == 1.99)
            session.isRunning = true
            await session.handleServerEvent(.budgetReservation(UUID(), committedUSD: 0.75))
            #expect(session.isRunning && session.committedUSD == 0.75)
            mac.checks.releaseReply()
            await check.value
            #expect(session.isRunning && session.remainingAllowance == 1.25)
            session.isRunning = false
        }
    }

    @Test func localOnlyDiscardsALatePaidAnswer() async throws {
        try await mac { mac in
            let run = mac.launch()
            await run.connections.look().value
            run.settings.send(.localOnly(false))
            run.session.committedUSD = 0.5
            run.session.hintReservationsUSD = 0.25
            mac.checks.answer = .success(0.005)
            mac.checks.pauseNextReply()
            defer { mac.checks.releaseReply() }
            let id = "openai:gpt-6-luna"
            let task = try #require(run.connections.use(id, agreed: true))
            try #require(await until { mac.checks.isWaiting })
            #expect(mac.checks.budgets == [0.01])
            #expect(run.session.remainingAllowance == 1.24)
            run.settings.send(.localOnly(true))
            #expect(task.isCancelled && !run.connections.isChecking)
            mac.checks.releaseReply()
            await task.value
            #expect(run.session.plannerLocalOnly && run.session.preferredPlannerModel == nil)
            #expect(!run.connections.canRetry(id))
            #expect(abs(run.session.remainingAllowance - 1.245) < 0.000001)
            #expect(mac.launch().session.plannerLocalOnly)
        }
    }

    @Test func paidCheckWaitsForCurrentTaskAndUsesItsFinalAllowance() async throws {
        try await mac { mac in
            let run = mac.launch()
            await run.connections.look().value
            run.session.isRunning = true
            let check = try #require(run.connections.use("openai:gpt-6-luna", agreed: true))
            await settle()
            #expect(mac.checks.asked.isEmpty && run.session.replyReservationsUSD == 0)
            await run.session.handleServerEvent(.budgetReservation(UUID(), committedUSD: 1.995))
            #expect(run.session.isRunning && run.session.committedUSD == 1.995)
            run.session.isRunning = false
            await check.value
            try #require(mac.checks.budgets.count == 1)
            #expect(abs(mac.checks.budgets[0] - 0.005) < 0.000001)
        }
    }

    @Test func localOnlyCancelsDeferredCheck() async throws {
        try await mac { mac in
            let run = mac.launch()
            await run.connections.look().value
            run.session.isRunning = true
            let check = try #require(run.connections.use("openai:gpt-6-luna", agreed: true))
            await settle()
            run.settings.send(.localOnly(true))
            run.session.isRunning = false
            await check.value
            #expect(mac.checks.asked.isEmpty && !run.connections.isChecking)
            #expect(run.session.replyReservationsUSD == 0)
        }
    }

    @Test func introductionRetriesBackupChosenInSettings() async throws {
        try await mac { mac in
            let run = mac.launch()
            let host = try #require(run.introduction)
            await run.connections.look().value
            let main = "gemini:gemini-4-carbon", backup = "openai:gpt-6-luna"
            await run.connections.use(main, agreed: true)?.value
            mac.checks.answer = .failure(ModelReplyCheckError.rejected("timeout"))
            let row = try #require(run.connections.entry(backup)?.row)
            run.settings.send(.alternative(row))
            try #require(await until { run.connections.failed == backup })
            mac.checks.answer = .success(0)
            host.send(.tryAgain(backup))
            #expect(await until { !run.connections.isChecking })
            #expect(run.session.preferredPlannerModel?.providerSpec == main)
            #expect(run.session.plannerFallback?.providerSpec == backup)
        }
    }

    @Test func retryKeepsTheBackupRole() async throws {
        try await mac { mac in
            let run = mac.launch()
            await run.connections.look().value
            let main = "gemini:gemini-4-carbon"
            await run.connections.use(main, agreed: true)?.value
            for backup in ["openai:gpt-6-luna", "ollama:qwen3-vl:8b"] {
                mac.checks.answer = .failure(ModelReplyCheckError.rejected("timeout"))
                await run.connections.use(backup, agreed: true, as: .backup)?.value
                let entry = try #require(run.connections.entry(backup))
                mac.checks.answer = .success(0)
                run.settings.send(.check(entry.row))
                #expect(await until { !run.connections.isChecking })
                #expect(run.session.preferredPlannerModel?.providerSpec == main)
                #expect(run.session.plannerFallback?.providerSpec == backup)
            }
        }
    }

    @Test func taskCannotSpendReplyReservationsTwice() async throws {
        try await mac { mac in
            let run = mac.launch()
            await run.connections.look().value
            mac.checks.answer = .success(0.005)
            await run.connections.use("openai:gpt-6-luna", agreed: true)?.value
            let session = run.session
            session.connectionOffsetUSD = session.outsideTaskUSD
            session.isRunning = true
            let report = try #require(BrainServerEvent.parse(jsonString:
                #"{"type":"budget.update","data":{"calls":1,"input_tokens":1,"output_tokens":1,"spent_usd":0.25,"max_usd":1.995,"remaining_usd":1.745}}"#))
            await session.handleServerEvent(report)
            #expect(abs(session.remainingAllowance - 1.745) < 0.000001)
            await session.handleServerEvent(.budgetReservation(UUID(), committedUSD: 1.996))
            #expect(!session.isRunning && session.blocker == .chargesUnclear(canAccept: false))
        }
    }

    @Test func eachCheckLeavesLessOfTheLimit() async throws {
        await mac { mac in
            let run = mac.launch()
            await run.connections.look().value
            mac.checks.answer = .success(0.005)
            await run.connections.use("openai:gpt-6-luna", agreed: true)?.value
            mac.checks.answer = .failure(ModelReplyCheckError.rejected("timeout", reservedUSD: 0.0025))
            await run.connections.use("gemini:gemini-4-carbon", agreed: true)?.value
            await run.connections.use("gemini:gemini-4-carbon", agreed: false)?.value
            #expect(mac.checks.budgets == [0.01, 0.01, 0.01])
            #expect(abs(run.session.remainingAllowance - 1.99) < 0.000001)
        }
    }

    @Test func removingAKeyStopsTheModelThatNeedsIt() async throws {
        await mac { mac in
            let run = mac.launch()
            await run.connections.look().value
            let candidate = APIKeyCandidate(company: "OpenAI", model: "gpt-6-luna")!
            let failure = await run.connections.testAndUse(candidate, key: "fixture")
            #expect(failure == nil)
            #expect(run.connections.savedKeys == ["OpenAI"])
            await run.connections.look().value
            await run.connections.use("openai:gpt-6-luna", agreed: true)?.value
            #expect(run.session.hasPlannerModel)
            run.settings.send(.removeKey("OpenAI"))
            #expect(!run.session.hasPlannerModel && run.connections.savedKeys.isEmpty)
            #expect(run.connections.use("openai:gpt-6-luna", agreed: false) == nil)
        }
    }

    @Test func keepingEverythingHerePausesAnOnlineModelUntilTheSheetIsAnswered() async throws {
        await mac { mac in
            let run = mac.launch()
            await run.connections.look().value
            await run.connections.use("openai:gpt-6-luna", agreed: true)?.value
            run.settings.send(.localOnly(true))
            #expect(run.settings.content.onlinePaused && run.settings.content.localOnly)
            run.settings.send(.localOnly(false))
            #expect(run.settings.content.localOnly && run.settings.content.notice != nil)
            await run.connections.use("openai:gpt-6-luna", agreed: true)?.value
            run.settings.refresh()
            #expect(!run.settings.content.onlinePaused && !run.settings.content.localOnly)
        }
    }

    @Test func goingOnlineAgainNamesEveryCompanyFirst() async throws {
        await mac { mac in
            let run = mac.launch()
            await run.connections.look().value
            await run.connections.use("gemini:gemini-3.5-flash-lite", agreed: true)?.value
            await run.connections.use("openai:gpt-6-luna", agreed: true, as: .backup)?.value
            run.settings.send(.localOnly(true))
            guard let shown = run.settings.content.online else { Issue.record("Nothing to confirm"); return }
            #expect(shown.companies == ["Google", "OpenAI"])
            run.settings.send(.goOnline(.init(revision: shown.revision, providers: shown.providers, companies: ["Google"])))
            #expect(run.settings.content.localOnly && run.settings.content.notice != nil)
            run.settings.send(.goOnline(shown))
            #expect(!run.settings.content.localOnly && run.settings.content.online == nil)
            #expect(run.settings.content.recipients == ["Google", "OpenAI"])
        }
    }

    @Test func changingCompanyWhileOnlineStaysOnlineOnlyForWhatTheSheetNamed() async throws {
        await mac { mac in
            let run = mac.launch()
            await run.connections.look().value
            await run.connections.use("gemini:gemini-3.5-flash-lite", agreed: true)?.value
            await run.connections.use("openai:gpt-6-luna", agreed: true)?.value
            run.settings.refresh()
            #expect(run.settings.content.recipients == ["OpenAI"] && !run.settings.content.onlinePaused)
            #expect(run.session.plannerRoutes.confirmed && run.session.routeRefusal == nil)
            #expect(mac.launch().session.plannerRoutes.confirmed)
            // Changed without a sheet: nothing goes online.
            run.session.preferences.update { $0.preferredPlannerModel = "gemini:gemini-3.5-flash-lite" }
            #expect(run.session.plannerLocalOnly && run.session.needsOnlineConfirmation)
        }
    }

    @Test func aBackupTheSheetDidNotNameNeverComesOnline() async throws {
        await mac { mac in
            let run = mac.launch()
            await run.connections.look().value
            await run.connections.use("gemini:gemini-3.5-flash-lite", agreed: true)?.value
            await run.connections.use("openai:gpt-6-luna", agreed: true, as: .backup)?.value
            run.settings.send(.localOnly(true))
            await run.connections.use("gemini:gemini-3.5-flash-lite", agreed: true)?.value
            run.settings.refresh()
            #expect(run.session.plannerFallback == nil && run.settings.content.recipients == ["Google"])
            #expect(run.settings.content.droppedBackup != nil)
        }
    }

    @Test func modelsChangedOutsideCanopyAreExplained() async {
        await mac { mac in
            let first = mac.launch()
            await first.connections.look().value
            await first.connections.use("openai:gpt-6-luna", agreed: true)?.value
            mac.defaults.set("gemini:gemini-3.5-flash-lite", forKey: "canopy.preferredPlannerModel")
            let run = mac.launch()
            #expect(run.settings.content.chooseAgain && !run.session.hasPlannerModel && run.settings.content.localOnly)
            await run.connections.look().value
            await run.connections.use("ollama:qwen3-vl:8b", agreed: false)?.value
            run.settings.refresh()
            #expect(!run.settings.content.chooseAgain)
        }
    }

    // MARK: Models that no longer exist

    @Test func retiredModelsAreFoundAndExplained() async {
        await mac { mac in
            mac.defaults.set("gemini:gemini-2.5-flash", forKey: "canopy.preferredPlannerModel")
            let run = mac.launch()
            #expect(!run.session.hasPlannerModel)
            #expect(run.settings.content.retired == "Gemini 2.5 Flash")
            await run.connections.look().value
            await run.connections.use("ollama:qwen3-vl:8b", agreed: false)?.value
            run.settings.refresh()
            #expect(run.settings.content.retired == nil)
        }
    }

    @Test func retiredListMatchesTheHelper() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("brain/src/canopy_brain/egress/catalog.py"), encoding: .utf8)
        let block = try #require(source.components(separatedBy: "UNAVAILABLE = {").last?.components(separatedBy: "\n}").first)
        let specs = block.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
            .flatMap { $0.matches(of: /"([^"]+)"/).map { String($0.output.1) } }
        #expect(!specs.isEmpty && Set(specs) == RetiredModels.all)
        #expect(!RetiredModels.exists("Gemini:gemini-2.5-flash") && RetiredModels.exists("ollama:gemini-2.5-flash"))
    }

    // MARK: Models on this Mac

    @Test func onlyModelsThatReallyRunHereAreConfirmed() async {
        let check = LocalModelCheck { request in
            #expect(request.url?.host == "127.0.0.1")
            let body = request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? ""
            switch request.url!.path {
            case "/api/tags":
                return Data(#"{"models":[{"name":"chat:8b","size":5000000000},{"name":"far:8b","size":400,"remote_host":"https://ollama.com:443"},{"name":"alias:1","size":5000000000},{"name":"embed:1","size":90000000},{"name":"big-cloud","size":5000000000}]}"#.utf8)
            case "/api/show":
                if body.contains("alias") { return Data(#"{"capabilities":["completion"],"remote_model":"far"}"#.utf8) }
                return Data((body.contains("embed") ? #"{"capabilities":["embedding"]}"# : #"{"capabilities":["completion","vision"]}"#).utf8)
            case "/api/v0/models":
                return Data(#"{"data":[{"id":"a","type":"vlm","state":"loaded"},{"id":"b","type":"llm","state":"not-loaded"},{"id":"c","type":"embeddings","state":"loaded"}]}"#.utf8)
            default: return Data(#"{"data":[{"id":"served","owned_by":"vllm"},{"id":"proxy","owned_by":"openai"}]}"#.utf8)
            }
        }
        #expect(await check.confirmed() == ["ollama-local": ["chat:8b"], "lmstudio-local": ["a"], "vllm-local": ["served"]])
        let off = LocalModelCheck { _ in throw URLError(.cannotConnectToHost) }
        #expect(await off.confirmed().isEmpty)
    }

    // MARK: Deleting

    @Test func activeVoiceKeepsHistoryAndDraftUntilDeletionIsRetried() async throws {
        try await mac { mac in
            let run = mac.launch(), store = run.session.conversations
            let entry = try #require(store.begin(goal: "Old", mode: "guide"))
            store.finish(entry, status: .completed)
            let file = mac.folder.appendingPathComponent("Conversations/history.json")
            let saved = try Data(contentsOf: file)
            run.session.draft.text = "Unsent"

            // Stop synchronously before the shortcut can request microphone access.
            let voice = run.session.reviewedVoice
            _ = voice.beginShortcut(stillHeld: { false }) { _ in Issue.record("Unexpected transcript") }
            #expect(voice.isActive)
            run.settings.send(.clearHistory)
            #expect(voice.isActive)
            voice.stop()
            #expect(run.settings.content.notice?.contains("Nothing was deleted") == true)
            #expect(try Data(contentsOf: file) == saved)
            #expect(run.session.draft.text == "Unsent")

            run.session.micEnabled = true
            run.settings.send(.clearHistory)
            #expect(run.session.micEnabled)
            run.session.micEnabled = false
            #expect(try Data(contentsOf: file) == saved)
            #expect(run.session.draft.text == "Unsent")
            #expect(store.conversations.map(\.title) == ["Old"])

            store.newConversation()
            let next = try #require(store.begin(goal: "Next", mode: "guide"))
            store.finish(next, status: .completed)
            let reopened = mac.launch()
            #expect(Set(reopened.session.conversations.conversations.map(\.title)) == ["Old", "Next"])
            reopened.settings.send(.clearHistory)
            #expect(reopened.session.conversations.conversations.isEmpty)
            #expect(mac.launch().session.conversations.conversations.isEmpty)
        }
    }

    @Test func recoveryCleanupFailureStillClearsOpenHistory() async throws {
        try await mac { mac in
            let run = mac.launch(), store = run.session.conversations
            let entry = try #require(store.begin(goal: "Old", mode: "guide"))
            store.finish(entry, status: .completed)
            let previous = mac.folder.appendingPathComponent("RunHistory/Previous History")
            try Data().write(to: previous)
            run.settings.send(.clearHistory)
            #expect(run.settings.content.notice?.contains("recovery copies") == true)
            #expect(store.conversations.isEmpty)
            let next = try #require(store.begin(goal: "Next", mode: "guide"))
            store.finish(next, status: .completed)
            #expect(mac.launch().session.conversations.conversations.map(\.title) == ["Next"])
        }
    }

    @Test func deletingHistoryEmptiesTheOpenWindowsToo() async throws {
        try await mac { mac in
            let run = mac.launch()
            let store = run.session.conversations
            let entry = try #require(store.begin(goal: "Open Notes", mode: "guide"))
            store.finish(entry, status: .completed)
            #expect(!run.session.conversations.conversations.isEmpty)
            run.settings.send(.clearHistory)
            #expect(run.session.conversations.conversations.isEmpty)
            #expect(mac.launch().session.conversations.conversations.isEmpty)
        }
    }

    @Test func historyDeletedWhileNothingIsSavedNeverComesBack() async throws {
        try await mac { mac in
            let run = mac.launch(), store = run.session.conversations
            let entry = try #require(store.begin(goal: "Open Notes", mode: "guide"))
            store.finish(entry, status: .completed)
            var next = run.settings.content
            next.saveHistory = false
            run.settings.apply(next)
            #expect(store.isPrivate)
            run.settings.send(.clearHistory)
            next = run.settings.content
            next.saveHistory = true
            run.settings.apply(next)
            #expect(!store.isPrivate && store.conversations.isEmpty)
            store.newConversation()
            #expect(!mac.launch().session.conversations.conversations.contains { !$0.entries.isEmpty })
        }
    }

    // MARK: Windows

    @Test func windowsAreBuiltWithoutShowingThem() {
        _ = NSApplication.shared
        let delegate = CanopyAppDelegate()
        let first = delegate.onboardingWindow(startingAt: .permissions)
        #expect(!first.isVisible && !first.isRestorable && first === delegate.onboardingWindow(startingAt: nil))
        #expect(first.contentLayoutRect.size == Theme.Size.onboarding)
        let settings = delegate.settingsWindowForPresentation()
        #expect(!settings.isVisible && settings === delegate.settingsWindowForPresentation())
        #expect(settings.contentLayoutRect.size == Theme.Size.settings)
        first.close()
        settings.close()
    }

    private func until(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<300 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}

/// Real hosts with scripted answers, drawn for review.
@MainActor
struct StartupPictureTests {
    @Test func screensWithRealValues() async throws {
        let mac = TestMac()
        defer { mac.erase() }
        mac.granted = [.accessibility]
        var run = mac.launch()
        await run.connections.look().value
        func settings(_ name: String, _ page: SettingsScreen.Page) throws {
            run.settings.refresh()
            for look in RenderSupport.Look.both {
                let view = SettingsScreen(content: .constant(run.settings.content), page: page, send: { _ in }, saveKey: { _, _ in nil })
                let image = try RenderSupport.image(of: view, size: Theme.Size.settings, look: look)
                #expect(RenderSupport.colourCount(image, step: 15) > 10)
                try RenderSupport.save(image, "host-\(name)-\(look.name)")
            }
        }
        for page in SettingsScreen.Page.allCases { try settings(page.rawValue.lowercased(), page) }
        await run.connections.use("gemini:gemini-3.5-flash-lite", agreed: true)?.value
        await run.connections.use("openai:gpt-6-luna", agreed: true, as: .backup)?.value
        try settings("model-online-backup", .model)
        try settings("privacy-online", .privacy)
        for look in RenderSupport.Look.both {
            let view = SettingsScreen(content: .constant(run.settings.content), page: .model, send: { _ in }, saveKey: { _, _ in nil }).defaultScrollAnchor(.bottom)
            try RenderSupport.save(try RenderSupport.image(of: view, size: Theme.Size.settings, look: look), "host-model-bottom-\(look.name)")
        }
        run.settings.send(.localOnly(true))
        try settings("model-paused", .model)
        try RenderSupport.pictures("sheet-online-again", of: OnlineAgreement(companies: run.settings.content.online?.companies ?? []) {})
        await run.connections.use("gemini:gemini-3.5-flash-lite", agreed: true)?.value
        await run.connections.use("openai:gpt-6-luna", agreed: true, as: .backup)?.value
        await run.connections.use("ollama:qwen3-vl:8b", agreed: false)?.value
        try settings("model-backup-dropped", .model)
        mac.defaults.removePersistentDomain(forName: mac.suite)
        mac.defaults.set("openai:gpt-5", forKey: "canopy.preferredPlannerModel")
        run = mac.launch()
        await run.connections.look().value
        try settings("model-retired", .model)

        mac.defaults.removePersistentDomain(forName: mac.suite)
        let setup = mac.launch()
        let host = try #require(setup.introduction)
        for step in OnboardingStep.allCases {
            #expect(host.screen.step == step)
            if step == .model { try await setup.checkSetupModel() }
            try RenderSupport.pictures("host-intro-\(step.rawValue)", of: OnboardingHostView(host: host), size: Theme.Size.onboarding)
            // Drawing the model page starts a look, and Continue is off until it ends. This one replaces it and is awaited.
            await setup.connections.look().value
            host.refresh()
            if step == .permissions || step == .firstTask { #expect(host.screen.savedModelState == .ready) }
            host.send(.next)
        }
    }

    @Test func sheets() throws {
        try RenderSupport.pictures("sheet-about", of: AboutSheet(content: .current(bundle: Bundle(for: CanopyAppDelegate.self))))
        try RenderSupport.pictures("sheet-unreadable", of: UnreadableSettings { true })
        try RenderSupport.pictures("sheet-key", of: KeySheet(company: nil) { _, _ in nil })
        try RenderSupport.pictures("sheet-key-google", of: KeySheet(company: "Google") { _, _ in nil })
        let notes = AppNotes(storage: InMemorySecretStore()), store = ConversationStore(inMemory: true)
        try RenderSupport.pictures("sheet-notes-empty", of: AppNotesSettings(notes: notes, conversations: store))
        try notes.save("New drafts go in the Work folder.", id: nil, bundle: "com.apple.TextEdit", name: "TextEdit")
        try RenderSupport.pictures("sheet-notes", of: AppNotesSettings(notes: notes, conversations: store))
        let row = ModelRow(id: "a", name: "Gemini 3.5 Flash Lite", company: "Google", state: .keySaved)
        try RenderSupport.pictures("sheet-use-backup", of: ModelAgreement(row: row, notice: nil, asBackup: true) { _, _ in })
        try RenderSupport.pictures("sheet-use-online", of: ModelAgreement(row: row, notice: nil, endsLocalOnly: true) { _, _ in })
    }
}
