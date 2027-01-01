import AppKit
import CanopyBrainClient
import CanopyEngine
import CanopySpeech
import Combine
import SwiftUI
import Speech

/// Connects the Settings screen to the real app. The screen never keeps a value of its
/// own: every change is written first, and then the saved value is read back and shown.
@MainActor
final class SettingsHost: ObservableObject {
    enum Sheet: String, Identifiable {
        case notes, about, tools, report
        var id: String { rawValue }
    }

    /// Windows and app-wide actions that belong to the app delegate.
    struct Actions {
        var showPip: (Bool) -> Void = { _ in }
        var introduction: () -> Void = {}
        var history: () -> Void = {}
        var historyChanged: () -> Void = {}
        var activity: () -> Void = {}
        var reopen: () -> Void = {}
        var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    }

    @Published private(set) var content: SettingsContent
    @Published var sheet: Sheet?
    var actions = Actions()

    let session: LiveSessionController
    let shortcut: AssistantShortcutController?
    let connections: ModelConnections
    let permissions: PermissionWatcher
    let removal: DataRemovalService
    private let choices: AppChoices
    private let login: OpenAtLoginService
    private let updates: UpdateCheckService
    private let defaults: UserDefaults
    private let hasActivity: () -> Bool
    private var notice: String?
    private var changes: Set<AnyCancellable> = []

    init(session: LiveSessionController, shortcut: AssistantShortcutController?, connections: ModelConnections,
         permissions: PermissionWatcher, choices: AppChoices, login: OpenAtLoginService, updates: UpdateCheckService,
         removal: DataRemovalService, hasActivity: @escaping () -> Bool) {
        self.session = session
        self.shortcut = shortcut
        self.connections = connections
        self.permissions = permissions
        self.choices = choices
        self.login = login
        self.updates = updates
        self.removal = removal
        self.hasActivity = hasActivity
        defaults = session.defaults
        content = SettingsContent(version: SettingsContent.bundleVersion(), shortcuts: [], shortcut: nil,
                                  language: .india, whisperSize: "", keyCompanies: [])
        var sources = [session.objectWillChange.eraseToAnyPublisher(), session.voiceChoice.objectWillChange.eraseToAnyPublisher(),
                       session.appNotes.objectWillChange.eraseToAnyPublisher(),
                       session.claudeExternalAgent.objectWillChange.eraseToAnyPublisher(),
                       session.pairedObservationConsent.objectWillChange.eraseToAnyPublisher(),
                       connections.objectWillChange.eraseToAnyPublisher(), permissions.objectWillChange.eraseToAnyPublisher(),
                       choices.objectWillChange.eraseToAnyPublisher(), login.objectWillChange.eraseToAnyPublisher(),
                       updates.objectWillChange.eraseToAnyPublisher()]
        if let shortcut { sources.append(shortcut.objectWillChange.eraseToAnyPublisher()) }
        for source in sources {
            source.sink { [weak self] _ in Task { @MainActor in self?.refresh() } }.store(in: &changes)
        }
        refresh()
    }

    /// The window opened, or came back.
    func open() {
        permissions.refresh()
        login.refresh()
        session.voiceChoice.refreshMicrophones()
        content.hasActivity = hasActivity()
        // An account-free scan reports unchecked plans during activation and can erase the verified reply.
        if !connections.isChecking && !hasVerifiedPlanAwaitingActivation { connections.look() }
        Task { await session.voiceChoice.inspect() }
        refresh()
    }

    private var hasVerifiedPlanAwaitingActivation: Bool {
        let saved = session.preferences.value
        guard saved.step == .firstTask, let model = session.preferredPlannerModel,
              saved.setupCheckedModel == model.providerSpec,
              let plan = ModelAccountCheck(rawValue: model.routeID),
              connections.entry(plan.rawValue)?.row.state == .working else { return false }
        return connections.hasSetupModel(model)
    }

    func refreshSystemAccess() {
        permissions.refresh()
        login.refresh()
        refresh()
    }

    var binding: Binding<SettingsContent> {
        Binding(get: { self.content }, set: { self.apply($0) })
    }

    // MARK: Reading

    private var restarting = false

    private var helperIdle: Bool {
        session.canApplySetup && session.voiceHandoff == nil && !session.reviewedVoice.isActive && session.pausedTask == nil
            && session.pendingApproval == nil && session.lesson == nil && session.lessonResume == nil
            && !session.backgroundSchedule.running && session.pipWatch.phase == .closed
            && !session.micEnabled && !session.taskStarted && !session.voiceChoice.busy
            && session.voiceHandoff == nil
    }

