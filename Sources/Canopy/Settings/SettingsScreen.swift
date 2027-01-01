import CanopySpeech
import CanopyBrainClient
import SwiftUI

/// Inputs from the host. No settings store, permissions or network access in these views.
/// A model the user saved, kept whether or not the latest check found it.
struct SavedModel: Equatable {
    enum Recipient: Equatable { case onThisMac, company(String), unknown }
    var id: String
    var name: String
    var recipient: Recipient
}

enum EscapeReadiness: Equatable {
    case idle, monitoring, registered, unavailable

    static func resolve(active: Bool, inputAllowed: Bool, accessibilityAllowed: Bool,
                        tapHealthy: Bool, appKitInstalled: Bool) -> Self {
        if !active && (inputAllowed || accessibilityAllowed) { return .idle }
        if active && inputAllowed && tapHealthy { return .monitoring }
        // Registration alone does not demonstrate delivery of global keystrokes.
        if active && accessibilityAllowed && appKitInstalled { return .registered }
        return .unavailable
    }

    var detail: String {
        switch self {
        case .idle: "Keyboard access granted. Canopy checks Esc twice monitoring when a session starts."
        case .monitoring: "Keyboard monitor active. Press Esc twice to end work and listening."
        case .registered: "Keyboard monitor registered. Global Esc twice is unconfirmed. Use Stop and switch off the mic."
        case .unavailable: "Global Esc twice is unconfirmed. Use Stop and switch off the mic. Review Input Monitoring and Accessibility in Permissions."
        }
    }
}

struct SettingsContent {
    /// What takes control back from Canopy. Keep in step with `HumanTakeoverDetector`.
    /// When pointer movement takes over again: "Move the mouse or press a key to take over."
    static let takeoverText = "Click, scroll or type in the app Canopy is using. You can keep working in other apps. "
        + "When a step needs the app in front, any click, key or big pointer move takes over."
    enum Access: Equatable { case missing, waiting(String), allowed, limited, reopen, lost, denied, revoked }
    enum Discovery { case looking, failed, results([ModelRow]) }
    enum Speed: String, CaseIterable {
        case quick = "Quick", standard = "Standard", calm = "Calm"

        init?(storedValue: String?) {
            guard let preset = CursorSpeedPreset.parse(storedValue) else { return nil }
            switch preset {
            case .quick: self = .quick
            case .standard: self = .standard
            case .calm: self = .calm
            }
        }

        var preset: CursorSpeedPreset {
            switch self {
            case .quick: .quick
            case .standard: .standard
            case .calm: .calm
            }
        }

        var summary: String { preset.summary }
    }
    struct PairedAgentRow: Identifiable, Equatable {
        var id: UUID
        var label: String
        var allowed: Bool
    }
    enum Speech: Hashable { case off, apple, whisper }
    enum Language: String, CaseIterable {
        case india = "English (India)", us = "English (US)", hindi = "Hindi", hinglish = "Hinglish"
    }

    /// Shown as is. The host passes `SettingsContent.bundleVersion()`.
    var version: String
    var shortcuts: [String]
    var shortcut: String?
    var language: Language
    var whisperSize: String
    var keyCompanies: [String]
    var permissions: [CanopyPermission: Access] = [:]
    /// Only pointer tasks require it. The Permissions page always offers it.
    var needsInputMonitoring: Bool {
        guard pointer, let access = permissions[.inputMonitoring] else { return false }
        return access != .allowed
    }
    var login = false
    var loginRequiresApproval = false
    var showPip = true
    var listenOnOpen = false
    var saveHistory = true
    var taskRunning = false
    var canRestartHelper = false
    var escapeReadiness: EscapeReadiness = .unavailable
    var canChangeLaunchListening: Bool {
        listenOnOpen || (permissions[.microphone] == .allowed && activeWhisper != nil)
    }
    var claudeSDKSelected = false
    var canSelectClaudeSDK = false
    var pointer = false
    var showAgentCursor = true
    var speed = Speed.standard
    var steady = false
    var speech = Speech.off
    var appleAvailable = false
    var speechAccess: String?
    var whisperCopies: Set<WhisperModel> = []
    var whisperInstalled: Bool { !whisperCopies.isEmpty }
    var activeWhisper: WhisperModel?
    var permittedWhisper: Set<WhisperModel> = []

