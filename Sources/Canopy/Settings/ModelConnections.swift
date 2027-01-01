import CanopyBrainClient
import CanopyEngine
import Combine
import Foundation

/// What a look for models found. Only facts from the connection helper.
struct ModelFindings: Sendable {
    var connections: [ModelConnection] = []
    /// Connection ID to models confirmed to run on this Mac.
    var confirmedLocal: [String: [String]] = [:]
    var recommended: ModelConnection?
    var reason: String?
}

/// The door from the screens to the connection helper. Tests put their own here.
protocol ModelChecking: Sendable {
    func look(askAbout plan: ModelAccountCheck?, saved: PlannerModelSelection?) async throws -> ModelFindings
    /// Sends one fixed test sentence and returns the amount to count against the spending limit.
    func reply(from model: PlannerModelSelection, localOnly: Bool, remainingUSD: Double) async throws -> Double
    func testKey(_ key: String, candidate: APIKeyCandidate, limit: Double) async throws -> Double
    /// Runs the plan's own sign-in. `withCode` asks for a code to type instead of the browser page.
    func signIn(_ plan: ModelAccountCheck, withCode: Bool, progress: @escaping PlanSignIn.Progress) async throws
    /// Removes what Canopy keeps for a plan, never the sign-in.
    func disconnect(_ plan: ModelAccountCheck) async throws
    /// Ends the sign-in on this Mac and removes the plan's folder. Returns anything the user should also know.
    func signOut(_ plan: ModelAccountCheck) async throws -> String?
    /// Whether Canopy still keeps its own sign-in for a plan, even if the tool can't be used now.
    func keepsSignIn(_ plan: ModelAccountCheck) async -> Bool
    /// Asks a company's own app about its sign-in, or starts it after `goAhead`. Never connects a model.
    func client(_ action: ClientSignIn.Action, _ app: ClientApp, goAhead: @escaping SignInGoAhead) async throws -> ClientSignIn.Report
}

extension ModelChecking {
    func testKey(_ key: String, candidate: APIKeyCandidate, limit: Double) async throws -> Double {
        throw ModelConnectionError.helperUnavailable
    }
    func keepsSignIn(_ plan: ModelAccountCheck) async -> Bool { false }
    func client(_ action: ClientSignIn.Action, _ app: ClientApp, goAhead: @escaping SignInGoAhead) async throws -> ClientSignIn.Report {
        throw ModelConnectionError.helperUnavailable
    }
}

/// Finds and checks models for both the introduction and Settings. A model is saved
/// only after the user pressed Use for it and it really answered.
@MainActor
final class ModelConnections: ObservableObject {
    enum Search: Equatable { case looking, failed, found }

    struct Entry: Identifiable, Equatable {
        var row: ModelRow
        var kind: OnboardingChoice.Kind
        /// The exact model of a plan, when known.
        var model: String?
        var selection: PlannerModelSelection?
        var charge: String?
        var note: String?
        var toolsUnverified = false
        /// The company confirmed the account, even if the plan can't be used.
        var signedIn = false
        var hosted: HostedModel?
        var keyRevision: UUID?
        var keyVersion: String?
        var keyAccount: String? {
            guard kind == .key, let selection else { return nil }
            if let hosted { return hosted.keychainAccount }
            return ModelReplyAccount(provider: selection.routeID)?.rawValue
        }
        // A custom URL identifies the recipient on screen. Key removal groups by provider.
        var keyCompany: String? {
            guard kind == .key else { return nil }
            return hosted?.keyCompany ?? selection.flatMap { ModelIdentity($0).company } ?? row.company
        }
        var id: String { row.id }
        var company: String? { row.company }

        var canUse: Bool {
            guard selection != nil, !toolsUnverified else { return false }
            switch row.state {
            case .found, .signedIn, .keySaved, .working: return true
            case .blocked(let blocker):
                switch blocker {
                case .badKey, .modelRetired, .priceUnknown, .chargesUnclear, .planUsedUp: return false
                default: return true
                }
            default: return false
            }
        }
    }

    @Published private(set) var search = Search.looking
    @Published private(set) var entries: [Entry] = []
    @Published private(set) var savedKeys: Set<String> = []
    @Published var codexMessage: String?
    /// Companies whose sign-in Canopy still keeps on this Mac.
    @Published private(set) var keptSignIns: Set<String> = []
    /// The row whose check just failed.
    @Published var failed: String?
    /// How the last Disconnect or Sign out went, or why sign-in could not start.
    @Published private(set) var planMessage: String?
    private(set) var messagePlan: ModelAccountCheck?
    /// Disconnect and Sign out messages are stale once that plan is chosen again.
    private(set) var hidesMessageWhenInUse = true
    enum Ending { case disconnect, signOut }
    /// What failed and can be tried again, by company. The plan itself is already off.
    @Published private(set) var unfinished: [String: Set<Ending>] = [:]
    /// Companies whose Disconnect or Sign out is still running.
    var endingCompanies: Set<String> { Set(endings.keys.map(\.recipient)) }
    @Published private var endings: [ModelAccountCheck: Task<Void, Never>] = [:]
    /// An online backup that stopped being one because the new model stays on this Mac.
    @Published var droppedBackup: String?

    private let session: LiveSessionController
    /// Library protections must read the same session that receives checked model selections.
    var modelManagementSession: LiveSessionController { session }
    /// The user's own Claude Code and Grok Build. Nothing about models reads this.
    let clients: ClientConnections
    private var clientChanges: AnyCancellable?
    private let checks: any ModelChecking
    private let hasKey: @MainActor (String) -> Bool
    private var states: [String: ModelState] = [:]
    /// Exact models the user agreed to since this app was opened. Used only for Try again.
    private var agreed: Set<String> = []
    // The helper prices at most 512 input and 64 output tokens for the
    // fixed check. Enforce a one-cent ceiling even if catalog prices rise.
    private static let replyLimitUSD = 0.01
    private var retryPurpose: [String: Purpose] = [:]
    @Published private var lookup: (id: UUID, task: Task<Void, Never>)?
    private typealias Work = (id: UUID, task: Task<Void, Never>)
    /// Each plan has its own account check and sign-in, so one never cancels or resets another.
    @Published private var accountChecks: [ModelAccountCheck: Work] = [:]
    private var signIns: [ModelAccountCheck: Work] = [:]
    /// A status check that goes on to sign in when the account turns out to be signed out.
    private var connects: [ModelAccountCheck: UUID] = [:]
    /// Stopped work whose helper may still hold the plan's lock.
    private var stopping: [ModelAccountCheck: [Task<Void, Never>]] = [:]
    /// What each company last said about its account since Canopy opened. A look at this Mac can't know it.
    private var accounts: [ModelAccountCheck: Entry] = [:]
    /// Where each sign-in is, by plan ID.
    @Published private(set) var signInStages: [String: SignInStage] = [:]
    /// Why the last sign-in did not finish, by plan ID.
    @Published private(set) var signInProblems: [String: String] = [:]
    /// Plans to ask about once more when the user comes back from the browser.
    private var recheckOnReturn: Set<ModelAccountCheck> = []
    /// The user went to get or start a local tool, so look again when they come back.
    private var lookOnReturnUntil: Date?
    private var check: (id: UUID, row: String, task: Task<Void, Never>)?
    private var idle: AnyCancellable?