    private var escapeReadiness: EscapeReadiness {
        .resolve(
            active: session.isRunning || session.liveEnabled || session.isLiveStreaming || session.taskStarted
                || session.connection != nil || session.connectionAttempt != nil,
            inputAllowed: permissions.snapshot.inputMonitoring, accessibilityAllowed: permissions.snapshot.accessibility,
            tapHealthy: session.takeoverDetector?.isMonitoring == true, appKitInstalled: session.inputDriver.escapeMonitorsInstalled
        )
    }

    // Monitor health and connection attempts can change without publishing a new permission snapshot.
    func watchAccess() async {
        while !Task.isCancelled {
            permissions.refresh()
            if content.escapeReadiness != escapeReadiness || content.canRestartHelper != (!restarting && helperIdle) {
                refresh()
            }
            try? await Task.sleep(for: PermissionWatcher.interval)
        }
    }

    private var canChangeAppHints: Bool {
        !session.isRunning && !session.liveEnabled && !session.nativeActionPending && !session.conversations.isPrivate
    }

    func refresh() {
        let saved = session.preferences.value, voice = session.voiceChoice
        var next = content
        next.notice = notice
        next.permissions = Dictionary(uniqueKeysWithValues: [CanopyPermission.accessibility, .screenRecording, .microphone, .inputMonitoring].map {
            ($0, Self.access(permissions.state($0), $0))
        })
        next.login = login.status.isOn
        next.loginRequiresApproval = login.status == .requiresApproval
        next.loginNote = login.errorMessage ?? (login.status == .requiresApproval || login.status == .unavailable ? login.status.summary : nil)
        next.showPip = choices.showPip
        next.listenOnOpen = choices.listenOnOpen
        next.saveHistory = choices.saveHistory
        next.taskRunning = session.isRunning
        next.canRestartHelper = !restarting && helperIdle
        next.escapeReadiness = escapeReadiness
        next.claudeSDKSelected = session.claudeSDKSelected
        next.canSelectClaudeSDK = session.canSelectClaudeSDK
        next.shortcuts = AssistantShortcut.allCases.map(\.title)
        next.shortcut = shortcut?.preferred.title
        next.shortcutNote = shortcut.flatMap { $0.preferred != .disabled && $0.active != $0.preferred ? $0.status : nil }
        next.holdToTalk = shortcut?.holdEnabled ?? false
        next.pointer = saved.driveConsent
        next.showAgentCursor = saved.agentCursorVisible
        next.speed = SettingsContent.Speed(storedValue: saved.cursorSpeed) ?? .standard
        next.steady = PointerTolerance(storedValue: defaults.object(forKey: PointerTolerance.defaultsKey)) == .assistive
        next.language = SettingsContent.Language(voice.selection.language)
        next.speech = switch voice.selection.provider { case .typing: .off; case .apple: .apple; case .whisper: .whisper }
        next.appleAvailable = voice.selection.language.onDevice
        next.speechAccess = nil
        if next.speech == .apple {
            next.speechAccess = switch SFSpeechRecognizer.authorizationStatus() {
            case .authorized: "Allowed for Apple Speech drafts."
            case .notDetermined: "Choose Record to request access for Apple Speech drafts."
            case .restricted: "Restricted on this Mac. You can type instead."
            default: "Access is off. Allow Speech Recognition in System Settings or keep typing."
            }
        }
        next.whisperCopies = voice.installed
        next.activeWhisper = voice.liveRoute() == nil ? nil : voice.selection.model
        next.permittedWhisper = Set(WhisperModel.allCases.filter { voice.permitted(.whisper, model: $0) })
        next.whisperSize = ByteCountFormatter.string(fromByteCount: WhisperModel.base.byteCount, countStyle: .file)
        next.needsVoicePlanner = session.needsVoicePlanner
        next.whisperBusy = voice.busy
        next.canDownloadWhisper = voice.helper != nil
        next.voiceNote = voice.helper == nil ? VoiceStartIssue.helper.message : voice.status.isEmpty ? nil : voice.status
        if voice.showsMicrophoneChoice {
            next.microphones = voice.availableMicrophones.map {
                SettingsContent.MicrophoneOption(id: $0.id, name: $0.name)
            }
            if let uid = voice.selectedMicrophoneUID,
               !next.microphones.contains(where: { $0.id == uid }) {
                next.microphones.append(
                    SettingsContent.MicrophoneOption(
                        id: uid,
                        name: "\(voice.selectedMicrophoneName ?? "Saved microphone") (Unavailable)"
                    )
                )
            }
            next.microphone = voice.selectedMicrophoneUID
            next.microphoneNote = voice.microphoneStatusMessage.isEmpty ? nil : voice.microphoneStatusMessage
        } else {
            next.microphones = []
            next.microphone = nil
            next.microphoneNote = nil
        }
        next.externalTools = session.claudeExternalAgent.optInEnabled
        next.pairedAgents = session.pairedObservationConsent.agents.map {
            SettingsContent.PairedAgentRow(id: $0.id, label: $0.label, allowed: $0.allowed)
        }
        next.pairedObservationBlock = if session.preferences.unreadable {
            "Canopy couldn’t read your settings, so observation is paused."
        } else if session.conversations.isPrivate || session.progressPrivate {
            "Private tasks aren’t saved in History, so observation is paused."
        } else if session.plannerLocalOnly {
            "Keep everything on this Mac is on, so observation is paused."
        } else {
            nil
        }
        next.windowSharingStatus = session.windowSharingStatus
        next.learnAppHints = session.appExperience.hints.enabled
        next.canChangeAppHints = canChangeAppHints
        next.hasAppHints = !session.appExperience.hints.entries.isEmpty
        next.notes = session.appNotes.library.map { [$0.name] } ?? []
        next.automaticUpdates = updates.automaticUpdates
        next.canInstallUpdates = updates.canInstall
        next.installNotice = updates.installNotice
        next.checkingUpdate = updates.state == .checking
        next.updateReady = updates.freshRelease != nil
        next.updateNote = Self.words(updates.state)
        if session.plannerLocalOnly {
            next.updateNote = "Updates are paused while everything stays on this Mac."
        } else if case .updateAvailable = updates.state, !next.updateReady {
            next.updateNote = "The last update check has expired. Check again for the latest version."
        } else if let release = updates.releaseForQuit {
            next.updateNote = "Canopy will try to install \(release.version.displayString) when you quit."
        } else if updates.automaticUpdates {
            if let release = updates.freshRelease, !release.hasInstallerAssets {
                next.updateNote = "Version \(release.version.displayString) has no automatic download for this Mac."
            } else if updates.state == .idle {
                next.updateNote = "Automatic updates are on."
            }
        }
        readModels(into: &next, saved: saved)
        next.readSharing(session.sharingChoices, planners: session.sharingPlannerCompanies, checker: session.checkerCompany)
        next.liveViewOffered = session.liveViewOffered
        next.liveView = session.liveViewChosen
        next.localPlannerOffered = session.localPlannerOffered
        next.localPlanner = session.localPlannerChosen
        content = next
    }