    var canImportWhisperBase: Bool {
        if case .prepareWhisper(.base, download: true)? = setupRequest(for: .base) { return true }
        return false
    }

    func setupRequest(for model: WhisperModel) -> SettingsRequest? {
        guard canDownloadWhisper, !whisperBusy, activeWhisper != model,
              permittedWhisper.contains(model) else { return nil }
        return .prepareWhisper(model, download: !whisperCopies.contains(model))
    }
    var holdToTalk = false
    struct MicrophoneOption: Identifiable, Equatable {
        let id: String
        let name: String
    }

    var microphones: [MicrophoneOption] = []
    /// Selected microphone CoreAudio UID, or nil for System default.
    var microphone: String?
    var microphoneNote: String?
    var externalTools = false
    var pairedAgents: [PairedAgentRow] = []
    var pairedObservationBlock: String?
    var hasActivity = false
    var windowSharingStatus = "Off"
    var learnAppHints = false
    var canChangeAppHints = false
    var hasAppHints = false
    var notes: [String] = []
    var discovery = Discovery.looking
    var active: ModelRow?
    var plans: Set<String> = [] // ModelRow IDs
    var agreements: [String] = [] // Companies
    /// How the last Disconnect or Sign out went.
    var planMessage: String?
    /// Companies whose Disconnect or Sign out is running, or failed and can be tried again.
    var endingPlans: Set<String> = []
    var unfinishedPlans: Set<String> = []
    var unfinishedDisconnects: Set<String> = []
    var creditNotices: [String: String] = [:]
    var savedKeys: Set<String> = []
    /// Exact models independently checked by the host, including upstream recipient checks.
    var eligible: Set<String> = []
    var connected: Set<String> = []
    /// The saved online or on-device backup. Filled from saved settings, never from discovery.
    var alternative: SavedModel?
    var limit = 2.0
    var localOnly = true
    var shareText: Set<String> = []
    var sharePictures: Set<String> = []
    var shareNotes: Set<String> = []
    /// Only offered for the user's own OpenAI API model with window pictures on.
    var liveViewOffered = false
    var liveView = false
    var localPlannerOffered = false
    var localPlanner = false
    var plannerCompanies: [String] = []
    var checker: String?
    var codexMessage: String?
    /// Companies whose sign-in Canopy still keeps, even if their tool can't be used now.
    var keptSignIns: Set<String> = []
    /// Where each plan's sign-in is, and why the last one did not finish, by ModelRow ID.
    var signIns: [String: SignInStage] = [:]
    /// The user's own Claude Code and Grok Build. Never a model.
    var clients: [ClientApp: ClientState] = [:]
    var signInProblems: [String: String] = [:]
    /// Plans whose company confirmed the account, even if they can't be used.
    var signedInPlans: Set<String> = []
    /// ModelRow IDs whose company tool Canopy cannot yet confirm has its own tools off.
    var toolsUnverified: Set<String> = []
    /// Why a row can't be used, in words, by ModelRow ID.
    var modelNotes: [String: String] = [:]
    /// The saved model its company has switched off.
    var retired: String?
    /// The saved model is online, but everything is kept on this Mac.
    var onlinePaused = false
    /// Every company the saved models would send to. Nothing goes online until the user agrees to all of them.
    var online: LiveSessionController.OnlineConfirmation?
    /// The saved models were changed outside Canopy's screens, so none is in use.
    var chooseAgain = false
    /// The online backup that was removed when the main model changed.
    var droppedBackup: String?
    /// What just happened, or why a change was not saved.
    var notice: String?
    var loginNote: String?
    var shortcutNote: String?
    var voiceNote: String?
    var needsVoicePlanner = false
    var whisperBusy = false
    var canDownloadWhisper = true
    var installNotice: String?
    var updateNote = ""
    var checkingUpdate = false
    var updateReady = false
    var automaticUpdates = false
    var canInstallUpdates = false
    /// Only show switches when the host has loaded the effective choices.
    var sharingSwitches = false