    init(session: LiveSessionController, checks: any ModelChecking, hasKey: (@MainActor (String) -> Bool)? = nil) {
        self.session = session
        self.checks = checks
        clients = ClientConnections(ask: { try await checks.client($0, $1, goAhead: $2) }, blocked: { [weak session] app in
            session.flatMap { Self.signInBlocked($0, app.name) }
        })
        let store = session.keychain
        self.hasKey = hasKey ?? { account in
            if let keychain = store as? KeychainStore { return keychain.containsAccount(account) == true }
            return !store.configuredAccounts([account]).isEmpty
        }
        readKeys()
        clientChanges = clients.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        idle = session.objectWillChange.sink { [weak self, weak session] _ in
            Task { @MainActor in
                session?.applyModelChangeWhenIdle()
                self?.forgetReopenProblems()
            }
        }
    }

    var discovering: Bool { lookup != nil || !accountChecks.isEmpty }

    /// Whether an answer about this model is still coming. Another plan's account check says nothing about it.
    func isLooking(at model: PlannerModelSelection?) -> Bool {
        lookup != nil || model.flatMap { ModelAccountCheck(rawValue: $0.routeID) }.map { accountChecks[$0] != nil } == true
    }

    /// Resume only the exact choice confirmed in setup. No sign-in, key read or paid probe.
    func hasSetupModel(_ selected: PlannerModelSelection) -> Bool {
        guard !isLooking(at: selected), search == .found, !isChecking, failed == nil,
              session.preferredPlannerModel == selected, !session.needsOnlineConfirmation,
              let row = entries.first(where: { $0.selection == selected }), !row.toolsUnverified else { return false }
        switch (row.kind, row.row.state) {
        case (.local, .found), (.local, .working):
            return true
        case (.plan, .signedIn), (.plan, .working):
            return !session.plannerLocalOnly && session.isSupportedSubscriptionModel(selected)
        case (.key, .keySaved), (.key, .working):
            guard !session.plannerLocalOnly, let account = row.keyAccount,
                  let version = row.keyRevision, session.keychain.keyRevision(for: account) == version,
                  let checked = session.preferences.effective.setupKeyVersion, row.keyVersion == checked,
                  session.keychain.setupKeyVersion(for: account) == checked, hasKey(account) else { return false }
            if ["compatible", "deepseek"].contains(selected.routeID) {
                guard let hosted = row.hosted, hosted.selection == selected,
                      hosted == session.preferences.effective.approvedHostedModel else { return false }
            }
            return true
        default:
            return false
        }
    }

    @Published private var pendingKey: (company: String, task: Task<Double, Error>)?
    var isChecking: Bool { check != nil || pendingKey != nil }
    func entry(_ id: String) -> Entry? { entries.first { $0.id == id } }

    // MARK: Looking

    /// Without a plan this asks only this Mac. With one, it asks that company about the account.
    @discardableResult
    func look(askAbout id: String? = nil) -> Task<Void, Never> {
        if let plan = id.flatMap(ModelAccountCheck.init(rawValue:)) { return checkAccount(plan) }
        lookup?.task.cancel()
        let token = UUID()
        if entries.isEmpty || search == .failed { search = .looking }
        let saved = session.preferredPlannerModel
        let task = Task { [weak self, checks] in
            let result: Result<ModelFindings, Error>
            do { result = .success(try await checks.look(askAbout: nil, saved: saved)) } catch { result = .failure(error) }
            let kept = await checks.keepsSignIn(.codex)
            guard let self, self.lookup?.id == token else { return }
            defer { self.lookup = nil }
            guard !Task.isCancelled else {
                self.search = .failed
                return
            }
            self.keptSignIns = kept ? [ModelAccountCheck.codex.recipient] : []
            switch result {
            case .success(let findings):
                for (app, id) in [(ClientApp.claudeCode, "claude-code"), (.grokBuild, ModelAccountCheck.grok.rawValue)] {
                    if let installed = findings.connections.first(where: { $0.routeID == id })?.installed { self.clients.found(app, installed: installed) }
                }
                self.apply(findings)
            case .failure: self.search = .failed
            }
            self.show()
        }
        lookup = (token, task)
        return task
    }

    /// Changes only this plan's row. An answer that was replaced, stopped or signed out meanwhile is dropped.
    private func checkAccount(_ plan: ModelAccountCheck) -> Task<Void, Never> {
        let id = plan.rawValue
        if let running = accountChecks.removeValue(forKey: plan) { stop(running.task, for: plan) }
        recheckOnReturn.remove(plan)
        let waiting = stopping[plan] ?? []
        let token = UUID()
        states[id] = .checking
        signInStages[id] = .checking
        signInProblems[id] = nil
        show()
        let saved = session.preferredPlannerModel
        let task = Task { [weak self, checks] in
            for old in waiting { await old.value }
            guard !Task.isCancelled else { return }
            let result: Result<ModelFindings, Error>
            do { result = .success(try await checks.look(askAbout: plan, saved: saved)) } catch { result = .failure(error) }
            let kept = await checks.keepsSignIn(.codex)
            guard let self, self.accountChecks[plan]?.id == token else { return }
            self.accountChecks[plan] = nil
            self.signInStages[id] = nil
            self.states[id] = nil
            self.keptSignIns = kept ? [ModelAccountCheck.codex.recipient] : []
            switch result {
            case .success(let findings):
                let row = Self.entries(from: findings).first { $0.id == id }
                self.accounts[plan] = nil
                if self.search == .found, let row { self.apply(row) } else { self.apply(findings) }
                // Facts about this Mac are read again by every look, so only the account is remembered.
                if let row, !row.toolsUnverified, row.row.state != .found, row.row.state != .notInstalled {
                    self.accounts[plan] = row
                }
            case .failure:
                self.states[id] = .blocked(.offline)
                if var row = self.entry(id) {
                    row.row.state = .blocked(.offline)
                    row.signedIn = false
                    self.accounts[plan] = row
                }
                // Only this row. `failed` is for the model being asked to reply, and would block one that works.
                self.signInProblems[id] = "Canopy couldn’t check your \(plan.toolName) account. Nothing changed. Try again."
            }
            self.show()
        }
        accountChecks[plan] = (token, task)
        return task
    }