    private func readModels(into next: inout SettingsContent, saved: Preferences.Record) {
        next.localOnly = session.plannerLocalOnly
        next.limit = saved.maxSpendUSD
        next.discovery = switch connections.search {
        case .looking: .looking
        case .failed: .failed
        case .found: .results(connections.entries.filter {
            $0.kind != .key || $0.row.state != .found
        }.map(\.row))
        }
        next.plans = Set(connections.entries.filter { $0.kind == .plan }.map(\.id)).union(ModelIdentity.plans.keys)
        next.codexMessage = connections.codexMessage
        next.keptSignIns = connections.keptSignIns
        next.signIns = connections.signInStages
        next.clients = connections.clients.states
        next.signInProblems = connections.signInProblems
        next.signedInPlans = Set(connections.entries.filter(\.signedIn).map(\.id))
        next.toolsUnverified = Set(connections.entries.filter(\.toolsUnverified).map(\.id))
        next.modelNotes = Dictionary(uniqueKeysWithValues: connections.entries.compactMap { entry in entry.note.map { (entry.id, $0) } })
        next.creditNotices = Dictionary(uniqueKeysWithValues: connections.entries.compactMap { entry in entry.charge.map { (entry.id, $0) } })
        next.eligible = Set(connections.entries.filter(\.canUse).map(\.id))
        next.connected = next.eligible
        next.savedKeys = connections.savedKeys
        // OpenRouter models can't be checked yet, so a new key would do nothing. A saved one can be removed.
        next.keyCompanies = KeySheet.companies + (connections.savedKeys.contains("OpenRouter") ? ["OpenRouter"] : [])
        next.droppedBackup = connections.droppedBackup
        next.retired = saved.retiredModel.map(RunReceipt.friendlyModelName)
        next.online = session.onlineConfirmation
        next.chooseAgain = session.preferences.effective.needsRouteSelection == true
        let main = session.preferredPlannerModel
            ?? saved.providerChain.split(separator: ",").first.flatMap { PlannerModelSelection(providerSpec: String($0)) }
        next.onlinePaused = next.online != nil && main.map(ModelIdentity.isLocal) != true
        next.active = main.map { model in
            let id = Self.row(model)
            let who = ModelIdentity(model)
            if let hosted = saved.approvedHostedModel, hosted.selection == model {
                return connections.entry(id)?.row ?? hosted.row(.keySaved)
            }
            return connections.entry(id)?.row ?? ModelRow(id: id, name: who.name, company: who.isKnown ? who.company : "its server", state: .keySaved)
        }
        next.alternative = session.plannerFallback.map { model in
            let who = ModelIdentity(model)
            return SavedModel(id: Self.row(model), name: who.name,
                              recipient: ModelIdentity.isLocal(model) ? .onThisMac : who.company.map { .company($0) } ?? .unknown)
        }
        next.agreements = Set([main, session.plannerFallback].compactMap { $0 }.filter(ModelIdentity.isPlan)
            .compactMap { ModelIdentity($0).company }).sorted()
        // The panel's picker can choose a plan too, so hide stale ending messages once it is in use again.
        let inUse = connections.hidesMessageWhenInUse
            && (connections.messagePlan.map { next.agreements.contains($0.recipient) } ?? false)
        next.planMessage = inUse ? nil : connections.planMessage
        next.endingPlans = connections.endingCompanies
        next.unfinishedDisconnects = Set(connections.unfinished.filter { $0.value.contains(.disconnect) }.keys)
        next.unfinishedPlans = Set(connections.unfinished.keys)
    }

