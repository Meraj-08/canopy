import CanopyBrainClient
import Foundation
import SwiftUI
import Testing
@testable import Canopy

/// Answers each plan from its own script, and waits where a test says so. Starts no process and opens no page.
private final class PlanScript: ModelChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var codes: [ModelAccountCheck: String]
    private var calls: [String] = []
    private var held: Set<String> = []
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var problem: (any Error)?
    private var progressGiven: PlanSignIn.Progress?
    var lastProgress: PlanSignIn.Progress? { lock.withLock { progressGiven } }
    private var brokenLooks: Set<ModelAccountCheck> = []
    private var missing: Set<ModelAccountCheck> = []
    private var apps: [ClientApp: ClientSignIn.Report.Code] = [:]
    private var loginResult: ClientSignIn.Report.Code?
    static let page = URL(string: "https://auth.openai.com/oauth/authorize?fixture")!

    init(_ codes: [ModelAccountCheck: String]) { self.codes = codes }

    var asked: [String] { lock.withLock { calls } }
    func answer(_ plan: ModelAccountCheck, _ code: String) { lock.withLock { codes[plan] = code } }
    func app(_ app: ClientApp, _ code: ClientSignIn.Report.Code) { lock.withLock { apps[app] = code } }
    func endLogin(_ code: ClientSignIn.Report.Code?) { lock.withLock { loginResult = code } }
    func fail(_ error: (any Error)?) { lock.withLock { problem = error } }
    func uninstall(_ plan: ModelAccountCheck, _ gone: Bool) { lock.withLock { _ = gone ? missing.insert(plan).inserted : missing.remove(plan) != nil } }
    func breakLook(_ plan: ModelAccountCheck, _ broken: Bool) { lock.withLock { _ = broken ? brokenLooks.insert(plan).inserted : brokenLooks.remove(plan) != nil } }
    func hold(_ call: String) { lock.withLock { _ = held.insert(call) } }
    func isWaiting(_ call: String) -> Bool { lock.withLock { waiting[call]?.isEmpty == false } }
    func release(_ call: String) {
        let resumed = lock.withLock { held.remove(call); return waiting.removeValue(forKey: call) ?? [] }
        resumed.forEach { $0.resume() }
    }
    /// Ends only when released, even after a cancel, as a helper that is slow to stop would.
    private func enter(_ call: String) async {
        await withCheckedContinuation { next in
            let wait = lock.withLock {
                calls.append(call)
                guard held.contains(call) else { return false }
                waiting[call, default: []].append(next)
                return true
            }
            if !wait { next.resume() }
        }
    }

    private static let local = ScriptedChecks.connection(#"{"route_id":"ollama-local","name":"Ollama","recipient":"This Mac","local":true,"installed":true,"usable":true,"code":"ready","detail":"Listed","models":["qwen3-vl:8b"],"provider_spec":"ollama:qwen3-vl:8b"}"#)

    static func row(_ plan: ModelAccountCheck, _ code: String) -> ModelConnection {
        let signed = ["billing_unverified", "quota_unknown"].contains(code)
        let models = code == "billing_unverified" ? #"["chat"]"# : "[]"
        return ScriptedChecks.connection(#"{"route_id":"\#(plan.rawValue)","name":"\#(plan.toolName)","recipient":"\#(plan.recipient)","local":false,"installed":true,"signed_in":\#(signed),"usable":false,"code":"\#(code)","detail":"Fixture","models":\#(models)}"#)
    }

    func look(askAbout plan: ModelAccountCheck?, saved: PlannerModelSelection?) async throws -> ModelFindings {
        // Read before waiting, so that a late answer is an old one.
        let rows = lock.withLock {
            ModelAccountCheck.all.map { Self.row($0, missing.contains($0) ? "not_installed" : $0 == plan ? codes[$0] ?? "signed_out" : "consent_required") }
        }
        await enter(plan.map { "account " + $0.toolName } ?? "look")
        if let plan, lock.withLock({ brokenLooks.contains(plan) }) { throw PlanProblem(message: "Fixture") }
        return ModelFindings(connections: [Self.local] + rows, confirmedLocal: ["ollama-local": ["qwen3-vl:8b"]])
    }
    func signIn(_ plan: ModelAccountCheck, withCode: Bool, progress: @escaping PlanSignIn.Progress) async throws {
        // The tool needs a moment before it can open anything.
        lock.withLock { progressGiven = progress }
        let wait = "page " + plan.toolName
        if lock.withLock({ held.contains(wait) }) { await enter(wait) }
        guard await progress(withCode ? .code : .browser(plan == .codex ? Self.page : nil)) else { throw CancellationError() }
        await enter((withCode ? "code " : "sign in ") + plan.toolName)
        if let problem = lock.withLock({ problem }) { throw problem }
        answer(plan, "billing_unverified")
    }
    /// Like the helper: a login first asks for the status, then for the go-ahead.
    func client(_ action: ClientSignIn.Action, _ app: ClientApp, goAhead: @escaping SignInGoAhead) async throws -> ClientSignIn.Report {
        await enter("status \(app.rawValue)")
        if action == .login, lock.withLock({ apps[app] ?? .signedOut }) == .signedOut {
            guard await goAhead() else { return .init(.cancelled) }
            await enter("login \(app.rawValue)")
        }
        return lock.withLock {
            if action == .login, (apps[app] ?? .signedOut) == .signedOut {
                if let loginResult { return .init(loginResult) }
                apps[app] = .signedIn
            }
            let code = apps[app] ?? .signedOut
            return .init(code, plan: code == .signedIn && app == .claudeCode ? "max" : nil)
        }
    }
    func reply(from model: PlannerModelSelection, localOnly: Bool, remainingUSD: Double) async throws -> Double {
        await enter("reply " + model.routeID)
        return 0
    }
    func testKey(_ key: String, candidate: APIKeyCandidate, limit: Double) async throws -> Double {
        await enter("key " + candidate.recipient)
        if let problem = lock.withLock({ problem }) { throw problem }
        return 0.001
    }
    func disconnect(_ plan: ModelAccountCheck) async throws { await enter("disconnect " + plan.toolName) }
    func signOut(_ plan: ModelAccountCheck) async throws -> String? {
        await enter("sign out " + plan.toolName)
        answer(plan, "signed_out")
        return nil
    }
}

@MainActor
@Suite struct PlanSignInTests {
    private let codex = ModelAccountCheck.codex.rawValue, google = ModelAccountCheck.antigravity.rawValue

    @MainActor private struct Screens {
        let mac: TestMac, run: TestMac.Run, script: PlanScript, models: ModelConnections, setup: OnboardingHost, settings: SettingsHost

        func setupRow(_ id: String) -> OnboardingChoice? { setup.refresh(); return setup.screen.models.choices.first { $0.id == id } }
        var settingsContent: SettingsContent { settings.refresh(); return settings.content }
        func settingsState(_ id: String) -> ModelState? { settingsContent.rows.first { $0.id == id }?.state }
    }

    /// Both real screens over one shared connection, as in the app.
    private func screens(_ codes: [ModelAccountCheck: String] = [:], _ body: @MainActor (Screens) async throws -> Void) async throws {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        let script = PlanScript(codes)
        let models = ModelConnections(session: run.session, checks: script)
        let setup = OnboardingHost(session: run.session, connections: models, permissions: run.permissions,
                                   store: OnboardingStore(defaults: mac.defaults), runner: FakeRunner(), startingAt: .model)
        setup.openURL = { _ in }
        let settings = SettingsHost(session: run.session, shortcut: nil, connections: models, permissions: run.permissions,
                                    choices: run.choices, login: OpenAtLoginService(controller: mac.login), updates: UpdateCheckService(currentVersionString: "0.1", openURL: { _ in false }),
                                    removal: run.settings.removal, hasActivity: { false })
        await models.look().value
        try await body(Screens(mac: mac, run: run, script: script, models: models, setup: setup, settings: settings))
    }

    private func until(_ done: () -> Bool) async -> Bool {
        for _ in 0..<400 {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return done()
    }

    // The recording: Codex showed Signed out, then went back to Check sign-in when Gemini was checked.
    @Test func checkingOneProviderNeverResetsAnother() async throws {
        try await screens([.codex: "signed_out", .antigravity: "quota_unknown"]) { s in
            await s.models.look(askAbout: codex).value
            #expect(s.models.entry(codex)?.row.state == .signedOut)
            await s.models.look(askAbout: google).value
            await s.models.look().value
            #expect(s.models.entry(codex)?.row.state == .signedOut)
            #expect(s.setupRow(codex)?.row.state == .signedOut && s.settingsState(codex) == .signedOut)
            #expect(s.setupRow(google)?.signedIn == true && s.setupRow(google)?.row.state != .found)
        }
    }

    @Test func oneSignInPressChecksOpensTheBrowserAndRefreshesBothScreens() async throws {
        try await screens { s in
            s.script.hold("sign in Codex")
            s.setup.send(.signIn(codex))
            try #require(await until { s.script.isWaiting("sign in Codex") })
            #expect(s.script.asked == ["look", "account Codex", "sign in Codex"])
            #expect(s.setupRow(codex)?.stage == .browser(PlanScript.page))
            #expect(s.settingsContent.signIns[codex] == .browser(PlanScript.page))
            // Waiting for one company blocks no other row, and is not a reply check.
            #expect(s.setup.screen.models.checking == nil && !s.models.isChecking)

            // A second press from the other screen joins nothing and opens nothing.
            s.settings.send(.signIn(ModelRow(id: codex, name: "", state: .found)))
            s.script.release("sign in Codex")
            try #require(await until { s.models.entry(codex)?.row.state == .signedIn })
            #expect(s.script.asked == ["look", "account Codex", "sign in Codex", "account Codex"])
            #expect(s.setupRow(codex)?.stage == nil && s.settingsState(codex) == .signedIn)
            // Signed in is not ready. Only an agreed reply is.
            #expect(s.setup.screen.models.working == nil && !s.setup.screen.models.canContinue)
            #expect(s.run.session.preferredPlannerModel == nil)
            #expect(s.models.use(codex, agreed: false) == nil)
            #expect(!s.script.asked.contains { $0.hasPrefix("reply") })
        }
    }

    @Test func anAccountThatIsAlreadySignedInOpensNoBrowser() async throws {
        try await screens([.codex: "billing_unverified"]) { s in
            await s.models.connect(codex)?.value
            #expect(s.models.entry(codex)?.row.state == .signedIn)
            #expect(s.script.asked == ["look", "account Codex"])
        }
    }

    @Test func twoProvidersSignInSideBySide() async throws {
        try await screens { s in
            s.script.hold("sign in Codex")
            s.script.hold("sign in Antigravity")
            let first = s.models.connect(codex), second = s.models.connect(google)
            try #require(await until { s.script.isWaiting("sign in Codex") && s.script.isWaiting("sign in Antigravity") })
            await s.models.look().value
            #expect(Set(s.models.signInStages.keys) == [codex, google])
            s.models.cancelSignIn(codex)
            #expect(s.models.signInStages[google] == .browser(nil))
            s.script.release("sign in Antigravity")
            await second?.value
            #expect(s.models.entry(google)?.row.state == .signedIn && s.models.entry(codex)?.row.state == .signedOut)
            s.script.release("sign in Codex")
            await first?.value
            #expect(s.models.entry(codex)?.row.state == .signedOut)
        }
    }

    @Test func aCancelledSignInIsDroppedEvenIfItFinishesLateAndRetryWaitsForIt() async throws {
        try await screens { s in
            s.script.hold("sign in Codex")
            let first = s.models.connect(codex)
            try #require(await until { s.script.isWaiting("sign in Codex") })
            s.setup.send(.cancelSignIn(codex))
            #expect(s.setupRow(codex)?.stage == nil && s.setupRow(codex)?.row.state == .signedOut)
            #expect(s.models.signInProblems.isEmpty)

            // The stopped helper still holds the plan's lock, so the next try must wait for it.
            let second = s.models.connect(codex)
            #expect(s.models.signInStages[codex] == .opening)
            try await Task.sleep(for: .milliseconds(40))
            #expect(s.script.asked.filter { $0 == "sign in Codex" }.count == 1)
            s.script.release("sign in Codex")
            await first?.value
            await second?.value
            #expect(s.script.asked.filter { $0 == "sign in Codex" }.count == 2)
            #expect(s.models.entry(codex)?.row.state == .signedIn)
        }
    }

    @Test func cancellingTheAccountCheckNeverGoesOnToSignIn() async throws {
        try await screens { s in
            s.script.hold("account Codex")
            let press = s.models.connect(codex)
            try #require(await until { s.script.isWaiting("account Codex") })
            s.models.cancelSignIn(codex)
            s.script.release("account Codex")
            await press?.value
            #expect(s.script.asked == ["look", "account Codex"])
            #expect(s.models.entry(codex)?.row.state == .found && s.models.entry(codex)?.canUse == false)
        }
    }

    @Test func aLateAccountAnswerCannotUndoASignOut() async throws {
        try await screens([.codex: "billing_unverified"]) { s in
            await s.models.look(askAbout: codex).value
            s.script.hold("account Codex")
            let late = s.models.look(askAbout: codex)
            try #require(await until { s.script.isWaiting("account Codex") })
            let out = s.models.signOut(.codex)
            s.script.release("account Codex")
            await late.value
            await out.value
            #expect(await until { !s.models.discovering })
            #expect(s.models.entry(codex)?.row.state == .found && s.models.entry(codex)?.canUse == false)
            #expect(!s.settingsContent.planCompanies.contains("OpenAI"))
        }
    }

    @Test func aFailedSignInSaysWhyOnBothScreensAndOffersACode() async throws {
        try await screens { s in
            s.script.fail(PlanProblem(message: "Sign-in took too long. Try again."))
            await s.models.connect(codex)?.value
            #expect(s.setupRow(codex)?.detail == "Sign-in took too long. Try again.")
            let row = try #require(s.settingsContent.rows.first { $0.id == codex })
            #expect(s.settingsContent.status(row) == "Sign-in took too long. Try again.")
            // Another provider's check keeps the message.
            await s.models.look(askAbout: google).value
            #expect(s.models.signInProblems[codex] != nil && s.models.entry(codex)?.row.state == .signedOut)

            s.script.fail(nil)
            s.setup.send(.useSignInCode(codex))
            try #require(await until { s.models.entry(codex)?.row.state == .signedIn })
            #expect(s.script.asked.contains("code Codex") && s.models.signInProblems.isEmpty)
        }
    }

    @Test func comingBackAsksOnceMoreOnlyAfterABrowserSignInDidNotFinish() async throws {
        try await screens { s in
            s.models.userReturned()
            #expect(s.script.asked == ["look"])
            s.script.fail(PlanProblem(message: "Sign-in took too long. Try again."))
            await s.models.connect(codex)?.value
            s.script.answer(.codex, "billing_unverified")
            s.models.userReturned()
            try #require(await until { s.models.entry(codex)?.row.state == .signedIn })
            let asked = s.script.asked.count
            s.models.userReturned()
            try await Task.sleep(for: .milliseconds(30))
            #expect(s.script.asked.count == asked && s.models.signInProblems.isEmpty)

            // A cancel was the user's own choice, so nothing is asked again.
            s.script.hold("sign in Antigravity")
            s.models.connect(google)
            try #require(await until { s.script.isWaiting("sign in Antigravity") })
            s.models.cancelSignIn(google)
            s.script.release("sign in Antigravity")
            s.models.userReturned()
            try await Task.sleep(for: .milliseconds(30))
            #expect(s.script.asked.filter { $0 == "account Antigravity" }.count == 1)
        }
    }

    @Test(arguments: [false, true]) func aFailedAccountCheckNeverBlocksAnotherModelThatWorks(_ duringReply: Bool) async throws {
        try await screens([.codex: "billing_unverified"]) { s in
            await s.models.connect(codex)?.value
            s.script.breakLook(.antigravity, true)
            s.script.hold("account Antigravity")
            let account = s.models.connect(google)
            try #require(await until { s.script.isWaiting("account Antigravity") })
            if duringReply { s.script.hold("reply codex-app-server") }
            let reply = s.models.use(codex, agreed: true)
            if duringReply { try #require(await until { s.script.isWaiting("reply codex-app-server") }) } else { await reply?.value }
            s.script.release("account Antigravity")
            await account?.value
            s.script.release("reply codex-app-server")
            await reply?.value

            let selected = try #require(s.run.session.preferredPlannerModel)
            #expect(s.models.failed == nil && s.models.hasSetupModel(selected))
            let problem = "Canopy couldn’t check your Antigravity account. Nothing changed. Try again."
            let row = try #require(s.setupRow(google))
            #expect(s.setup.screen.models.canContinue && s.setup.screen.models.problem == nil)
            #expect(row.detail == problem && row.row.state == .blocked(.offline))
            let shown = try #require(s.settingsContent.rows.first { $0.id == google })
            #expect(s.settingsContent.status(shown) == problem)

            // Trying again clears it, and the working model stays ready.
            s.script.breakLook(.antigravity, false)
            s.script.answer(.antigravity, "billing_unverified")
            await s.models.connect(google)?.value
            #expect(s.models.signInProblems.isEmpty && s.models.entry(google)?.row.state == .signedIn)
            s.setup.refresh()
            #expect(s.setup.screen.models.canContinue)
        }
    }

    @Test func anotherProvidersAccountCheckNeverHoldsUpSetup() async throws {
        try await screens([.codex: "billing_unverified"]) { s in
            await s.models.connect(codex)?.value
            await s.models.use(codex, agreed: true)?.value
            let selected = try #require(s.run.session.preferredPlannerModel)
            s.script.hold("account Antigravity")
            let other = s.models.connect(google)
            try #require(await until { s.script.isWaiting("account Antigravity") })
            #expect(s.models.hasSetupModel(selected))
            s.setup.send(.next)
            #expect(s.setup.screen.step == .permissions && s.setup.screen.savedModelState == .ready)

            // The chosen plan's own check still holds it up.
            s.script.hold("account Codex")
            let own = s.models.look(askAbout: codex)
            try #require(await until { s.script.isWaiting("account Codex") })
            s.setup.send(.next)
            #expect(s.setup.screen.step == .permissions && s.setup.screen.savedModelState == .checking)
            #expect(!s.models.hasSetupModel(selected))
            s.script.release("account Codex")
            await own.value

            #expect(s.models.signInStages[google] == .checking)
            s.setup.send(.next)
            #expect(s.setup.screen.step == .firstTask && s.setup.problem == nil)
            s.models.cancelSignIn(google)
            s.script.release("account Antigravity")
            await other?.value
        }
    }

    @Test func aSharedSignInMadeElsewhereAfterCancelOpensNoSecondPage() async throws {
        try await screens { s in
            s.script.hold("sign in Antigravity")
            let first = s.models.connect(google)
            try #require(await until { s.script.isWaiting("sign in Antigravity") })
            s.models.cancelSignIn(google)
            // The stopped helper ends. Then the user signs in with the Antigravity app itself.
            s.script.release("sign in Antigravity")
            await first?.value
            s.script.answer(.antigravity, "billing_unverified")
            await s.models.look().value
            #expect(s.models.entry(google)?.row.state == .signedOut)
            await s.models.connect(google)?.value
            #expect(s.models.entry(google)?.row.state == .signedIn)
            #expect(s.script.asked.filter { $0 == "sign in Antigravity" }.count == 1)

            // Still signed out: the fresh answer leads to one sign-in.
            s.script.answer(.antigravity, "signed_out")
            await s.models.connect(google)?.value
            #expect(s.script.asked.suffix(3) == ["account Antigravity", "sign in Antigravity", "account Antigravity"])
        }
    }

    @Test func aToolInstalledMeanwhileAppearsOnReturn() async throws {
        try await screens { s in
            s.script.uninstall(.codex, true)
            await s.models.look(askAbout: codex).value
            #expect(s.models.entry(codex)?.row.state == .notInstalled)
            s.setup.send(.howToGet(codex))
            s.script.uninstall(.codex, false)
            s.models.userReturned()
            #expect(await until { s.models.entry(codex)?.row.state == .found })
        }
    }

    @Test func aWorkingPlanSurvivesOtherChecksButNotItsOwnSignOut() async throws {
        try await screens([.codex: "billing_unverified", .antigravity: "signed_out"]) { s in
            await s.models.connect(codex)?.value
            await s.models.use(codex, agreed: true)?.value
            await s.models.look().value
            await s.models.look(askAbout: google).value
            #expect(s.setupRow(codex)?.row.state == .working && s.setup.screen.models.canContinue)
            await s.models.signOut(.codex).value
            #expect(await until { !s.models.discovering })
            #expect(s.run.session.preferredPlannerModel == nil)
            #expect(s.setupRow(codex)?.row.state == .found && !s.setup.screen.models.canContinue)
        }
    }

    @Test func unknownQuotaShowsTheAccountButNeverOffersUse() async throws {
        try await screens([.antigravity: "quota_unknown"]) { s in
            await s.models.connect(google)?.value
            let row = try #require(s.setupRow(google))
            #expect(row.signedIn && row.detail.contains("signed in") && row.detail.contains("usage left"))
            #expect(s.models.entry(google)?.canUse == false && s.models.use(google, agreed: true) == nil)
            let content = s.settingsContent
            #expect(content.accountStatus("Google") == "Signed in, but can’t be used now")
            #expect(content.planCompanies.contains("Google"))
            let shown = try #require(content.rows.first { $0.id == google })
            #expect(!content.canChoose(shown))
            #expect(!s.script.asked.contains("sign in Antigravity"))
        }
    }

    @Test func grokAndClaudeOfferTheirOwnKeyAndNeverAPlanSignIn() async throws {
        try await screens { s in
            let id = ModelAccountCheck.grok.rawValue
            #expect(s.models.connect(id) == nil && s.models.signIn(id) == nil)
            #expect(s.setupRow(id) == nil)
            #expect(KeyConnection.missing(s.setup.screen.models.hasKey) == [.grok, .claude])
            #expect(KeyConnection.missing(s.settingsContent.savedKeys.contains) == [.grok, .claude])
            for provider in KeyConnection.allCases {
                #expect(provider.detail.hasPrefix("Pay per use with an \(provider.company) API key."))
                s.setup.send(.addKey(provider.company))
                #expect(s.setup.keyRequest?.company == provider.company)
                #expect(s.settingsContent.keyCompanies.contains(provider.company))
                let model = try #require(APIKeyCandidate.models[provider.company]?.first)
                #expect(APIKeyCandidate(company: provider.company, model: model) != nil)
            }
            #expect(APIKeyCandidate.keyPages.values.allSatisfy { $0.scheme == "https" })
            #expect(Set(APIKeyCandidate.keyPages.keys) == Set(KeySheet.companies).subtracting([APIKeyCandidate.custom]))
            #expect(s.script.asked == ["look"])
        }
    }

    @Test func aGrokKeyConnectsSurvivesAnotherModelAndIsRemovedAlone() async throws {
        try await screens([.codex: "billing_unverified"]) { s in
            let grok = try #require(APIKeyCandidate(company: APIKeyCandidate.xai, model: "grok-4.3"))
            #expect(grok.server == .xai && grok.recipient == "https://api.grok.com/v1/chat/completions")
            #expect(APIKeyCandidate(company: APIKeyCandidate.xai, model: "grok-4.7") == nil)
            let id = grok.model.providerSpec

            // A refused key saves and selects nothing.
            s.script.fail(ModelReplyCheckError.rejected("auth_required"))
            #expect(await s.models.testAndUse(grok, key: "bad-fixture") == "Check the API key and try again.")
            #expect(s.models.savedKeys.isEmpty && s.run.session.preferredPlannerModel == nil)
            s.script.fail(nil)
            #expect(await s.models.testAndUse(grok, key: "grok-fixture") == nil)
            await s.models.look().value
            var row = try #require(s.setupRow(id))
            #expect(row.row.name == "Grok 4.3" && row.company == "xAI" && row.row.state == .working)
            #expect(row.detail == "Pay per use with your xAI API key" && s.setup.screen.models.canContinue)
            #expect(row.charge?.contains("$2.50 in and $5 out") == true)
            #expect(s.models.savedKeys == ["xAI"])
            #expect(KeyConnection.missing(s.setup.screen.models.hasKey) == [.claude])
            #expect(KeyConnection.missing(s.settingsContent.savedKeys.contains) == [.claude])
            // Extra screen details never go to a server address, so no switch may offer them.
            #expect(s.settingsContent.recipients.contains("xAI") && s.settingsContent.sendsBasicsOnly(to: "xAI"))

            #expect(s.settingsContent.status(row.row) == "Pay per use. Grok 4.3 answered.")

            // Another model takes over. The saved key stays ready to choose, but only after agreeing again.
            await s.models.connect(codex)?.value
            await s.models.use(codex, agreed: true)?.value
            await s.models.look().value
            row = try #require(s.setupRow(id))
            #expect(row.row.state == .keySaved && s.models.entry(codex)?.row.state == .working)
            await s.models.use(id, agreed: true)?.value
            #expect(s.models.entry(id)?.row.state == .working)
            #expect(s.run.session.preferences.effective.approvedHostedModel == .compatible(.xai))

            let other = try #require(CompatibleServer(baseURL: "https://example.test/v1", model: "chat", inputPerMillion: 1, outputPerMillion: 2))
            #expect(await s.models.testAndUse(try #require(APIKeyCandidate(hosted: .compatible(other))), key: "other-fixture") == nil)
            #expect(s.models.savedKeys == ["xAI", APIKeyCandidate.custom])
            #expect(s.models.removeKey(for: "xAI"))
            #expect(s.models.savedKeys == [APIKeyCandidate.custom])
            #expect(try s.run.session.keychain.getSecret(for: other.keychainAccount) == "other-fixture")
            #expect(s.run.session.preferences.effective.approvedHostedModel == .compatible(other))
            await s.models.look().value
            #expect(s.models.entry(id) == nil)
            #expect(APIKeyCandidate.customAccounts(s.run.session.defaults) == [other.keychainAccount])
        }
    }

    @Test func removingTheGrokKeyInUseStopsUsingIt() async throws {
        try await screens { s in
            let grok = try #require(APIKeyCandidate(company: APIKeyCandidate.xai, model: "grok-4.3"))
            #expect(await s.models.testAndUse(grok, key: "grok-fixture") == nil)
            await s.models.look().value
            #expect(s.models.removeKey(for: "xAI"))
            #expect(s.run.session.preferredPlannerModel == nil && s.models.entry(grok.model.providerSpec) == nil)
            await s.models.look().value
            #expect(KeyConnection.missing(s.setup.screen.models.hasKey) == [.grok, .claude])
        }
    }

    @Test func geminiIsOfferedOnceItsUsageIsKnown() async throws {
        try await screens([.antigravity: "quota_unknown"]) { s in
            await s.models.connect(google)?.value
            #expect(s.models.entry(google)?.canUse == false)
            s.script.answer(.antigravity, "billing_unverified")
            await s.models.connect(google)?.value
            #expect(s.setupRow(google)?.row.state == .signedIn && s.models.entry(google)?.canUse == true)
            #expect(s.setup.screen.models.working == nil)
            await s.models.use(google, agreed: true)?.value
            #expect(s.setupRow(google)?.row.state == .working)
        }
    }

    @Test func aRunningTaskSaysWhatToDoInSetupToo() async throws {
        try await screens { s in
            s.run.session.isRunning = true
            defer { s.run.session.isRunning = false }
            #expect(s.models.connect(codex) == nil)
            #expect(s.setupRow(codex)?.detail == "Finish or stop the current task, then sign in to Codex.")
            #expect(s.script.asked == ["look"])
        }
    }

    // MARK: The user's own Claude Code and Grok Build

    @Test(arguments: ClientApp.allCases) func aClientSignInWaitsThenShowsOnBothScreensWithoutAModel(_ app: ClientApp) async throws {
        try await screens { s in
            s.script.hold("login \(app.rawValue)")
            s.setup.send(.client(app, .signIn))
            try #require(await until { s.script.isWaiting("login \(app.rawValue)") })
            s.setup.refresh()
            #expect(s.setup.screen.models.clients[app] == .waiting && s.settingsContent.clients[app] == .waiting)
            // A second press from the other screen starts nothing.
            s.settings.send(.client(app, .signIn))
            s.script.release("login \(app.rawValue)")
            try #require(await until { !s.models.clients.state(app).isBusy })
            let signedIn = ClientState.signedIn(plan: app == .claudeCode ? "max" : nil)
            s.setup.refresh()
            #expect(s.setup.screen.models.clients[app] == signedIn && s.settingsContent.clients[app] == signedIn)
            #expect(s.script.asked == ["look", "status \(app.rawValue)", "login \(app.rawValue)"])

            // Signed in there is not a model here.
            #expect(s.setup.screen.models.working == nil && !s.setup.screen.models.canContinue)
            #expect(s.run.session.preferredPlannerModel == nil && s.settingsContent.active == nil)
            #expect(s.settingsContent.signedInPlans.isEmpty && s.settingsContent.planCompanies.isEmpty)
            #expect(KeyConnection.missing(s.setup.screen.models.hasKey) == [.grok, .claude])
        }
    }

    @Test func anExistingOrUnclearClientSignInIsNeverReplaced() async throws {
        try await screens { s in
            s.script.app(.grokBuild, .signedIn)
            await s.models.clients.signIn(.grokBuild)?.value
            #expect(s.models.clients.state(.grokBuild) == .signedIn(plan: nil))
            s.script.app(.claudeCode, .unknown)
            await s.models.clients.signIn(.claudeCode)?.value
            guard case .failed = s.models.clients.state(.claudeCode) else { Issue.record("Unclear must not look signed in"); return }
            #expect(!s.script.asked.contains { $0.hasPrefix("login") })
            // Check again asks only for the status.
            s.script.app(.grokBuild, .signedOut)
            s.settings.send(.client(.grokBuild, .check))
            #expect(await until { s.models.clients.state(.grokBuild) == .signedOut })
            #expect(!s.script.asked.contains { $0.hasPrefix("login") })
        }
    }

    @Test func cancellingOneClientDropsItsLateAnswerAndLeavesTheOther() async throws {
        try await screens { s in
            s.script.hold("login claude-code")
            s.script.hold("login grok-build")
            let first = s.models.clients.signIn(.claudeCode)
            s.models.clients.signIn(.grokBuild)
            try #require(await until { s.script.isWaiting("login claude-code") && s.script.isWaiting("login grok-build") })
            s.settings.send(.client(.claudeCode, .cancel))
            #expect(s.models.clients.state(.claudeCode) == .signedOut && s.models.clients.state(.grokBuild) == .waiting)
            // Looking for models or checking a plan resets neither.
            await s.models.look(askAbout: codex).value
            await s.models.look().value
            #expect(s.models.clients.state(.grokBuild) == .waiting)

            // Retry waits until the stopped sign-in has closed.
            let second = s.models.clients.signIn(.claudeCode)
            try await Task.sleep(for: .milliseconds(40))
            #expect(s.script.asked.filter { $0 == "login claude-code" }.count == 1)
            #expect(s.models.clients.state(.claudeCode) == .checking)
            s.script.release("login claude-code")
            await first?.value
            await second?.value
            #expect(s.models.clients.state(.claudeCode) == .signedIn(plan: "max"))
            s.script.release("login grok-build")
            #expect(await until { s.models.clients.state(.grokBuild) == .signedIn(plan: nil) })
        }
    }

    @Test func aClientSignInThatDidNotFinishCanBeRetriedAndIsCheckedOnReturn() async throws {
        try await screens { s in
            s.script.endLogin(.timeout)
            await s.models.clients.signIn(.grokBuild)?.value
            #expect(s.models.clients.state(.grokBuild) == .failed("The sign-in took too long. Try again."))
            s.script.app(.grokBuild, .signedIn)
            s.models.userReturned()
            #expect(await until { s.models.clients.state(.grokBuild) == .signedIn(plan: nil) })
            let asked = s.script.asked.count
            s.models.userReturned()
            try await Task.sleep(for: .milliseconds(30))
            #expect(s.script.asked.count == asked)
            #expect(s.script.asked.filter { $0.hasPrefix("login") }.count == 1)
        }
    }

    @Test func aMissingClientLinksToItsCompanyAndNothingOpensDuringATask() async throws {
        try await screens { s in
            var opened: [URL] = []
            s.setup.openURL = { opened.append($0) }
            s.script.uninstall(.grok, true)
            await s.models.look().value
            s.models.clients.found(.grokBuild, installed: false)
            #expect(s.models.clients.state(.grokBuild) == .notInstalled)
            s.setup.send(.client(.grokBuild, .howToGet))
            #expect(opened == [ClientApp.grokBuild.page])
            s.models.clients.found(.grokBuild, installed: true)
            #expect(s.models.clients.state(.grokBuild) == .notChecked)

            s.run.session.isRunning = true
            defer { s.run.session.isRunning = false }
            #expect(s.models.clients.signIn(.grokBuild) == nil)
            #expect(s.models.clients.state(.grokBuild) == .failed("Finish or stop the current task, then sign in to Grok Build."))
            #expect(!s.script.asked.contains { $0.hasSuffix("grok-build") })
        }
    }

    @Test(arguments: ClientApp.allCases, [false, true])
    func aTaskOrLiveSessionStartedDuringTheStatusCheckStopsTheLogin(_ app: ClientApp, _ live: Bool) async throws {
        try await screens { s in
            s.script.hold("status \(app.rawValue)")
            s.settings.send(.client(app, .signIn))
            try #require(await until { s.script.isWaiting("status \(app.rawValue)") })
            if live { s.run.session.screenCaptureEnabled = true } else { s.run.session.isRunning = true }
            s.script.release("status \(app.rawValue)")
            try #require(await until { !s.models.clients.state(app).isBusy })
            let reason = live ? "Turn off live voice and screen, then sign in to \(app.name)."
                : "Finish or stop the current task, then sign in to \(app.name)."
            #expect(s.models.clients.state(app) == .failed(reason))
            #expect(!s.script.asked.contains { $0.hasPrefix("login") })

            // Nothing is left running, so the next press works.
            if live { s.run.session.screenCaptureEnabled = false } else { s.run.session.isRunning = false }
            await s.models.clients.signIn(app)?.value
            guard case .signedIn = s.models.clients.state(app) else { Issue.record("Retry did not sign in"); return }
        }
    }

    @Test func aTaskStartedWhileAPlanRetryWaitsStopsThatSignIn() async throws {
        try await screens { s in
            s.script.hold("sign in Codex")
            let first = s.models.connect(codex)
            try #require(await until { s.script.isWaiting("sign in Codex") })
            s.models.cancelSignIn(codex)
            let second = s.models.connect(codex)
            s.run.session.isRunning = true
            defer { s.run.session.isRunning = false }
            s.script.release("sign in Codex")
            await first?.value
            await second?.value
            #expect(s.script.asked.filter { $0 == "sign in Codex" }.count == 1)
            #expect(s.models.signInStages.isEmpty)
            #expect(s.models.signInProblems[codex] == "Finish or stop the current task, then sign in to Codex.")
        }
    }

    @Test(arguments: [(ModelAccountCheck.codex, false), (.codex, true), (.antigravity, false), (.antigravity, true)])
    func aPlanPageThatArrivesDuringATaskOrLiveSessionNeverOpens(_ plan: ModelAccountCheck, _ live: Bool) async throws {
        try await screens { s in
            s.script.hold("page " + plan.toolName)
            let press = s.models.connect(plan.rawValue)
            try #require(await until { s.script.isWaiting("page " + plan.toolName) })
            #expect(s.models.signInStages[plan.rawValue] == .opening)
            if live { s.run.session.screenCaptureEnabled = true } else { s.run.session.isRunning = true }
            s.script.release("page " + plan.toolName)
            await press?.value
            #expect(!s.script.asked.contains("sign in " + plan.toolName) && s.models.signInStages.isEmpty)
            let reason = live ? "Turn off live voice and screen, then sign in to \(plan.toolName)."
                : "Finish or stop the current task, then sign in to \(plan.toolName)."
            #expect(s.models.signInProblems[plan.rawValue] == reason && s.setupRow(plan.rawValue)?.detail == reason)

            if live { s.run.session.screenCaptureEnabled = false } else { s.run.session.isRunning = false }
            await s.models.connect(plan.rawValue)?.value
            #expect(s.models.entry(plan.rawValue)?.row.state == .signedIn && s.models.signInProblems.isEmpty)
        }
    }

    /// A waiting sign-in goes on through a task or live session, but nothing it offers may open a page meanwhile.
    @Test(arguments: [false, true]) func reopeningThePageWaitsUntilTheSessionEnds(_ live: Bool) async throws {
        try await screens { s in
            var opened: [URL] = []
            s.setup.openURL = { opened.append($0) }
            s.script.hold("sign in Codex")
            let press = s.models.connect(codex)
            try #require(await until { s.script.isWaiting("sign in Codex") })
            s.setup.send(.openSignInPage(codex))
            #expect(opened == [PlanScript.page] && s.models.signInProblems.isEmpty)

            if live { s.run.session.screenCaptureEnabled = true } else { s.run.session.isRunning = true }
            let reason = live ? "Turn off live voice and screen, then sign in to Codex."
                : "Finish or stop the current task, then sign in to Codex."
            s.setup.send(.openSignInPage(codex))
            #expect(opened.count == 1 && s.setupRow(codex)?.detail == reason)
            #expect(s.models.signInPage(codex) == nil)
            let row = try #require(s.settingsContent.rows.first { $0.id == codex })
            #expect(s.settingsContent.status(row) == reason)
            // Settings goes the same way. The refused code keeps the sign-in that already waits.
            s.settings.send(.openSignInPage(row))
            s.settings.send(.useSignInCode(row))
            #expect(s.models.signInStages[codex] == .browser(PlanScript.page))
            #expect(!s.script.asked.contains("code Codex"))

            if live { s.run.session.screenCaptureEnabled = false } else { s.run.session.isRunning = false }
            #expect(await until { s.models.signInProblems.isEmpty })
            #expect(s.setupRow(codex)?.detail == SignInStage.browser(PlanScript.page).words("OpenAI"))
            s.setup.send(.openSignInPage(codex))
            #expect(opened.count == 2)
            s.script.release("sign in Codex")
            await press?.value
            #expect(s.models.entry(codex)?.row.state == .signedIn)
        }
    }

    @Test func theCodeWindowKeepsItsCodeWhileItsPageMayNotOpen() async throws {
        try await screens { s in
            s.script.hold("code Codex")
            let press = s.models.signIn(codex, withCode: true)
            try #require(await until { s.script.isWaiting("code Codex") })
            let progress = try #require(s.script.lastProgress)
            #expect(progress(.codePage))
            s.run.session.isRunning = true
            #expect(!progress(.codePage) && s.models.signInStages[codex] == .code)
            s.run.session.isRunning = false
            #expect(progress(.codePage) && s.models.signInProblems.isEmpty && s.models.signInStages[codex] == .code)
            s.script.release("code Codex")
            await press?.value
            #expect(!progress(.codePage))
        }
    }

    /// The older model picker starts the same logins.
    @Test func theModelPickerStartsNoLoginOverASession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = root.appendingPathComponent(".venv/bin/python3")
        try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho start >> starts\necho '{\"code\":\"ready\"}'\nread answer\n[ \"$answer\" = go ] && echo login >> logins\necho '{\"ok\":false}'\nexit 1\n".utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: root.appending(path: name).path) }
        let catalog = PlannerModelCatalog()
        await catalog.login(google, repoRoot: root) { "Busy" }
        #expect(!exists("starts") && catalog.errors[google] == "Busy")
        // The session starts while the helper gets ready.
        var asked = 0
        await catalog.login(google, repoRoot: root) { asked += 1; return asked == 1 ? nil : "Busy" }
        #expect(asked == 2 && exists("starts") && !exists("logins") && catalog.errors[google] == "Busy")
    }

    /// The real app code with a stand-in helper: a page that comes late is asked about before it is opened.
    @Test(arguments: [true, false]) func codexOpensItsPageOnlyAfterTheGoAhead(_ allowed: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = root.appendingPathComponent(".venv/bin/python3")
        try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        let page = "https://auth.openai.com/oauth/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback"
        try Data("#!/bin/sh\nread action\n/bin/sleep 0.2\necho '{\"page\":\"\(page)\"}'\necho '{\"status\":\"signed_in\"}'\n".utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        var order: [String] = []
        try await PlanSignIn.codex(root: root, withCode: false, open: { _ in order.append("open"); return true },
                                   progress: { _ in order.append("ask"); return allowed })
        #expect(order == (allowed ? ["ask", "open"] : ["ask"]))
    }

    @Test func clientReportsFailClosed() throws {
        func read(_ text: String) throws -> ClientSignIn.Report { try JSONDecoder().decode(ClientSignIn.Report.self, from: Data(text.utf8)) }
        #expect(try read(#"{"code":"signed_in","plan":"pro"}"#) == .init(.signedIn, plan: "pro"))
        #expect(try read(#"{"code":"something_new","plan":null}"#) == .init(.unknown))
        #expect(ClientSignInSection.footer.contains("doesn’t connect a model to Canopy"))
    }

    /// Draws both real screens at each point of the scripted flow. The answers are examples, not an account.
    @Test func signInPictures() async throws {
        try await screens { s in
            @MainActor func draw(_ name: String, bottom: Bool = false, apps: Bool = false) throws {
                s.setup.refresh()
                for look in RenderSupport.Look.both {
                    let flow = ScrollViewReader { proxy in
                        OnboardingFlow(screen: s.setup.screen) { _ in }.onAppear {
                            if bottom { proxy.scrollTo(google, anchor: .top) }
                            if apps { proxy.scrollTo(ClientSignInSection.place, anchor: .bottom) }
                        }
                    }
                    let setup = try RenderSupport.image(of: flow, size: Theme.Size.onboarding, look: look)
                    #expect(RenderSupport.colourCount(setup) > 20)
                    try RenderSupport.save(setup, "sign-in-\(name)-setup-\(look.name)")
                    let page = ScrollViewReader { proxy in
                        SettingsScreen(content: .constant(s.settingsContent), page: .model, send: { _ in }, saveKey: { _, _ in nil })
                            .defaultScrollAnchor(bottom ? .bottom : .top)
                            .onAppear { if apps { proxy.scrollTo(ClientSignInSection.place, anchor: .bottom) } }
                    }
                    let settings = try RenderSupport.image(of: page, size: CGSize(width: Theme.Size.settings.width, height: 860), look: look)
                    #expect(RenderSupport.colourCount(settings) > 20)
                    try RenderSupport.save(settings, "sign-in-\(name)-settings-\(look.name)")
                }
            }
            try draw("1-start")
            let clients = s.models.clients
            try draw("apps-1-start", apps: true)
            s.script.hold("login claude-code")
            clients.signIn(.claudeCode)
            try #require(await until { s.script.isWaiting("login claude-code") })
            s.script.endLogin(.timeout)
            await clients.signIn(.grokBuild)?.value
            try draw("apps-2-waiting", apps: true)
            s.script.endLogin(nil)
            s.script.release("login claude-code")
            await clients.signIn(.grokBuild)?.value
            try #require(await until { !clients.state(.claudeCode).isBusy })
            try draw("apps-3-signed-in", apps: true)
            clients.found(.claudeCode, installed: false)
            clients.found(.grokBuild, installed: false)
            try draw("apps-4-not-installed", apps: true)
            clients.found(.claudeCode, installed: true)
            clients.found(.grokBuild, installed: true)
            s.script.hold("sign in Codex")
            s.models.connect(codex)
            try #require(await until { s.script.isWaiting("sign in Codex") })
            try draw("2-waiting")
            s.script.answer(.antigravity, "quota_unknown")
            await s.models.connect(google)?.value
            try draw("3-other-provider-checked")
            s.script.fail(PlanProblem(message: "Sign-in took too long. Try again."))
            s.script.release("sign in Codex")
            try #require(await until { s.models.signInProblems[codex] != nil })
            try draw("4-not-finished")
            s.script.fail(nil)
            await s.models.connect(codex)?.value
            try draw("5-signed-in")
            try draw("5-signed-in-bottom", bottom: true)
            await s.models.use(codex, agreed: true)?.value
            try draw("6-ready")
            try draw("6-ready-bottom", bottom: true)
            s.script.answer(.antigravity, "billing_unverified")
            await s.models.connect(google)?.value
            let grok = try #require(APIKeyCandidate(company: APIKeyCandidate.xai, model: "grok-4.3"))
            #expect(await s.models.testAndUse(grok, key: "example") == nil)
            await s.models.look().value
            try draw("7-grok")
            try draw("7-grok-bottom", bottom: true)
            for company in [APIKeyCandidate.xai, "Anthropic"] {
                try RenderSupport.pictures("sign-in-key-\(company)", of: KeySheet(company: company) { _, _ in nil })
            }
        }
    }
}