    private func apply(_ findings: ModelFindings) {
        readKeys()
        let previous = entries
        var rows = Self.entries(from: findings)
        // This look only found that the tool is installed. Keep what the company said about the account.
        for index in rows.indices {
            guard let plan = ModelAccountCheck(rawValue: rows[index].id), var known = accounts[plan] else { continue }
            guard rows[index].row.state == .found else {
                accounts[plan] = nil
                continue
            }
            if rows.contains(where: { $0.row.recommended != nil }) { known.row.recommended = nil }
            rows[index] = known
        }
        // A saved xAI key can be chosen again after another model was used, like the other companies' keys.
        for hosted in [session.preferences.effective.approvedHostedModel, .compatible(.xai)].compactMap({ $0 }) {
            let model = hosted.selection
            guard !rows.contains(where: { $0.id == model.providerSpec }), hasKey(hosted.keychainAccount),
                  let candidate = APIKeyCandidate(hosted: hosted) else { continue }
            if session.plannerLocalOnly { states[model.providerSpec] = nil }
            rows.append(Entry(row: hosted.row(.keySaved), kind: .key, selection: model,
                charge: hosted.disclosure + " A fixed test sentence may be billed. " + candidate.taskDisclosure,
                hosted: hosted))
        }
        var versions: [String: String] = [:]
        for index in rows.indices {
            if let account = rows[index].keyAccount {
                rows[index].keyRevision = session.keychain.keyRevision(for: account)
                if versions[account] == nil { versions[account] = session.keychain.setupKeyVersion(for: account) }
                rows[index].keyVersion = versions[account]
                if states[rows[index].id] == .working, rows[index].selection == session.preferredPlannerModel,
                   versions[account] != session.preferences.effective.setupKeyVersion {
                    states[rows[index].id] = nil
                }
            }
        }
        for old in previous { forgetOutdated(old, next: rows.first { $0.id == old.id }) }
        entries = rows
        readCodexAddress()
        search = .found
    }

    private func apply(_ row: Entry) {
        if let index = entries.firstIndex(where: { $0.id == row.id }) {
            forgetOutdated(entries[index], next: row)
            entries[index] = row
        } else { entries.append(row) }
        if row.row.recommended != nil {
            for index in entries.indices where entries[index].id != row.id { entries[index].row.recommended = nil }
        }
        readCodexAddress()
    }

    /// An agreement or a reply counts only for the exact model, key and account it was given for.
    private func forgetOutdated(_ old: Entry, next: Entry?) {
        guard old.hosted != next?.hosted || old.keyRevision != next?.keyRevision || old.keyVersion != next?.keyVersion ||
            (old.selection != nil && old.selection != next?.selection) || next == nil ||
            (old.kind == .plan && next?.row.state != .signedIn) else { return }
        agreed.remove(old.id)
        // A plan's check or sign-in that is still running finishes by itself.
        if states[old.id] == .working || (old.kind == .plan && signInStages[old.id] == nil) { states[old.id] = nil }
    }

    private func readCodexAddress() {
        if entry(ModelAccountCheck.codex.rawValue)?.note == CodexDevice.unsupportedAddress {
            codexMessage = CodexDevice.unsupportedAddress
        } else if codexMessage == CodexDevice.unsupportedAddress {
            codexMessage = nil
        }
    }

    private func clearPreviousSuccess(except id: String) {
        for index in entries.indices where entries[index].id != id && entries[index].row.state == .working {
            states[entries[index].id] = nil
            entries[index].row.state = Self.restingState(entries[index])
        }
    }

    /// Puts what this session learned back on the rows.
    private func show() {
        for index in entries.indices {
            if let state = states[entries[index].id] { entries[index].row.state = state }
        }
    }

    static func entries(from findings: ModelFindings) -> [Entry] {
        func reason(_ connection: ModelConnection, _ model: String?) -> String? {
            guard findings.recommended?.id == connection.id, connection.id != "anthropic-api" else { return nil }
            if let spec = connection.selection, spec.modelID != model { return nil }
            if connection.selection == nil, model != connection.models.first { return nil }
            return findings.reason?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }
        return findings.connections.flatMap { connection -> [Entry] in
            if connection.local {
                if connection.models.isEmpty {
                    guard connection.installed == true else { return [] }
                    let off = connection.code == .offline
                    return [Entry(row: ModelRow(id: connection.id, name: connection.name, state: off ? .notRunning : .blocked(.noModel)),
                                  kind: .local, note: off ? nil : connection.detail)]
                }
                let route = connection.id.replacingOccurrences(of: "-local", with: "")
                let confirmed = Set(findings.confirmedLocal[connection.id] ?? [])
                return connection.models.map { id in
                    let model = PlannerModelSelection(routeID: route, modelID: id)
                    let stays = confirmed.contains(id)
                    return Entry(row: ModelRow(id: model.providerSpec, name: ModelIdentity(model).name, state: stays ? .found : .blocked(.noModel),
                                               recommended: stays ? reason(connection, id) : nil),
                                 kind: .local, selection: stays ? model : nil,
                                 note: stays ? nil : "Canopy couldn’t confirm that this is a chat model that runs on this Mac.")
                }
            }
            if let plan = ModelAccountCheck(rawValue: connection.id) { return [Self.entry(connection, plan, reason(connection, connection.models.first))] }
            guard let route = connection.id.hasSuffix("-api") ? String(connection.id.dropLast(4)) : nil,
                  let account = ModelReplyAccount(provider: route) else { return [] }
            // These routes need address/key setup and hosted launch approval before Use can work.
            switch account {
            case .deepseek, .compatible: return []
            case .openai, .anthropic, .gemini: break
            }
            let company = ModelIdentity(PlannerModelSelection(routeID: route, modelID: "x")).company ?? connection.recipient
            guard connection.keyStored == true, !connection.models.isEmpty else {
                let name = ["OpenAI": "GPT", "Anthropic": "Claude", "Google": "Gemini"][company] ?? company
                return [Entry(row: ModelRow(id: connection.id, name: name, company: company, state: .found), kind: .key,
                              note: connection.keyStored == nil ? "Canopy couldn’t check for a saved key." : nil)]
            }
            return connection.models.map { id in
                let model = PlannerModelSelection(routeID: route, modelID: id)
                return Entry(row: ModelRow(id: model.providerSpec, name: ModelIdentity(model).name, company: company, state: .keySaved,
                                           recommended: reason(connection, id)), kind: .key, selection: model)
            }
        }
    }