    /// Plans have one row. Other models have one row each.
    private static func row(_ model: PlannerModelSelection) -> String {
        ModelIdentity.isPlan(model) ? ModelAccountCheck.canonicalRoute(model.routeID) : model.providerSpec
    }

    private static func access(_ state: OnboardingPermission, _ permission: CanopyPermission) -> SettingsContent.Access {
        switch state {
        case .missing: .missing
        case .waiting: .waiting(permission.allowStep)
        case .allowed: .allowed
        case .chosenAppsOnly: .limited
        case .needsReopen: .reopen
        case .olderCopy: .lost
        case .denied: .denied
        case .revoked: .revoked
        }
    }

    static func words(_ state: UpdateCheckState) -> String {
        switch state {
        case .idle: "Asks GitHub only when you press the button."
        case .checking: "Checking…"
        case .upToDate: "You have the newest version."
        case .updateAvailable(_, let release, _): "Version \(release.version.displayString) is ready to download."
        case .noReleasesYet: "No version has been published yet."
        case .failed(let reason): reason
        }
    }

    // MARK: Writing

    /// Writes only what the user changed, then shows what was really saved.
    func apply(_ next: SettingsContent) {
        let old = content
        notice = nil
        if let failure = next.saveSharing(changedFrom: old, session: session) { notice = failure }
        if next.liveView != old.liveView, !next.liveView || old.liveViewOffered, !session.setLiveView(next.liveView) {
            notice = next.liveView ? "Canopy couldn’t save this. Live view stays off."
                : "Canopy couldn’t save this. Live view is off until you quit. Try again before restarting."
        }
        if next.localPlanner != old.localPlanner, !session.setLocalPlanner(next.localPlanner) {
            notice = next.localPlanner ? "Canopy couldn’t turn on local planning. Check your models and finish any active task."
                : "Local planning is off until you quit. Canopy couldn’t save this. Try again before restarting."
        }
        if next.automaticUpdates != old.automaticUpdates {
            updates.setAutomaticUpdates(next.automaticUpdates)
            if next.automaticUpdates { Task { await updates.checkAutomaticallyIfDue() } }
        }
        if next.learnAppHints != old.learnAppHints && canChangeAppHints {
            session.appExperience.hints.enabled = next.learnAppHints
        }
        if next.login != old.login { login.setEnabled(next.login) }
        if next.showPip != old.showPip {
            choices.setShowPip(next.showPip)
            actions.showPip(next.showPip)
        }
        if next.saveHistory != old.saveHistory, !choices.setSaveHistory(next.saveHistory) {
            notice = "A task is running. Change this when it has finished."
        }
        if next.shortcut != old.shortcut, let picked = AssistantShortcut.allCases.first(where: { $0.title == next.shortcut }) {
            shortcut?.select(picked)
        }
        if next.holdToTalk != old.holdToTalk { shortcut?.setHoldEnabled(next.holdToTalk) }
        if next.pointer != old.pointer { save { $0.driveConsent = next.pointer; $0.pointerAnswered = true } }
        if next.showAgentCursor != old.showAgentCursor {
            save { $0.showAgentCursor = next.showAgentCursor }
            session.setAgentCursorVisible(session.preferences.effective.agentCursorVisible)
        }
        if next.speed != old.speed {
            save { $0.cursorSpeed = next.speed.rawValue }
            let pace = session.preferences.effective.actionPace
            session.executor?.actionPace = pace
            session.applyAgentCursorPace(pace)
        }
        if next.limit != old.limit, next.limit.isFinite, (0.25...50).contains(next.limit) {
            save { $0.maxSpendUSD = next.limit }
            if !session.isRunning { session.maxUSD = session.preferences.value.maxSpendUSD }
        }
        if next.steady != old.steady {
            defaults.set((next.steady ? PointerTolerance.assistive : .standard).rawValue, forKey: PointerTolerance.defaultsKey)
        }
        if next.speech != old.speech || next.language != old.language { applyVoice(next) }
        if next.listenOnOpen != old.listenOnOpen {
            if next.listenOnOpen { permissions.refresh() }
            if !next.listenOnOpen || (permissions.state(.microphone).isAllowed && session.voiceChoice.liveRoute() != nil) {
                choices.setListenOnOpen(next.listenOnOpen)
                if !next.listenOnOpen { session.cancelPendingLaunchListening() }
            } else {
                notice = "Allow microphone access and verify a Whisper model before enabling listening on open."
            }
        }
        if next.microphone != old.microphone, session.voiceChoice.showsMicrophoneChoice {
            session.voiceChoice.selectMicrophone(next.microphone)
        }
        if next.externalTools != old.externalTools {
            session.claudeExternalAgent.setOptIn(next.externalTools, liveSession: session)
        }
        if next.droppedBackup == nil, old.droppedBackup != nil { connections.droppedBackup = nil }
        refresh()
    }