    /// The version people see: the app bundle's short version, from the Info.plist.
    static func bundleVersion(_ bundle: Bundle = .main) -> String {
        let short = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return short.flatMap { $0.isEmpty ? nil : "Version \($0)" } ?? "Version unknown"
    }

    @MainActor
    func sharingDisclosure(_ company: String) -> String {
        OnlineSharing.disclosure(company: company, text: shareText.contains(company),
                                 pictures: sharePictures.contains(company))
    }

    /// Connections to a server address never carry the extras, even when the company is a known one.
    func sendsBasicsOnly(to company: String) -> Bool {
        active?.company == company && active?.id.hasPrefix("compatible:") == true
    }

    var plannerRecipients: [String] {
        guard !localOnly else { return [] }
        var companies: [String] = []
        if let company = active?.company { companies.append(company) }
        if case .company(let company)? = alternative?.recipient, !companies.contains(company) { companies.append(company) }
        for name in plannerCompanies where !companies.contains(name) { companies.append(name) }
        return companies
    }

    var recipients: [String] {
        let planners = plannerRecipients
        guard !localOnly, let checker, !planners.contains(checker) else { return planners }
        return planners + [checker]
    }

    /// A disconnected company is not an active recipient. Keep its grants revocable.
    var savedOnly: [String] {
        shareText.union(sharePictures).union(shareNotes).subtracting(recipients).sorted()
    }

    /// What the backup picker shows as selected.
    var backupLabel: String {
        guard let saved = alternative else { return "Stop and tell me" }
        return alternatives.contains { $0.id == saved.id } ? saved.name : "\(saved.name) – can’t be checked right now"
    }

    /// A saved backup whose company is not known: it may receive tasks.
    var backupRecipientUnknown: Bool { !localOnly && alternative?.recipient == .unknown }

    var rows: [ModelRow] {
        guard case .results(let rows) = discovery else { return [] }
        return rows.filter { $0.state != .unsupported && !(plans.contains($0.id) && $0.company == "Anthropic") }
    }

    /// Companies whose plan Canopy uses, found signed in, or has not finished ending. Each can be signed out.
    var planCompanies: [String] {
        let signedIn = rows.filter { row in
            guard ModelAccountCheck(rawValue: row.id) != nil, !toolsUnverified.contains(row.id) else { return false }
            switch row.state {
            case .signedIn, .working, .blocked(.planUsedUp), .blocked(.chargesUnclear): return true
            default: return false
            }
        }.compactMap(\.company)
        let others = Set(signedIn).union(unfinishedPlans).union(keptSignIns).subtracting(agreements)
        return agreements + others.sorted()
    }

    /// What Canopy knows about a company's sign-in, without claiming that the plan works.
    func accountStatus(_ company: String) -> String? {
        guard let plan = ModelAccountCheck(company: company) else { return nil }
        if let row = rows.first(where: { $0.id == plan.rawValue }), !toolsUnverified.contains(row.id) {
            switch row.state {
            case .working: return "Signed in. \(row.name) answered."
            case .signedIn: return "Signed in"
            case .blocked where signedInPlans.contains(row.id): return "Signed in, but can’t be used now"
            default: break
            }
        }
        return keptSignIns.contains(company) ? "Canopy keeps a sign-in on this Mac" : nil
    }

    func canDisconnect(_ company: String) -> Bool {
        agreements.contains(company) || unfinishedDisconnects.contains(company)
    }

    var alternatives: [ModelRow] {
        guard let active else { return [] }
        return rows.filter {
            $0.id != active.id && eligible.contains($0.id) && connected.contains($0.id)
                && !toolsUnverified.contains($0.id)
                && ($0.company == nil || (!localOnly && active.company != nil && (!plans.contains(active.id) || plans.contains($0.id))))
                && ($0.state == .working || $0.state == .signedIn || $0.state == .keySaved || $0.state == .found)
        }
    }
}