    private static func entry(_ connection: ModelConnection, _ plan: ModelAccountCheck, _ reason: String?) -> Entry {
        let name = ModelIdentity.plans[connection.id] ?? connection.name
        var entry = Entry(row: ModelRow(id: connection.id, name: name, company: plan.recipient, state: .found), kind: .plan)
        entry.signedIn = connection.signedIn == true
        // A stale sign-in or billing result cannot override the current catalog.
        if plan == .grok || connection.code != .notInstalled,
           let reason = PlannerModelCatalog.subscriptionProviders.first(where: { $0.id == connection.id })?.unavailableReason {
            entry.toolsUnverified = true
            entry.signedIn = false
            entry.row.state = .blocked(.chargesUnclear(canAccept: false))
            entry.note = PlanSignIn.unavailable(plan) ?? reason
            return entry
        }
        switch connection.code {
        case .notInstalled: entry.row.state = .notInstalled
        case .consentRequired: break
        case .signedOut: entry.row.state = .signedOut
        case .limitReached:
            entry.row.state = .blocked(.planUsedUp(resets: connection.resetAt.map { Date(timeIntervalSince1970: Double($0)) }))
        case .accessDenied:
            entry.row.state = .blocked(.chargesUnclear(canAccept: false))
            entry.note = connection.detail.isEmpty ? ModelAccountCheck.antigravitySuspended : connection.detail
        case .offline: entry.row.state = .blocked(.offline)
        case .timedOut: entry.row.state = .blocked(.busy)
        case .busy:
            entry.row.state = .blocked(.busy)
            entry.note = connection.detail
        case .accountAddressUnsupported where plan == .codex:
            entry.row.state = .blocked(.chargesUnclear(canAccept: false))
            entry.note = CodexDevice.unsupportedAddress
        case .toolsUnverified:
            entry.toolsUnverified = true
            entry.row.state = .blocked(.chargesUnclear(canAccept: false))
            entry.note = plan == .codex ? CodexDevice.unavailable : "Canopy can’t yet confirm that \(SettingsContent.toolName(name))’s own tools are off."
        case .quotaUnknown:
            entry.row.state = .blocked(.chargesUnclear(canAccept: false))
            entry.note = "You’re signed in, but Canopy can’t see whether your plan has usage left, so it stays off."
        case .billingUnverified, .ready:
            guard connection.needsCreditAgreement || connection.usable, let model = connection.models.first else { fallthrough }
            entry.row.state = .signedIn
            entry.row.recommended = reason
            entry.model = RunReceipt.friendlyModelName(model)
            entry.selection = PlannerModelSelection(routeID: connection.id, modelID: model)
            if plan == .codex {
                entry.charge = "Model " + model + ". " + CodexDevice.disclosure
            } else if plan == .antigravity {
                entry.charge = "Model " + model + ". " + ModelAccountCheck.antigravityDisclosure
            } else {
                entry.charge = connection.detail
            }
        default:
            entry.row.state = .blocked(.chargesUnclear(canAccept: false))
            entry.note = connection.detail
        }
        return entry
    }

    // MARK: Using

    enum Purpose { case main, backup }

    func requiresClaudeSDKDisconnect(_ id: String, as purpose: Purpose = .main) -> Bool {
        guard let model = entry(id)?.selection else { return false }
        return !session.allowsClaudeSDKSelection(model, asBackup: purpose == .backup)
    }

    /// `agreed` is true only when the user pressed Use on the sheet that names the company.
    @discardableResult
    func use(_ id: String, agreed now: Bool, as purpose: Purpose = .main) -> Task<Void, Never>? {
        guard !isChecking, let entry = entry(id), entry.canUse, let model = entry.selection,
              session.allowsClaudeSDKSelection(model, asBackup: purpose == .backup) else { return nil }
        if let plan = ModelAccountCheck(rawValue: id), endings[plan] != nil { return nil }
        if let hosted = entry.hosted {
            guard purpose == .main, hosted == session.preferences.effective.approvedHostedModel || hosted == .compatible(.xai),
                  hosted.selection == model else { return nil }
        }
        let keyRevision = entry.keyAccount.flatMap { session.keychain.keyRevision(for: $0) }
        let checkedVersion = entry.keyAccount.flatMap { session.keychain.setupKeyVersion(for: $0) }
        guard now || (keyRevision == entry.keyRevision && checkedVersion == entry.keyVersion) else { return nil }
        if entry.company != nil {
            guard now || agreed.contains(id) else { return nil }
            agreed.insert(id)
        }
        clearMessage(for: id)
        signInProblems[id] = nil
        retryPurpose[id] = purpose
        let token = UUID(), before = entry.row.state
        let generation = session.generation, context = session.contextRevision
        let settings = session.preferences.effective.revision, entryID = session.activeEntryID
        // A completion from an old task, chat or model may settle its cost,
        // but cannot change the selection or retain a retry permission.
        let stillCurrent = { @MainActor [weak self] in
            guard let self, self.check?.id == token else { return false }
            guard !Task.isCancelled, session.allowsClaudeSDKSelection(model, asBackup: purpose == .backup),
                  session.generation == generation, session.contextRevision == context,
                  session.activeEntryID == entryID, session.preferences.effective.revision == settings,
                  entry.keyAccount.flatMap({ session.keychain.setupKeyVersion(for: $0) }) == checkedVersion,
                  entry.keyAccount.flatMap({ session.keychain.keyRevision(for: $0) }) == keyRevision else {
                self.agreed.remove(id)
                self.stopCheck()
                self.show()
                return false
            }
            return true
        }
        failed = nil
        states[id] = .checking
        show()
        // Pressing Use on the sheet is the choice to go online for this check.
        let localOnly = entry.company == nil && session.plannerLocalOnly
        let task = Task { [weak self, checks, session] in
            // The helper prices the check. Never hold the current task's
            // allowance while waiting for that price.
            if entry.kind == .key, session.isRunning {
                for await running in session.$isRunning.values {
                    if !running && !session.isRunning { break }
                }
            }
            guard stillCurrent() else { return }
            let left = session.remainingAllowance
            let hold = entry.kind == .key ? min(left, Self.replyLimitUSD) : 0
            session.replyReservationsUSD += hold
            let result: Result<Double, Error>
            do {
                try Task.checkCancellation()
                guard entry.kind != .key || left > 0 else { throw ModelReplyCheckError.rejected("budget_exceeded") }
                if let hosted = entry.hosted {
                    guard let candidate = APIKeyCandidate(hosted: hosted),
                          let key = try session.keychain.getSecret(for: hosted.keychainAccount) else {
                        throw ModelReplyCheckError.rejected("auth_required")
                    }
                    result = .success(try await checks.testKey(key, candidate: candidate, limit: hold))
                } else {
                    result = .success(try await checks.reply(from: model, localOnly: localOnly,
                                                             remainingUSD: entry.kind == .key ? hold : left))
                }
            } catch { result = .failure(error) }
            session.replyReservationsUSD = max(0, session.replyReservationsUSD - hold)
            // A stopped check may still have cost something.
            switch result {
            case .success(let amount): session.replyReservationsUSD += amount
            case .failure(let error): session.replyReservationsUSD += (error as? ModelReplyCheckError)?.reservedUSD ?? 0
            }
            guard stillCurrent(), let self else { return }
            self.check = nil
            guard self.entry(id)?.selection == model, self.entry(id)?.hosted == entry.hosted else { return }
            switch result {
            case .success:
                let backup = self.session.plannerFallback
                let saved = purpose == .main
                    ? self.session.saveChosenModel(model, hosted: entry.hosted, setupKeyVersion: checkedVersion)
                    : self.session.saveBackupModel(model)
                // Explicit Use can verify a replacement before the next discovery.
                // Publish only the versions covered by stillCurrent(), never a fresh read.
                if saved, entry.kind == .key, let index = self.entries.firstIndex(where: { $0.id == id }) {
                    self.entries[index].keyRevision = keyRevision
                    self.entries[index].keyVersion = checkedVersion
                }
                self.states[id] = saved ? .working : before
                if !saved { self.states[id] = .blocked(.busy); self.failed = id }
                if saved, purpose == .main {
                    self.clearPreviousSuccess(except: id)
                    self.droppedBackup = nil
                    if let backup, !ModelIdentity.isLocal(backup), self.session.plannerFallback == nil {
                        self.droppedBackup = ModelIdentity(backup).name
                    }
                }
                self.session.applyModelChangeWhenIdle()
            case .failure(let error):
                if let problem = error as? CodexDevice.Failure { self.codexMessage = problem.message }
                if id == ModelAccountCheck.codex.rawValue, self.codexMessage == CodexDevice.unsupportedAddress {
                    self.agreed.remove(id)
                    self.states[id] = .blocked(.chargesUnclear(canAccept: false))
                    self.failed = nil
                    break
                }
                self.states[id] = error is CancellationError ? before : .blocked(Self.blocker(for: error, entry, limit: self.session.preferences.value.maxSpendUSD))
                self.failed = error is CancellationError ? nil : id
            }
            self.show()
        }
        check = (token, id, task)
        return task
    }