    private func save(_ change: (inout Preferences.Record) -> Void) {
        if !session.preferences.update(change) { notice = "Canopy couldn’t save this. Nothing was changed. Try again." }
    }

    private func applyVoice(_ next: SettingsContent) {
        let voice = session.voiceChoice, language = next.language.voice
        switch next.speech {
        case .off: voice.choose(.typing, language: language)
        case .apple: voice.choose(.apple, language: language)
        case .whisper:
            if voice.selection.provider == .whisper || voice.lease != nil {
                voice.choose(.whisper, language: language)
            } else if let model = WhisperModel.allCases.first(where: voice.installed.contains) {
                voice.prepare(model, download: false)
            }
        }
    }

    // MARK: Requests

    func send(_ request: SettingsRequest) {
        notice = nil
        defer { refresh() }
        switch request {
        case .openLoginItems: login.openSystemSettings()
        case .recheckAccess:
            permissions.refresh()
            login.refresh()
        case .openSpeechPermission:
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition") {
                actions.openURL(url)
            }
        case .allow(let permission): Task { await permissions.ask(permission) }
        case .openPermission(let permission): actions.openURL(permission.systemSettingsURL)
        case .revokeScreenPermission:
            actions.openURL(CanopyPermission.screenRecording.systemSettingsURL)
            notice = "Review or turn off Screen Recording for Canopy in System Settings."
        case .reopen: actions.reopen()
        case .introduction: actions.introduction()
        case .licences, .openHelp: sheet = .about
        case .source: actions.openURL(UpdateCheckService.repositoryWebURL)
        case .checkUpdates: Task { await updates.checkForUpdates() }
        case .openRelease: updates.openReleasePage()
        case .dismissInstallNotice: updates.dismissInstallNotice()
        case .history: actions.history()
        case .forgetAppHints:
            if canChangeAppHints { session.appExperience.hints.clear() }
        case .addNote, .editNote:
            if session.conversations.isPrivate { notice = "Notes aren’t available while tasks are not being saved." } else { sheet = .notes }
        case .clearHistory: delete(.history)
        case .clearNotes: delete(.notes)
        case .clearKeys: delete(.keys)
        case .removeKey(let company):
            if !connections.removeKey(for: company) { notice = "macOS couldn’t remove this key. Try again." }
        case .removePlan(let company): connections.disconnect(company)
        case .signOut(let plan): connections.signOut(plan)
        case .claudeSDK(let enabled):
            session.selectClaudeSDK(enabled)
        case .stopPlan:
            if let company = session.preferredPlannerModel.flatMap({ ModelIdentity($0).company }) { connections.disconnect(company) }
        case .chooseAnotherModel: connections.chooseAnotherModel()
        case .refresh: connections.look()
        case .check(let row):
            if ModelAccountCheck(rawValue: row.id) != nil { connections.connect(row.id) }
            else if connections.canRetry(row.id) { connections.retry(row.id) }
            else { connections.look() }
        case .signIn(let row): connections.connect(row.id)
        case .client(let app, let action): connections.sendToClient(app, action) { actions.openURL($0) }
        case .cancelSignIn(let row): connections.cancelSignIn(row.id)
        case .openSignInPage(let row): if let page = connections.signInPage(row.id) { actions.openURL(page) }
        case .useSignInCode(let row): connections.useCode(row.id)
        case .help(let row):
            connections.willGetTool()
            actions.openURL(ModelHelp.page(for: row.id))
        case .getOllama:
            connections.willGetTool()
            actions.openURL(ModelHelp.ollama)
        case .use(let row, _, _):
            if connections.requiresClaudeSDKDisconnect(row.id) { notice = LiveSessionController.claudeSDKDisconnectMessage }
            else { connections.use(row.id, agreed: true) }
        case .alternative(nil):
            connections.cancelBackupCheck()
            if !session.saveBackupModel(nil) { notice = "Canopy couldn’t save this. Nothing was changed. Try again." }
            session.applyModelChangeWhenIdle()
        case .alternative(let row?):
            guard !connections.requiresClaudeSDKDisconnect(row.id, as: .backup) else {
                notice = LiveSessionController.claudeSDKDisconnectMessage
                return
            }
            connections.droppedBackup = nil
            connections.use(row.id, agreed: true, as: .backup)
        case .localOnly(let on):
            // Going back online with saved online models needs the sheet that names every company.
            guard on || !session.needsOnlineConfirmation else {
                notice = "Canopy can’t tell which company your saved model uses. Choose another model on the Model page."
                return
            }
            if on { connections.cancelOnlineChecks(); updates.invalidateCheck() }
            save { $0.localOnly = on }
        case .goOnline(let shown):
            if !session.confirmOnline(shown) { notice = "Your models changed, so nothing was turned on. Try again." }
            session.applyModelChangeWhenIdle()
        case let .prepareWhisper(model, download):
            session.voiceChoice.prepare(model, download: download)
        case .importWhisperBase:
            guard content.canImportWhisperBase else { return }
            let panel = NSOpenPanel()
            panel.title = "Import Whisper Base"
            panel.message = "Choose ggml-base.bin. Canopy will verify and test a copy before using it."
            panel.prompt = "Import and use"
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            panel.resolvesAliases = false
            let selection = session.voiceChoice.selection.id
            panel.begin { [weak self] result in
                guard let self, result == .OK, let source = panel.url,
                      session.voiceChoice.selection.id == selection, content.canImportWhisperBase else { return }
                session.voiceChoice.prepare(.base, download: false, importing: source)
            }
        case .cancelWhisper: session.voiceChoice.cancel()
        case .configureTools: sheet = .tools
        case .setObservation(let id, let allowed):
            if allowed && content.pairedObservationBlock != nil {
                notice = content.pairedObservationBlock
            } else if !session.setPairedObservationAllowed(allowed, for: id) {
                notice = "Revoke the other paired agent before allowing this one."
            }
        case .revokeObservation(let id):
            session.setPairedObservationAllowed(false, for: id)
        case .previewReport: sheet = .report
        case .activity: actions.activity()
        case .restart:
            guard !restarting, helperIdle else {
                notice = "Restart is available when Canopy is idle."
                return
            }
            restarting = true
            Task {
                defer { restarting = false; refresh() }
                guard helperIdle else {
                    notice = "Canopy became busy. The helper was left running."
                    return
                }
                await session.restartHelper()
                notice = "Canopy’s helper starts again with your next task."
            }
        }
    }

    /// The screen asked first. A task that is running keeps its record.
    private func delete(_ category: RemovalCategory) {
        guard !session.isRunning, !session.nativeActionPending else {
            notice = "A task is running, so nothing was deleted. Stop the task first."
            return
        }
        // The store must be able to refresh its snapshot after the file is removed.
        if category == .notes && (session.liveEnabled || session.reviewedVoice.isActive || session.pausedTask != nil) {
            notice = "End the task, listening and sharing before deleting memory. Nothing was deleted."
            return
        }
        if category == .history && !session.conversations.canChangeSelection() {
            notice = "Stop voice input or screen sharing before deleting history. Nothing was deleted."
            return
        }
        removal.requestDeletion(of: category)
        do {
            notice = try removal.confirmPendingDeletion().message
            switch category {
            case .history: break
            case .notes:
                session.appNotes.reload()
                session.appExperience.hints.clear()
                if let preview = session.memoryMutationPreview {
                    session.memoryMutationPreview = nil
                    session.clearLocalMemoryReply(matching: preview.message)
                }
                notice = "Cleared app notes and hints. Task history and API keys were kept."
            case .keys: connections.keysWereDeleted()
            }
        } catch { notice = error.localizedDescription }
        if category == .history {
            // Recovery copies can fail after live deletion. The store checks
            // that the file is actually gone before discarding its snapshot.
            session.conversations.savedHistoryWasDeleted()
            actions.historyChanged()
        }
        content.hasActivity = hasActivity()
    }

    /// A second, separate answer for steps that may have changed something.
    func deleteUnresolved() {
        do { notice = try removal.confirmPendingUnresolvedHistoryDeletion().message } catch { notice = error.localizedDescription }
        actions.historyChanged()
        content.hasActivity = hasActivity()
        refresh()
    }
}