enum SettingsRequest {
    case recheckAccess, openSpeechPermission, openLoginItems
    case allow(CanopyPermission), reopen, introduction, licences, source, history, clearHistory
    case forgetAppHints
    case addNote, editNote(String), clearNotes, clearKeys, removeKey(String), removePlan(String), signOut(ModelAccountCheck)
    case claudeSDK(Bool)
    case refresh, check(ModelRow), signIn(ModelRow), cancelSignIn(ModelRow), openSignInPage(ModelRow), useSignInCode(ModelRow), help(ModelRow), client(ClientApp, ClientAction), getOllama, stopPlan, chooseAnotherModel
    case use(ModelRow, shareText: Bool, creditNotice: String?), alternative(ModelRow?)
    case localOnly(Bool), goOnline(LiveSessionController.OnlineConfirmation), prepareWhisper(WhisperModel, download: Bool), importWhisperBase, cancelWhisper, configureTools, previewReport, activity, restart
    case setObservation(UUID, Bool), revokeObservation(UUID)
    case openPermission(CanopyPermission), revokeScreenPermission, openHelp, checkUpdates, openRelease, dismissInstallNotice
}

struct SettingsScreen: View {
    enum ScrollTarget: Hashable { case apiKeys }
    static func showAPIKeys(_ scroll: ScrollViewProxy) {
        scroll.scrollTo(ScrollTarget.apiKeys, anchor: .top)
    }

    enum Page: String, CaseIterable {
        case general = "General", voice = "Voice", model = "Intelligence"
        case privacy = "Permissions", history = "Memory & History", advanced = "Advanced"

        // Older deep links to pointer controls still land on those controls.
        static let safety = Page.advanced
    }

    @Binding var content: SettingsContent
    @Binding var requestedPage: Page?
    let send: (SettingsRequest) -> Void
    let saveKey: KeySheet.Test
    @Environment(\.modelManagement) var modelManagement
    @KitState var page: Page? = .general
    @KitState var keyCompany: String?
    @KitState var backupDecision: ModelRow?
    @KitState var decision: ModelRow?
    @KitState var onlineDecision: LiveSessionController.OnlineConfirmation?
    enum Removal {
        case history, notes, keys, key(String)
        var title: String {
            switch self {
            case .history: "history"
            case .notes: "app notes and hints"
            case .keys: "keys"
            case .key(let company): "\(company) API key"
            }
        }
        var request: SettingsRequest {
            switch self {
            case .history: .clearHistory
            case .notes: .clearNotes
            case .keys: .clearKeys
            case .key(let company): .removeKey(company)
            }
        }
    }
    @KitState var deletion: Removal?
    @KitState var signingOut: ModelAccountCheck?
    @Environment(\.accessibilityReduceTransparency) private var solid

    init(content: Binding<SettingsContent>, page: Page = .general, requestedPage: Binding<Page?> = .constant(nil),
         send: @escaping (SettingsRequest) -> Void, saveKey: @escaping KeySheet.Test) {
        _content = content
        _requestedPage = requestedPage
        _page = State(initialValue: requestedPage.wrappedValue ?? page)
        self.send = send
        self.saveKey = saveKey
    }