    static func blocker(for error: Error, _ entry: Entry, limit: Double) -> Blocker {
        switch (error as? ModelReplyCheckError)?.code {
        case "auth_required", "key_changed": return entry.kind == .key ? .badKey : .signedOut
        case "budget_exceeded": return .spendingLimit(Decimal(limit))
        case "price_unknown": return .priceUnknown
        case "quota_exhausted": return .planUsedUp(resets: nil)
        case "access_suspended", "tools_unverified", "billing_unverified", "key_override_unknown", "quota_unknown": return .chargesUnclear(canAccept: false)
        case "offline": return entry.kind == .local ? .localServerOff : .offline
        case "local_unverified": return .noModel
        default: return .busy
        }
    }

    func canRetry(_ id: String) -> Bool { entry(id).map { $0.canUse && ($0.company == nil || agreed.contains(id)) } ?? false }

    func retry(_ id: String) {
        use(id, agreed: false, as: retryPurpose[id] ?? .main)
    }

    func cancelBackupCheck() {
        guard let check, retryPurpose[check.row] == .backup else { return }
        agreed.remove(check.row)
        stopCheck()
    }

    func cancelOnlineChecks() {
        pendingKey?.task.cancel()
        if let check, agreed.contains(check.row) { stopCheck() }
        agreed.removeAll()
    }

    func stopCheck() {
        pendingKey?.task.cancel()
        guard let check else { return }
        check.task.cancel()
        self.check = nil
        states[check.row] = nil
        if let index = entries.firstIndex(where: { $0.id == check.row }) {
            entries[index].row.state = Self.restingState(entries[index])
        }
    }

    /// Shown by its address, which is already on the row.
    nonisolated static func isCustom(_ row: ModelRow) -> Bool { row.id.hasPrefix("compatible:") && row.company != APIKeyCandidate.xai }

    private static func restingState(_ entry: Entry) -> ModelState {
        switch entry.kind {
        case .local: .found
        case .key: .keySaved
        case .plan: .signedIn
        }
    }

    /// The one Sign in action. Asks the company about the account first, and opens its sign-in only if needed.
    @discardableResult
    func connect(_ id: String) -> Task<Void, Never>? {
        guard let plan = signInPlan(id) else { return nil }
        // Canopy's own sign-in can't change elsewhere. A shared one can, so ask again before opening a page.
        if !plan.sharesSignIn, [.signedOut, .blocked(.signedOut)].contains(entry(id)?.row.state) { return signIn(id) }
        clearMessage(for: id)
        signInProblems[id] = nil
        if plan == .codex { codexMessage = nil }
        if failed == id { failed = nil }
        let token = UUID()
        connects[plan] = token
        let account = checkAccount(plan)
        return Task { [weak self] in
            await account.value
            guard let self, self.connects[plan] == token else { return }
            self.connects[plan] = nil
            guard self.entry(id)?.row.state == .signedOut else { return }
            await self.signIn(id)?.value
        }
    }

    /// Why a browser page may not open now.
    static func signInBlocked(_ session: LiveSessionController, _ name: String) -> String? {
        if session.isRunning { return "Finish or stop the current task, then sign in to \(name)." }
        return session.liveEnabled ? "Turn off live voice and screen, then sign in to \(name)." : nil
    }

    /// The plan, if its sign-in may start now. Says why not when the user can change that.
    private func signInPlan(_ id: String) -> ModelAccountCheck? {
        guard let plan = ModelAccountCheck(rawValue: id), entry(id)?.toolsUnverified == false,
              endings[plan] == nil else { return nil }
        guard plan == .codex || plan == .antigravity, states[id] != .checking, signInStages[id] == nil else { return nil }
        if let message = Self.signInBlocked(session, plan.toolName) {
            if plan == .codex {
                codexMessage = message
            } else {
                planMessage = message
                messagePlan = plan
                hidesMessageWhenInUse = false
            }
            signInProblems[id] = message
            return nil
        }
        return plan
    }

    @discardableResult
    func signIn(_ id: String, withCode: Bool = false) -> Task<Void, Never>? {
        guard let plan = signInPlan(id) else { return nil }
        clearMessage(for: id)
        if plan == .codex { codexMessage = nil }
        signInProblems[id] = nil
        recheckOnReturn.remove(plan)
        if failed == id { failed = nil }
        states[id] = .checking
        signInStages[id] = withCode ? .code : .opening
        show()
        let waiting = stopping[plan] ?? []
        let token = UUID()
        let task = Task { [weak self, checks] in
            // A stopped sign-in may still be closing its helper.
            for old in waiting { await old.value }
            do {
                try Task.checkCancellation()
                // A task may have started during that wait.
                guard self?.advance(plan, token, to: withCode ? .code : .opening) == true else { return }
                try await checks.signIn(plan, withCode: withCode) { [weak self] in self?.advance(plan, token, to: $0) ?? false }
                guard let self, self.signIns[plan]?.id == token else { return }
                self.signIns[plan] = nil
                await self.checkAccount(plan).value
            } catch {
                guard let self, self.signIns[plan]?.id == token else { return }
                self.signIns[plan] = nil
                let reachedPage = switch self.signInStages[id] { case .browser, .code: true; default: false }
                self.signInStages[id] = nil
                self.restore(plan)
                let message = (error as? CodexDevice.Failure)?.message ?? (error as? PlanProblem)?.message
                    ?? "Sign-in didn’t finish. Try again."
                self.signInProblems[id] = message
                if plan == .codex { self.codexMessage = message }
                if message == CodexDevice.unsupportedAddress {
                    self.signInProblems[id] = nil
                    if var row = self.entry(id) {
                        row.row.state = .blocked(.chargesUnclear(canAccept: false))
                        row.note = message
                        self.accounts[plan] = row
                        self.apply(row)
                    }
                } else if reachedPage {
                    // The user may still have finished in the browser. Ask once more when they come back.
                    self.recheckOnReturn.insert(plan)
                }
                self.show()
            }
        }
        signIns[plan] = (token, task)
        return task
    }