extension SettingsContent.Language {
    init(_ language: VoiceLanguage) {
        self = switch language {
        case .english: .india
        case .usEnglish: .us
        case .hindi: .hindi
        case .hinglish: .hinglish
        }
    }

    var voice: VoiceLanguage {
        switch self {
        case .india: .english
        case .us: .usEnglish
        case .hindi: .hindi
        case .hinglish: .hinglish
        }
    }
}

struct SettingsHostView: View {
    @ObservedObject var host: SettingsHost
    @ObservedObject private var session: LiveSessionController
    @ObservedObject var preferences: Preferences
    @ObservedObject var removal: DataRemovalService
    let startFresh: () -> Bool

    init(host: SettingsHost, startFresh: @escaping () -> Bool) {
        self.host = host
        session = host.session
        preferences = host.session.preferences
        removal = host.removal
        self.startFresh = startFresh
    }

    var body: some View {
        if preferences.unreadable {
            UnreadableSettings(startFresh: startFresh)
        } else {
            SettingsScreen(content: host.binding, requestedPage: $session.requestedSettingsPage,
                           send: host.send, saveKey: host.connections.testAndUse)
                .environment(\.modelManagement, ModelManagement(connections: host.connections))
                .sheet(item: $host.sheet) { sheet in
                    switch sheet {
                    case .notes: AppNotesSettings(notes: host.session.appNotes, conversations: host.session.conversations)
                    case .about: AboutSheet(content: .current())
                    case .tools: ClaudeExternalAgentView(liveSession: host.session, controller: host.session.claudeExternalAgent, draftGoal: "")
                    case .report: CanopyDiagnosticsView(liveSession: host.session, shortcut: host.shortcut)
                    }
                }
                .confirmationDialog(removal.pendingUnresolvedHistoryConfirmation?.title ?? "",
                                    isPresented: Binding(get: { removal.pendingUnresolvedHistoryConfirmation != nil },
                                                         set: { if !$0 { removal.cancelPendingUnresolvedHistoryDeletion() } }),
                                    titleVisibility: .visible, presenting: removal.pendingUnresolvedHistoryConfirmation) { item in
                    Button(item.confirmButtonTitle, role: .destructive) { host.deleteUnresolved() }
                    Button(item.cancelButtonTitle, role: .cancel) {}
                } message: { Text($0.message) }
                .task { await host.watchAccess() }
                .onAppear { host.open() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    host.refreshSystemAccess()
                    host.connections.userReturned()
                }
        }
    }
}