    var body: some View {
        HStack(spacing: 0) {
            CanopySidebar(selection: $page, groups: [
                [.init(.general, "General", symbol: "gearshape"), .init(.voice, "Voice", symbol: "mic.fill"),
                 .init(.model, "Intelligence", symbol: "cpu"), .init(.privacy, "Permissions", symbol: "hand.raised.fill"),
                 .init(.history, "Memory & History", symbol: "clock.arrow.circlepath")],
                [.init(.advanced, "Advanced", symbol: "wrench.and.screwdriver")]
            ]) {
                HStack {
                    Pip(.idle, width: 44)
                    VStack(alignment: .leading) {
                        Text("Canopy").font(.canopyHeadline)
                        Text("Settings").foregroundStyle(.canopyTextSecondary)
                    }
                }.padding(.vertical, 8)
            }
            .scrollContentBackground(.hidden)
            .background(solid ? Color.canopySurface : Color.canopySidebar)
            .frame(width: Theme.Size.settingsSidebar)
            Rectangle().fill(Color.canopyCanvas).frame(width: 1)
                .overlay(Rectangle().fill(.canopyHairline))
                .accessibilityHidden(true)
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack {
                            Text((page ?? .general).rawValue).font(.canopyTitle).accessibilityAddTraits(.isHeader)
                            Spacer()
                            if page == .model {
                                if !content.rows.isEmpty && !content.keyCompanies.isEmpty {
                                    Button("Show API keys") { Self.showAPIKeys(scroll) }
                                        .buttonStyle(.canopyQuiet)
                                }
                                Button("Check now") { send(.refresh) }
                            }
                            if page == .voice { Tag("Early", tone: .accent) }
                        }
                        if let notice = content.notice {
                            MessageCard(message: notice, symbol: "info.circle")
                        }
                        if let name = content.droppedBackup, page == .model {
                            MessageCard("Online backup turned off",
                                        message: "\(name) was removed as a backup, because "
                                            + (content.active?.company == nil ? "the model you chose stays on this Mac."
                                                : "you chose another model. You can add a backup again below."),
                                        symbol: "desktopcomputer")
                        }
                        switch page ?? .general {
                        case .general:
                            general
                            if let session = modelManagement?.session {
                                CardSection("Microphone") { MicrophoneTestView(session: session, allowed: content.permissions[.microphone] == .allowed) }
                            }
                        case .model: models
                        case .privacy:
                            accessControls
                            privacy
                        case .voice: voice
                        case .history:
                            taskHistory
                            taskMemory
                        case .advanced:
                            safety
                            advanced
                        }
                    }
                    .buttonStyle(.canopySecondary)
                    .padding(22)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicatorsFlash(onAppear: true)
                .id(page)
                .background(.canopyCanvas)
            }
        }
        .foregroundStyle(.canopyText)
        .tint(.canopyAccent)
        .frame(minWidth: Theme.Size.settings.width, minHeight: Theme.Size.settings.height)
        .onChange(of: requestedPage, initial: true) {
            guard let requestedPage else { return }
            page = requestedPage
            self.requestedPage = nil
        }
        .onChange(of: page) {
            // Said once. It must not be waiting there on the next visit.
            if content.droppedBackup != nil { content.droppedBackup = nil }
        }
        .sheet(item: $backupDecision) { row in
            ModelAgreement(row: row, notice: content.creditNotices[row.id], asBackup: true, sharing: content) { _, _ in
                guard content.alternatives.contains(row) else { send(.refresh); return }
                send(.alternative(row))
            }
        }
        .sheet(isPresented: Binding(get: { onlineDecision != nil }, set: { if !$0 { onlineDecision = nil } })) {
            if let shown = onlineDecision { OnlineAgreement(companies: shown.companies ?? [], sharing: content) { send(.goOnline(shown)) } }
        }
        .sheet(item: $decision) { row in
            ModelAgreement(row: row, notice: content.creditNotices[row.id], endsLocalOnly: content.localOnly, sharing: content) { text, notice in
                guard content.canChoose(row),
                      notice == content.creditNotices[row.id] else { send(.refresh); return }
                send(.use(row, shareText: text, creditNotice: notice))
            }
        }
        .sheet(isPresented: Binding(get: { keyCompany != nil }, set: { if !$0 { keyCompany = nil } })) {
            if let keyCompany { KeySheet(company: keyCompany, save: saveKey) }
        }
        .confirmationDialog("Delete saved \(deletion?.title ?? "") from this Mac? This can’t be undone.",
                            isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
                            titleVisibility: .visible, presenting: deletion) { item in
            Button("Delete \(item.title)", role: .destructive) { send(item.request) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Sign out of \(signingOut?.toolName ?? "")?",
                            isPresented: Binding(get: { signingOut != nil }, set: { if !$0 { signingOut = nil } }),
                            titleVisibility: .visible, presenting: signingOut) { plan in
            Button("Sign out of \(plan.toolName)", role: .destructive) { send(.signOut(plan)) }
            Button("Cancel", role: .cancel) {}
        } message: { Text($0.signOutWarning) }
    }
}