    /// False when this sign-in was replaced, or a task or live session started since. Then it is stopped and nothing opens.
    private func advance(_ plan: ModelAccountCheck, _ token: UUID, to stage: SignInStage) -> Bool {
        guard signIns[plan]?.id == token else { return false }
        let id = plan.rawValue
        if stage == .codePage { return mayReopen(id) }
        if let reason = Self.signInBlocked(session, plan.toolName) {
            stopAccountWork(plan)
            restore(plan)
            signInProblems[id] = reason
            if plan == .codex { codexMessage = reason }
            show()
            return false
        }
        signInStages[id] = stage
        return true
    }

    /// Stops this plan's sign-in or account check. Other plans go on.
    func cancelSignIn(_ id: String) {
        guard let plan = ModelAccountCheck(rawValue: id), signInStages[id] != nil else { return }
        stopAccountWork(plan)
        signInProblems[id] = nil
        restore(plan)
        show()
    }

    /// The browser can't come back to this Mac, so type a code instead.
    func useCode(_ id: String) {
        // Keep the sign-in that waits. Stopping it for a code that can't start now would only lose it.
        guard mayReopen(id) else { return }
        cancelSignIn(id)
        signIn(id, withCode: true)
    }

    func signInPage(_ id: String) -> URL? {
        guard case .browser(let page?) = signInStages[id], mayReopen(id) else { return nil }
        return page
    }

    /// Reopening must not cover a task or live session that started while the sign-in waited.
    /// The sign-in goes on, and its row says why until the session ends.
    private func mayReopen(_ id: String) -> Bool {
        guard signInStages[id] != nil, let plan = ModelAccountCheck(rawValue: id) else { return true }
        signInProblems[id] = Self.signInBlocked(session, plan.toolName)
        return signInProblems[id] == nil
    }

    /// A reason shown beside a waiting sign-in is over once the session is.
    private func forgetReopenProblems() {
        guard !session.isRunning, !session.liveEnabled else { return }
        for id in signInStages.keys where signInProblems[id] != nil { signInProblems[id] = nil }
    }

    private func stopAccountWork(_ plan: ModelAccountCheck) {
        connects[plan] = nil
        recheckOnReturn.remove(plan)
        if let running = signIns.removeValue(forKey: plan) { stop(running.task, for: plan) }
        if let running = accountChecks.removeValue(forKey: plan) { stop(running.task, for: plan) }
        signInStages[plan.rawValue] = nil
    }

    private func stop(_ task: Task<Void, Never>, for plan: ModelAccountCheck) {
        task.cancel()
        stopping[plan, default: []].append(task)
        Task { [weak self] in
            await task.value
            self?.stopping[plan]?.removeAll { $0 == task }
        }
    }

    /// Back to what the company last said, or to not checked.
    private func restore(_ plan: ModelAccountCheck) {
        let id = plan.rawValue
        states[id] = nil
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        if let known = accounts[plan] {
            entries[index] = known
        } else if !entries[index].toolsUnverified, entries[index].row.state != .notInstalled {
            let old = entries[index].row
            entries[index] = Entry(row: ModelRow(id: id, name: old.name, company: old.company, state: .found), kind: .plan)
        }
    }

    /// One place for both screens. Opening the app's page is left to the screen.
    func sendToClient(_ app: ClientApp, _ action: ClientAction, open: (URL) -> Void) {
        switch action {
        case .signIn: clients.signIn(app)
        case .check: clients.check(app)
        case .cancel: clients.cancel(app)
        case .howToGet:
            willGetTool()
            open(app.page)
        }
    }

    func willGetTool() { lookOnReturnUntil = Date(timeIntervalSinceNow: 30 * 60) }

    /// Canopy came to the front again. Starts nothing unless the user left to sign in or to get a tool.
    func userReturned() {
        guard !session.isRunning, !session.liveEnabled else { return }
        clients.userReturned()
        for plan in recheckOnReturn where signInStages[plan.rawValue] == nil && endings[plan] == nil {
            signInProblems[plan.rawValue] = nil
            if plan == .codex { codexMessage = nil }
            _ = checkAccount(plan)
        }
        recheckOnReturn = []
        if let until = lookOnReturnUntil, until > Date(), lookup == nil, !isChecking { look() }
    }

    func chooseAnotherModel() {
        let id = ModelAccountCheck.codex.rawValue
        states[id] = nil
        accounts[.codex] = nil
        signInProblems[id] = nil
        codexMessage = nil
        look()
    }

    // MARK: Keys and plans

    private var customAccounts: [String] {
        APIKeyCandidate.customAccounts(session.defaults).filter { $0 != CompatibleServer.xai.keychainAccount }
    }

    private func readKeys() {
        savedKeys = Set(ModelIdentity.keyAccounts.filter { hasKey($0.value) }.keys)
        if customAccounts.contains(where: hasKey) { savedKeys.insert(APIKeyCandidate.custom) }
        if hasKey(CompatibleServer.xai.keychainAccount) { savedKeys.insert(APIKeyCandidate.xai) }
    }