struct UnreadableSettings: View {
    @KitState private var confirmingReset = false
    @KitState private var resetFailed = false
    private let resetFailure = "Canopy couldn’t confirm that fresh settings were saved. Try again or quit."
    let startFresh: () -> Bool

    var body: some View {
        VStack(spacing: Theme.Space.l) {
            Pip(.blocked, width: 84)
            MessageCard(message: "Canopy couldn’t read your saved settings. Your choices were not changed.", tone: .caution) {
                Button("Start with fresh settings…") { confirmingReset = true }.buttonStyle(.canopySecondary)
                    .confirmationDialog("Replace unreadable settings?", isPresented: $confirmingReset, titleVisibility: .visible) {
                        Button("Replace settings", role: .destructive) {
                            resetFailed = !startFresh()
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This replaces your saved preferences with defaults. It does not clear task history or API keys.")
                    }
                Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.canopyQuiet)
            }
            if resetFailed {
                MessageCard(message: resetFailure, tone: .caution)
            }
        }
        .announces(resetFailed ? resetFailure : nil)
        .padding(Theme.Space.xxl)
        .frame(width: Theme.Size.settings.width, height: Theme.Size.settings.height)
        .background(.canopyCanvas)
    }
}

/// Version, help, licences and links. Only facts from this copy of the app.
struct AboutSheet: View {
    let content: AboutAndHelpContent
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.Space.m) {
                Pip(.idle, width: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(content.appName).font(.canopyTitle).accessibilityAddTraits(.isHeader)
                    Text("Version \(content.versionDisplay)").foregroundStyle(.canopyTextSecondary)
                }
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(.canopyPrimary).keyboardShortcut(.defaultAction)
            }
            .padding(Theme.Space.xl)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    CardSection("Help") {
                        ForEach(content.helpTopics) { topic in
                            if topic.id != content.helpTopics.first?.id { RowDivider() }
                            words(topic.title, ([topic.summary] + topic.details).joined(separator: "\n"))
                        }
                    }
                    CardSection("Links") {
                        ForEach(content.helpLinks) { link in
                            if link.id != content.helpLinks.first?.id { RowDivider() }
                            SettingRow(link.title) { Link("Open", destination: link.url).accessibilityLabel("Open \(link.title)") }
                        }
                    }
                    CardSection("Licences") {
                        words("Canopy", content.canopyLicenseNotice)
                        RowDivider()
                        words("Fonts", content.fontsSummary)
                        ForEach(content.thirdPartyNotices) { notice in
                            RowDivider()
                            DisclosureGroup("\(notice.name) · \(notice.licenseName)") {
                                Text(notice.noticeText).font(.canopyCallout).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                            }
                            .padding(.horizontal, 14).padding(.vertical, 10)
                        }
                    }
                }
                .padding([.horizontal, .bottom], Theme.Space.xl)
            }
        }
        .foregroundStyle(.canopyText)
        .tint(.canopyAccent)
        .frame(width: 560, height: 500)
        .background(.canopyCanvas)
    }

    private func words(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.canopyHeadline)
            Text(text).foregroundStyle(.canopyTextSecondary).textSelection(.enabled)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
}

