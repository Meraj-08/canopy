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

struct SettingsContent {
    /// What takes control back from Pip. Keep in step with `HumanTakeoverDetector`.
    /// When pointer movement takes over again: "Move the mouse or press a key to take over."
    static let takeoverText = "Click, scroll or press a key to take over."
    enum Access: Equatable { case missing, waiting(String), allowed, limited, reopen, lost }
    enum Discovery { case looking, failed, results([ModelRow]) }
    enum Speed: String, CaseIterable { case slow = "Slow", normal = "Normal", fast = "Fast" }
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
    var login = false
    var showPip = true
    var saveHistory = true
    var taskRunning = false
    var pointer = false
    var speed = Speed.normal
    var steady = false
    var speech = Speech.off
    var appleAvailable = false
    var whisperInstalled = false
    var holdToTalk = false
    var microphones: [String] = []
    var microphone: String?
    var externalTools = false
    var address: String?
    var hasActivity = false
    var notes: [String] = []
    var discovery = Discovery.looking
    var active: ModelRow?
    var plans: Set<String> = [] // ModelRow IDs
    var agreements: [String] = [] // Companies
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
    /// ModelRow IDs whose company tool Canopy cannot yet confirm has its own tools off.
    var toolsUnverified: Set<String> = []

    /// The version people see: the app bundle's short version, from the Info.plist.
    static func bundleVersion(_ bundle: Bundle = .main) -> String {
        let short = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return short.flatMap { $0.isEmpty ? nil : "Version \($0)" } ?? "Version unknown"
    }

    /// Companies that may receive tasks: the chosen model's and its backup's, from saved facts only.
    var recipients: [String] {
        guard !localOnly else { return [] }
        var companies: [String] = []
        if let company = active?.company { companies.append(company) }
        if case .company(let company)? = alternative?.recipient, !companies.contains(company) { companies.append(company) }
        return companies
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
    case allow(CanopyPermission), reopen, introduction, licences, source, history, clearHistory
    case addNote, editNote(String), clearNotes, clearKeys, removeKey(String), removePlan(String)
    case refresh, check(ModelRow), signIn(ModelRow), help(ModelRow), getOllama, stopPlan
    case use(ModelRow, shareText: Bool, creditNotice: String?), alternative(ModelRow?)
    case localOnly(Bool), downloadWhisper, configureTools, editAddress, previewReport, activity, restart
}

struct SettingsScreen: View {
    enum ScrollTarget: Hashable { case apiKeys }
    static func showAPIKeys(_ scroll: ScrollViewProxy) {
        scroll.scrollTo(ScrollTarget.apiKeys, anchor: .top)
    }

    enum Page: String, CaseIterable {
        case general = "General", model = "Model", privacy = "Privacy", safety = "Safety"
        case voice = "Voice", history = "History", advanced = "Advanced"
    }

    @Binding var content: SettingsContent
    let send: (SettingsRequest) -> Void
    let saveKey: (String, String) -> Void
    @KitState var page: Page? = .general
    @KitState var keyCompany: String?
    @KitState var droppedBackup: String?
    @KitState var decision: ModelRow?
    enum Removal {
        case history, notes, keys, key(String)
        var title: String {
            switch self {
            case .history: "history"
            case .notes: "notes"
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
    @Environment(\.accessibilityReduceTransparency) private var solid

    init(content: Binding<SettingsContent>, page: Page = .general,
         send: @escaping (SettingsRequest) -> Void, saveKey: @escaping (String, String) -> Void) {
        _content = content
        _page = State(initialValue: page)
        self.send = send
        self.saveKey = saveKey
    }

    var body: some View {
        HStack(spacing: 0) {
            CanopySidebar(selection: $page, groups: [
                [.init(.general, "General", symbol: "gearshape"), .init(.model, "Model", symbol: "cpu"),
                 .init(.privacy, "Privacy", symbol: "hand.raised.fill"), .init(.safety, "Safety", symbol: "shield.lefthalf.filled"),
                 .init(.voice, "Voice", symbol: "mic.fill"), .init(.history, "History", symbol: "clock.arrow.circlepath")],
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
                        if let name = droppedBackup, page == .model {
                            MessageCard("Online backup turned off",
                                        message: "\(name) was removed as a backup, because the model you chose stays on this Mac.",
                                        symbol: "desktopcomputer")
                        }
                        switch page ?? .general {
                        case .general: general
                        case .model: models
                        case .privacy: privacy
                        case .safety: safety
                        case .voice: voice
                        case .history: history
                        case .advanced: advanced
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
        .sheet(item: $decision) { row in
            ModelAgreement(row: row, notice: content.creditNotices[row.id]) { text, notice in
                guard content.canChoose(row),
                      notice == content.creditNotices[row.id] else { send(.refresh); return }
                send(.use(row, shareText: text, creditNotice: notice))
            }
        }
        .sheet(isPresented: Binding(get: { keyCompany != nil }, set: { if !$0 { keyCompany = nil } })) {
            if let keyCompany { SettingsKeyEntry(company: keyCompany, save: saveKey) }
        }
        .confirmationDialog("Delete saved \(deletion?.title ?? "") from this Mac? This can’t be undone.",
                            isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
                            titleVisibility: .visible, presenting: deletion) { item in
            Button("Delete \(item.title)", role: .destructive) { send(item.request) }
            Button("Cancel", role: .cancel) {}
        }
    }
}