    /// Only called by the sheet's explicit Test and use action. A failed probe never
    /// touches Keychain or the selected route, including when replacing an active key.
    func testAndUse(_ candidate: APIKeyCandidate, key: String) async -> String? {
        let unavailable = "Finish the current task or check, then try again."
        guard session.allowsClaudeSDKSelection(candidate.model) else { return LiveSessionController.claudeSDKDisconnectMessage }
        guard !isChecking, session.canApplySetup, !session.reviewedVoice.isActive else { return unavailable }
        guard !key.isEmpty, key.utf8.count <= 8192, !key.contains(where: { $0.isWhitespace }),
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return "Enter a valid API key." }
        let entryID = session.activeEntryID
        let revision = session.preferences.effective.revision
        let generation = session.generation, context = session.contextRevision
        let store = session.keychain, account = candidate.account
        let version = store.keyRevision(for: account)
        let previousVersion = store.setupKeyVersion(for: account)
        let hold = min(Self.replyLimitUSD, session.remainingAllowance)
        guard hold > 0 else { return "Your spending limit has been reached." }
        let probe = Task { [checks] in
            try Task.checkCancellation()
            return try await checks.testKey(key, candidate: candidate, limit: hold)
        }
        pendingKey = (candidate.company, probe)
        defer { pendingKey = nil }
        session.replyReservationsUSD += hold
        do {
            let spent = try await withTaskCancellationHandler {
                try await probe.value
            } onCancel: { probe.cancel() }
            session.replyReservationsUSD += spent - hold
        } catch {
            session.replyReservationsUSD += ((error as? ModelReplyCheckError)?.reservedUSD ?? 0) - hold
            return APIKeyCandidate.failure(error)
        }
        guard !Task.isCancelled, !probe.isCancelled else { return unavailable }
        guard session.allowsClaudeSDKSelection(candidate.model) else { return LiveSessionController.claudeSDKDisconnectMessage }
        guard session.activeEntryID == entryID, session.canApplySetup, session.generation == generation,
              session.contextRevision == context, session.preferences.effective.revision == revision,
              store.setupKeyVersion(for: account) == previousVersion,
              store.keyRevision(for: account) == version else { return unavailable }
        do {
            let old = try store.getSecret(for: account)
            try store.setSecret(key, for: account)
            guard let checked = store.setupKeyVersion(for: account),
                  session.saveChosenModel(candidate.model, hosted: candidate.hosted, setupKeyVersion: checked) else {
                if let old { try store.setSecret(old, for: account) }
                else { try store.deleteSecret(for: account) }
                return unavailable
            }
        } catch { return "Couldn’t update Keychain. Check the saved connection before trying again." }
        if candidate.server != nil {
            let records = Set(APIKeyCandidate.customAccounts(session.defaults)).union([account])
            session.defaults.set(Array(records), forKey: APIKeyCandidate.accountsKey)
        }
        keysChanged([candidate.company])
        clearPreviousSuccess(except: candidate.model.providerSpec)
        states[candidate.model.providerSpec] = .working
        show()
        return nil
    }

    func removeKey(for company: String) -> Bool {
        let accounts = switch company {
        case APIKeyCandidate.custom: customAccounts
        case APIKeyCandidate.xai: [CompatibleServer.xai.keychainAccount]
        default: [ModelIdentity.keyAccounts[company]].compactMap { $0 }
        }
        guard !accounts.isEmpty else { return false }
        do {
            for account in accounts { try session.keychain.deleteSecret(for: account) }
        } catch { return false }
        let left = APIKeyCandidate.customAccounts(session.defaults).filter { !accounts.contains($0) }
        session.defaults.set(left.isEmpty ? nil : left, forKey: APIKeyCandidate.accountsKey)
        forget(company)
        return true
    }

    /// After every saved key was deleted somewhere else.
    func keysWereDeleted() {
        ModelIdentity.keyAccounts.keys.forEach(forget)
        forget(APIKeyCandidate.custom)
        forget(APIKeyCandidate.xai)
    }

    private func keyCompany(_ model: PlannerModelSelection) -> String? {
        if let hosted = session.preferences.value.hostedModel, hosted.selection == model { return hosted.keyCompany }
        return ModelIdentity(model).company
    }

    private func forget(_ company: String) {
        if pendingKey?.company == company { pendingKey?.task.cancel() }
        // A model that needs this key can't answer any more. Say so now, not in the next task.
        session.forgetModels { !ModelIdentity.isPlan($0) && keyCompany($0) == company }
        keysChanged([company])
    }

    private func keysChanged(_ companies: Set<String>) {
        if let row = check?.row, companies.contains(entry(row)?.keyCompany ?? "") { stopCheck() }
        // Invalidate even before the first discovery after a save, and even if the
        // next discovery fails. A deleted credential can no longer prove readiness.
        for id in Set(states.keys).union(agreed) {
            guard let model = PlannerModelSelection(providerSpec: id), !ModelIdentity.isPlan(model),
                  let company = entry(id)?.keyCompany ?? keyCompany(model), companies.contains(company) else { continue }
            states[id] = nil
            agreed.remove(id)
            retryPurpose[id] = nil
        }
        entries.removeAll { companies.contains($0.keyCompany ?? "") }
        failed = nil
        readKeys()
        // A running helper still holds the old key.
        session.requiresFreshSetupPlan = true
        session.applyModelChangeWhenIdle()
        look()
    }

    /// Stops the plan, then clears Canopy's own settings for it. The company's tool stays signed in.
    @discardableResult
    func disconnect(_ company: String) -> Task<Void, Never>? {
        guard let plan = ModelAccountCheck(company: company) else { removePlan(company); return nil }
        return end(plan, .disconnect, done: plan.disconnectedMessage) { try await $0.disconnect(plan); return nil }
    }

    /// The screen asked first, because this can reach the company's other apps.
    @discardableResult
    func signOut(_ plan: ModelAccountCheck) -> Task<Void, Never> {
        end(plan, .signOut, done: plan.signedOutMessage) { try await $0.signOut(plan) }
    }

    /// A finished message is out of date once the user signs in or chooses that plan again.
    private func clearMessage(for id: String) {
        guard messagePlan?.rawValue == id else { return }
        planMessage = nil
        messagePlan = nil
        hidesMessageWhenInUse = true
    }

    private func end(_ plan: ModelAccountCheck, _ ending: Ending, done: String,
                     _ work: @escaping @Sendable (any ModelChecking) async throws -> String?) -> Task<Void, Never> {
        if let running = endings[plan] { return running }
        let id = plan.rawValue, company = plan.recipient
        if check?.row == id { stopCheck() }
        // A sign-in or check still running would hold the plan's lock, and its answer is out of date now.
        stopAccountWork(plan)
        accounts[plan] = nil
        signInProblems[id] = nil
        restore(plan)
        lookup?.task.cancel()
        lookup = nil
        removePlan(plan.recipient)
        agreed.remove(id)
        states[id] = nil
        failed = nil
        planMessage = nil
        if plan == .codex { codexMessage = nil }
        messagePlan = plan
        hidesMessageWhenInUse = true
        // Listed until it works, so the button is still there for another try.
        unfinished[company, default: []].insert(ending)
        let waiting = stopping[plan] ?? []
        let task = Task { [weak self, checks] in
            for old in waiting { await old.value }
            let message: String
            var finished = false
            do {
                message = try await work(checks) ?? done
                finished = true
            } catch let problem as PlanProblem {
                message = problem.message
            } catch {
                message = (error as? RemovalError)?.errorDescription
                    ?? "Canopy stopped using \(plan.toolName), but couldn’t finish. Try again."
            }
            guard let self else { return }
            self.endings[plan] = nil
            if finished {
                // Signing out also covers a Disconnect that failed earlier, but not the reverse.
                if ending == .disconnect { self.unfinished[company]?.remove(.disconnect) } else { self.unfinished[company] = nil }
                if self.unfinished[company]?.isEmpty == true { self.unfinished[company] = nil }
            }
            self.planMessage = message
            self.look()
        }
        endings[plan] = task
        return task
    }

    /// Stops the plan at once. Using it again shows the sheet again.
    func removePlan(_ company: String) {
        if session.heldParagraph != nil || session.paragraph != nil {
            session.emergencyStop(reason: "Plan removed in Settings")
        }
        let used = [session.preferredPlannerModel, session.plannerFallback].compactMap { $0 }
            .contains { ModelIdentity.isPlan($0) && ModelIdentity($0).company == company }
        if let id = check?.row, entry(id)?.kind == .plan, entry(id)?.company == company { stopCheck() }
        for entry in entries where entry.kind == .plan && entry.company == company { agreed.remove(entry.id) }
        guard used else { return }
        if session.isRunning { session.emergencyStop(reason: "Plan removed in Settings") }
        session.forgetModels { ModelIdentity.isPlan($0) && ModelIdentity($0).company == company }
        for entry in entries where entry.kind == .plan && entry.company == company { agreed.remove(entry.id); states[entry.id] = nil }
        session.applyModelChangeWhenIdle()
        look()
    }
}