extension SettingsContent {
    mutating func readSharing(_ choices: SharingChoices, planners: [String] = [], checker: SharingCompany? = nil) {
        plannerCompanies = planners
        self.checker = checker?.name
        shareNotes = Set(SharingCompany.allCases.filter { choices.allows(.notes, $0) }.map(\.name))
        sharingSwitches = true
        shareText = Set(SharingCompany.allCases.filter { choices.allows(.text, $0) }.map(\.name))
        sharePictures = Set(SharingCompany.allCases.filter { choices.allows(.pictures, $0) }.map(\.name))
    }

    @MainActor
    func saveSharing(changedFrom old: Self, session: LiveSessionController) -> String? {
        var failure: String?
        for company in old.recipients + old.savedOnly where SharingCompany(name: company) != nil {
            for (kind, before, after) in [(SharingKind.text, old.shareText, shareText),
                                          (SharingKind.pictures, old.sharePictures, sharePictures),
                                          (SharingKind.notes, old.shareNotes, shareNotes)] {
                let enabled = after.contains(company)
                guard enabled != before.contains(company) else { continue }
                if enabled {
                    guard kind != .notes, old.plannerRecipients.contains(company)
                        || (kind == .text && old.recipients.contains(company)) else { continue }
                }
                if !session.setSharing(kind, company: company, enabled: enabled) {
                    failure = enabled
                        ? "Canopy couldn’t save this choice for \(company). It stays off."
                        : "Canopy couldn’t save this choice for \(company). It’s off until you quit. Try again before restarting."
                }
            }
        }
        return failure
    }
}