/// The real helper. One per app run, so an answer counts for this session only.
actor LiveModelChecks: ModelChecking {
    private let root: URL
    private let secrets: any SecretStoring
    private let service: ModelConnectionService
    private let local = LocalModelCheck()
    /// One per plan, because a service drops its last check when a new one starts.
    private var accounts: [ModelAccountCheck: ModelConnectionService] = [:]
    private var proof: ModelReplyProof?

    init(root: URL, secrets: any SecretStoring) {
        self.root = root
        self.secrets = secrets
        service = ModelConnectionService(repoRoot: root)
    }

    func look(askAbout plan: ModelAccountCheck?, saved: PlannerModelSelection?) async throws -> ModelFindings {
        let confirmed = await local.confirmed()
        try Task.checkCancellation()
        let api = saved.flatMap { ["openai", "anthropic", "gemini"].contains($0.routeID) ? $0 : nil }
        let report = try await service(for: plan).discover(checkOnline: plan, verifiedLocal: confirmed, savedAPIModel: api, answered: proof)
        return ModelFindings(connections: report.connections, confirmedLocal: confirmed,
                             recommended: report.recommended, reason: report.recommendationReason)
    }

    private func service(for plan: ModelAccountCheck?) -> ModelConnectionService {
        guard let plan else { return service }
        if let known = accounts[plan] { return known }
        let made = ModelConnectionService(repoRoot: root, sessionID: service.sessionID)
        accounts[plan] = made
        return made
    }

    func testKey(_ key: String, candidate: APIKeyCandidate, limit: Double) async throws -> Double {
        try Task.checkCancellation()
        let scratch = InMemorySecretStore()
        try scratch.setSecret(key, for: candidate.account)
        let consent = ModelReplyConsent(model: candidate.model, recipient: candidate.recipient,
            useApproved: true, sharingApproved: true, billingApproved: true, maxSpendUSD: limit,
            compatible: candidate.server)
        guard let probe = SelectedReplyKey(repoRoot: root, model: candidate.model, sessionID: service.sessionID,
            localOnly: false, consent: consent, remainingUSD: limit, secrets: scratch)
        else { throw ModelReplyCheckError.rejected("unsupported") }
        let answer = try await withTaskCancellationHandler { try await probe.check() } onCancel: { probe.revoke() }
        return answer.reservedUSD
    }

    func reply(from model: PlannerModelSelection, localOnly: Bool, remainingUSD: Double) async throws -> Double {
        let id = service.sessionID
        if ModelIdentity.isLocal(model) {
            // Look again: the server may have changed since the list was made.
            let stays = await local.confirmed()["\(model.routeID)-local"]?.contains(model.modelID) == true
            proof = try await ModelReplyCheckService(repoRoot: root).check(model, sessionID: id, localOnly: localOnly, verifiedLocal: stays)
            return 0
        }
        guard !localOnly, let company = ModelIdentity(model).company else { throw ModelReplyCheckError.rejected("unsupported") }
        let account = ModelReplyAccount(provider: model.routeID)
        guard account == nil || remainingUSD > 0 else { throw ModelReplyCheckError.rejected("budget_exceeded") }
        // The user pressed Use on the sheet for this exact model. This covers one fixed test sentence.
        let consent = ModelReplyConsent(model: model, recipient: company, useApproved: true, sharingApproved: true,
                                        billingApproved: true, maxSpendUSD: remainingUSD)
        let answer: ModelReplyProof
        if account != nil {
            guard let key = SelectedReplyKey(repoRoot: root, model: model, sessionID: id, localOnly: false, consent: consent,
                                             remainingUSD: remainingUSD, secrets: secrets) else {
                throw ModelReplyCheckError.rejected("unsupported")
            }
            answer = try await withTaskCancellationHandler { try await key.check() } onCancel: { key.revoke() }
        } else {
            answer = try await ModelReplyCheckService(repoRoot: root).check(model, sessionID: id, localOnly: false, consent: consent)
        }
        proof = answer
        return answer.reservedUSD
    }

    func signIn(_ plan: ModelAccountCheck, withCode: Bool, progress: @escaping PlanSignIn.Progress) async throws {
        switch plan {
        case .codex:
            try await PlanSignIn.codex(root: root, withCode: withCode, progress: progress)
        case .antigravity:
            do { try await AntigravitySignIn.run(root: root) { progress(.browser(nil)) } }
            catch let error as AntigravitySignIn.Failure { throw PlanProblem(message: error.message) }
        case .grok:
            throw ModelConnectionError.helperUnavailable
        }
    }

    func client(_ action: ClientSignIn.Action, _ app: ClientApp, goAhead: @escaping SignInGoAhead) async throws -> ClientSignIn.Report {
        try await ClientSignIn.run(action, app, root: root, goAhead: goAhead)
    }

    /// Looks only for the file, and never opens it.
    func keepsSignIn(_ plan: ModelAccountCheck) async -> Bool {
        guard plan == .codex else { return false }
        let name = ProcessInfo.processInfo.environment["CANOPY_DATA_ROOT_NAME"] ?? "Canopy"
        return FileManager.default.fileExists(atPath: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support").appendingPathComponent(name).appendingPathComponent("Codex/home/.codex/auth.json").path)
    }

    func disconnect(_ plan: ModelAccountCheck) async throws {
        proof = nil
        guard !plan.disconnectedItems.isEmpty else { return }
        _ = try await Task.detached { try DataRemovalService.removePlanFolder(plan, items: plan.disconnectedItems) }.value
    }

    func signOut(_ plan: ModelAccountCheck) async throws -> String? {
        proof = nil
        let report = try? await PlannerProviderUtility.run(.logout, routeID: plan.rawValue, repoRoot: root)
        // Without the tool's own answer a shared sign-in is still in the keychain, so never say it ended.
        // The others live only in Canopy's folder, so removing that ends them either way.
        guard report?.code == "signed_out" || !plan.sharesSignIn else {
            throw PlanProblem(message: plan.signOutFailure(code: report?.code, problem: report?.problem))
        }
        let removed = try await Task.detached { try DataRemovalService.removePlanFolder(plan) }.value
        return plan.signOutMessage(code: report?.code, problem: report?.problem, removed: removed)
    }
}

/// Used when the helper files are missing from the app.
struct MissingModelChecks: ModelChecking {
    func look(askAbout plan: ModelAccountCheck?, saved: PlannerModelSelection?) async throws -> ModelFindings {
        throw ModelConnectionError.helperUnavailable
    }
    func reply(from model: PlannerModelSelection, localOnly: Bool, remainingUSD: Double) async throws -> Double {
        throw ModelConnectionError.helperUnavailable
    }
    func signIn(_ plan: ModelAccountCheck, withCode: Bool, progress: @escaping PlanSignIn.Progress) async throws { throw ModelConnectionError.helperUnavailable }
    func disconnect(_ plan: ModelAccountCheck) async throws { throw ModelConnectionError.helperUnavailable }
    func signOut(_ plan: ModelAccountCheck) async throws -> String? { throw ModelConnectionError.helperUnavailable }
}
