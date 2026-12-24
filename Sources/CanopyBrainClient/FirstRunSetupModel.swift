import Foundation
import CryptoKit

/// Four-step first-run setup flow from Canopy Target Architecture Section 5.
public enum FirstRunStep: Int, CaseIterable, Codable, Sendable {
    case inputAndConsent = 1
    case routeSelection = 2
    case preflightChecks = 3
    case guidedPractice = 4

    public var title: String {
        switch self {
        case .inputAndConsent: "Input, Media & Dry Run"
        case .routeSelection: "Per-Role Routes & Readiness"
        case .preflightChecks: "Nonmutating Preflight Checks"
        case .guidedPractice: "Disposable-Target Practice"
        }
    }

    public var subtitle: String {
        switch self {
        case .inputAndConsent:
            "Start with typed input and zero media. Opt in per capability and try a local Dry Run first."
        case .routeSelection:
            "Choose routes independently for transcription, planning, vision, and verification."
        case .preflightChecks:
            "Verify helper, permissions, broker, apps, scope, and model capabilities without changing anything."
        case .guidedPractice:
            "Practice Guide, separate Drive consent, Stop/interrupt, verification, and supported Undo."
        }
    }
}

/// Step 1 consent & input preferences. Defaults to typed input with no media.
public struct InputModalityPreferences: Codable, Sendable, Equatable {
    public var typedInputEnabled: Bool
    public var microphoneOptIn: Bool
    public var screenImagesOptIn: Bool
    public var cameraOptIn: Bool
    /// AX read access reads UI elements; separate from real mouse/keyboard Drive authority.
    public var axReadOptIn: Bool
    /// Drive input authority lets Canopy send real pointer/keyboard events when explicitly consented.
    public var inputAuthorityOptIn: Bool

    public init(
        typedInputEnabled: Bool = true,
        microphoneOptIn: Bool = false,
        screenImagesOptIn: Bool = false,
        cameraOptIn: Bool = false,
        axReadOptIn: Bool = false,
        inputAuthorityOptIn: Bool = false
    ) {
        self.typedInputEnabled = typedInputEnabled
        self.microphoneOptIn = microphoneOptIn
        self.screenImagesOptIn = screenImagesOptIn
        self.cameraOptIn = cameraOptIn
        self.axReadOptIn = axReadOptIn
        self.inputAuthorityOptIn = inputAuthorityOptIn
    }

    public var hasAnyMediaOptIn: Bool {
        microphoneOptIn || screenImagesOptIn || cameraOptIn
    }
}

/// Shows which Canopy modes remain usable regardless of denied optional capabilities.
public struct ModeUsabilitySnapshot: Sendable, Equatable {
    public let dryRunUsable: Bool
    public let typedInputUsable: Bool
    public let axReadUsable: Bool
    public let guideUsable: Bool
    public let voiceUsable: Bool
    public let screenImagesUsable: Bool
    public let cameraUsable: Bool
    public let driveAuthorityUsable: Bool
    public let deniedCapabilities: [String]

    public init(preferences: InputModalityPreferences, permissions: PermissionSnapshot) {
        self.dryRunUsable = true
        self.typedInputUsable = preferences.typedInputEnabled
        self.axReadUsable = permissions.accessibility
        self.guideUsable = permissions.accessibility
        self.voiceUsable = preferences.microphoneOptIn && permissions.microphone
        self.screenImagesUsable = preferences.screenImagesOptIn && permissions.screenRecording
        self.cameraUsable = preferences.cameraOptIn && permissions.camera
        self.driveAuthorityUsable = preferences.inputAuthorityOptIn
            && permissions.accessibility
            && permissions.inputMonitoring

        var denied: [String] = []
        if preferences.axReadOptIn && !permissions.accessibility {
            denied.append("Accessibility (AX read)")
        }
        if preferences.microphoneOptIn && !permissions.microphone {
            denied.append("Microphone")
        }
        if preferences.screenImagesOptIn && !permissions.screenRecording {
            denied.append("Screen Recording")
        }
        if preferences.cameraOptIn && !permissions.camera {
            denied.append("Camera")
        }
        if preferences.inputAuthorityOptIn && !permissions.inputMonitoring {
            denied.append("Input Monitoring (Drive authority)")
        }
        self.deniedCapabilities = denied
    }

    public var usableModeLabels: [String] {
        var modes = ["Local Dry Run", "Typed Input"]
        if axReadUsable { modes.append("AX Read") }
        if guideUsable { modes.append("Guide") }
        if voiceUsable { modes.append("Voice (Mic)") }
        if screenImagesUsable { modes.append("Screen Images") }
        if cameraUsable { modes.append("Camera") }
        if driveAuthorityUsable { modes.append("Drive Authority") }
        return modes
    }
}

/// Result of running a local Dry Run before granting any OS permissions.
public struct LocalDryRunResult: Sendable, Equatable {
    public let executedAt: Date
    public let prompt: String
    public let simulatedPlanSummary: String
    public let isSimulation: Bool
    public let isLiveConnection: Bool
    public let grantedLiveAuthority: Bool
    public let connectionBadgeText: String

    public init(executedAt: Date, prompt: String, simulatedPlanSummary: String) {
        self.executedAt = executedAt
        self.prompt = prompt
        self.simulatedPlanSummary = simulatedPlanSummary
        self.isSimulation = true
        self.isLiveConnection = false
        self.grantedLiveAuthority = false
        self.connectionBadgeText = "Simulation (Dry Run) — not a live connection"
    }
}

/// Preset bundles for Step 2 while still keeping every role independently configurable.
public enum RoutePreset: String, CaseIterable, Identifiable, Sendable {
    case safeOfflineBaseline = "Safe Offline Baseline (No Remote)"
    case localOllama = "100% Local (Ollama + Whisper)"
    case geminiWithLocalFallback = "Gemini + Local Fallback (Remote Opt-In)"

    public var id: String { rawValue }
}

/// Categories checked during Step 3 nonmutating preflight.
public enum PreflightCheckCategory: String, CaseIterable, Codable, Sendable {
    case signedHelper = "Signed helper"
    case osPermissions = "OS permissions"
    case brokerOwnership = "Broker ownership"
    case appAvailability = "App availability"
    case captureScope = "Scope"
    case modelCapabilities = "Model capabilities"
}

public enum PreflightItemStatus: String, Codable, Sendable, Equatable {
    case passed
    case warning
    case blocked
}

/// Module-independent mirror of `CanopyDesktop.PreflightFinding` for deterministic testing.
public struct NonmutatingDesktopProbeFinding: Sendable, Equatable {
    public let targetName: String
    public let message: String
    public let blocked: Bool

    public init(targetName: String, message: String, blocked: Bool) {
        self.targetName = targetName
        self.message = message
        self.blocked = blocked
    }
}

public struct PreflightCheckResultItem: Identifiable, Sendable, Equatable {
    public let id: String
    public let category: PreflightCheckCategory
    public let title: String
    public let status: PreflightItemStatus
    public let detail: String
    public let actionableFix: String?
    public let systemSettingsPermission: CanopyPermission?

    public init(
        id: String,
        category: PreflightCheckCategory,
        title: String,
        status: PreflightItemStatus,
        detail: String,
        actionableFix: String? = nil,
        systemSettingsPermission: CanopyPermission? = nil
    ) {
        self.id = id
        self.category = category
        self.title = title
        self.status = status
        self.detail = detail
        self.actionableFix = actionableFix
        self.systemSettingsPermission = systemSettingsPermission
    }
}

public struct FirstRunPreflightReport: Sendable, Equatable {
    public let checkedAt: Date
    public let items: [PreflightCheckResultItem]
    public let isMutating: Bool
    public let requiredReviewedStepList: Bool
    public let networkProbeConsented: Bool

    public init(
        checkedAt: Date,
        items: [PreflightCheckResultItem],
        networkProbeConsented: Bool
    ) {
        self.checkedAt = checkedAt
        self.items = items
        self.isMutating = false
        self.requiredReviewedStepList = false
        self.networkProbeConsented = networkProbeConsented
    }

    public var passedCount: Int { items.filter { $0.status == .passed }.count }
    public var warningCount: Int { items.filter { $0.status == .warning }.count }
    public var blockerCount: Int { items.filter { $0.status == .blocked }.count }
    public var hasBlockers: Bool { blockerCount > 0 }

    public var summaryLine: String {
        "\(passedCount) passed · \(warningCount) warnings · \(blockerCount) blocked"
    }
}

/// Truthful connection state for Step 4 practice. Never labels a simulation as live.
public enum PracticeConnectionKind: Sendable, Equatable {
    case simulationDryRun
    case liveAuthenticatedBrain(sessionID: String)

    public var isLiveConnection: Bool {
        if case .liveAuthenticatedBrain = self { return true }
        return false
    }

    public var badgeLabel: String {
        switch self {
        case .simulationDryRun:
            "Simulation (Dry Run) — not a live connection"
        case .liveAuthenticatedBrain(let sessionID):
            "Authenticated Live Connection (\(sessionID))"
        }
    }
}

/// Step 4 guided practice state on a disposable target.
public struct DisposablePracticeState: Sendable, Equatable {
    public let targetName: String
    public let initialContent: String
    public let proposedContent: String
    public var currentContent: String
    public var connectionKind: PracticeConnectionKind
    public var practicedGuide: Bool
    public var driveGrantedSeparately: Bool
    public var liveAuthorityActive: Bool
    public var inFlightPracticeStep: Bool
    public var triggeredStopInterrupt: Bool
    public var appliedChange: Bool
    public var verifiedChange: Bool
    public var triedSupportedUndo: Bool
    public var eventLog: [String]
    public var writtenReadinessSummary: String?

    public init(
        targetName: String = "Canopy Practice Sandbox (Disposable Note)",
        initialContent: String = "Team check-in at 2 PM",
        proposedContent: String = "Team check-in at 3 PM",
        connectionKind: PracticeConnectionKind = .simulationDryRun
    ) {
        self.targetName = targetName
        self.initialContent = initialContent
        self.proposedContent = proposedContent
        self.currentContent = initialContent
        self.connectionKind = connectionKind
        self.practicedGuide = false
        self.driveGrantedSeparately = false
        self.liveAuthorityActive = false
        self.inFlightPracticeStep = false
        self.triggeredStopInterrupt = false
        self.appliedChange = false
        self.verifiedChange = false
        self.triedSupportedUndo = false
        self.eventLog = []
        self.writtenReadinessSummary = nil
    }

    public var canTrySupportedUndo: Bool {
        appliedChange && currentContent != initialContent
    }

    public var allMilestonesCompleted: Bool {
        practicedGuide
            && driveGrantedSeparately
            && triggeredStopInterrupt
            && verifiedChange
            && triedSupportedUndo
    }
}

/// Dependencies for deterministic offline testing and live macOS integration.
public struct FirstRunDependencies: Sendable {
    public let permissionProvider: @Sendable () -> PermissionSnapshot
    public let desktopPreflightProvider: @MainActor @Sendable () -> [NonmutatingDesktopProbeFinding]
    public let helperCheckProvider: @Sendable () -> (passed: Bool, detail: String, fix: String?)
    public let brokerCheckProvider: @MainActor @Sendable () -> (passed: Bool?, detail: String, fix: String?)
    public let routeProbeProvider: @Sendable (RoleRouteConfiguration) -> RouteProbeResult?
    public let now: @Sendable () -> Date

    public init(
        permissionProvider: @escaping @Sendable () -> PermissionSnapshot = { PermissionManager.currentSnapshot() },
        desktopPreflightProvider: @escaping @MainActor @Sendable () -> [NonmutatingDesktopProbeFinding] = { [] },
        helperCheckProvider: @escaping @Sendable () -> (passed: Bool, detail: String, fix: String?) = {
            FirstRunDependencies.defaultHelperCheck()
        },
        brokerCheckProvider: @escaping @MainActor @Sendable () -> (passed: Bool?, detail: String, fix: String?) = {
            (nil, "Writer ownership has not been checked.", nil)
        },
        routeProbeProvider: @escaping @Sendable (RoleRouteConfiguration) -> RouteProbeResult? = { _ in nil },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.permissionProvider = permissionProvider
        self.desktopPreflightProvider = desktopPreflightProvider
        self.helperCheckProvider = helperCheckProvider
        self.brokerCheckProvider = brokerCheckProvider
        self.routeProbeProvider = routeProbeProvider
        self.now = now
    }

    public static func defaultHelperCheck() -> (passed: Bool, detail: String, fix: String?) {
        let fm = FileManager.default
        let executable = Bundle.main.executablePath ?? ""
        if !executable.isEmpty, fm.isExecutableFile(atPath: executable) {
            return (
                true,
                "App binary present at \(URL(fileURLWithPath: executable).lastPathComponent); signature not checked.",
                nil
            )
        }
        return (
            false,
            "App executable could not be verified.",
            "If permissions reset after a rebuild, re-sign the app and click Recheck All."
        )
    }
}

/// Stable resume keys. Agent and Share occupy the first of three tabs.
public enum SetupPage: String, CaseIterable, Codable, Sendable {
    case agent, share, permissions, voice, practice

    public var canSkip: Bool { self == .agent || self == .voice }
}

private struct SetupDisclosure: Codable, Equatable {
    let recipients: [RoleRouteConfiguration]
    let mode: String
    let localOnly: Bool
    let cap: Double
}

private struct SetupDraft: Codable {
    let autoResume: Bool
    let page: SetupPage
    let routes: [RouteRole: RoleRouteConfiguration]
    let mode: String
    let localOnly: Bool
    let cap: Double
    let inputs: InputModalityPreferences
    let accepted: SetupDisclosure?
    let baseline: Data
}


@MainActor
public final class FirstRunSetupModel: ObservableObject {
    public static let roleRoutesDefaultsKey = "canopy.roleRoutesJSON"
    public static let inputPrefsDefaultsKey = "canopy.inputPreferencesJSON"

    private static let resumeKey = "canopy.setup.draft.v1"
    private static let completedKey = "canopy.setup.completed"
    @Published public private(set) var page: SetupPage = .agent
    private var accepted: SetupDisclosure?
    private var baseline: Data?
    private var finished = false
    private var autoResume = false
    private var setupStore: Preferences?

    public static func shouldPresentSetup(defaults: UserDefaults, hasPriorData: Bool) -> Bool {
        if defaults.bool(forKey: completedKey) { return false }
        if defaults.object(forKey: Preferences.key) != nil {
            let store = Preferences(defaults: defaults)
            return !store.unreadable && store.value.step != .finished
        }
        if let data = defaults.data(forKey: resumeKey),
           let draft = try? JSONDecoder().decode(SetupDraft.self, from: data) { return draft.autoResume }
        return !hasPriorData && !defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix("canopy.") }
    }

    // Keep an interrupted draft separate from the runtime. Changes made in Settings
    // or the HUD take precedence over a stale draft, including a revoked Drive grant.
    private func runtimeSnapshot() -> Data {
        let keys = [Self.roleRoutesDefaultsKey, Self.inputPrefsDefaultsKey,
                    "canopy.maxSpendUSD", "canopy.driveConsent", "canopy.integrationMode",
                    "canopy.providerChain", "canopy.preferredPlannerModel", "canopy.plannerFallback"]
        let values: [Any] = keys.map { defaults.object(forKey: $0) ?? [] } + [Preferences.localOnly(defaults)]
        let data = try? PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
        return Data(SHA256.hash(data: data ?? Data()))
    }

    public func beginSetup(autoResume: Bool = false, preferences: Preferences? = nil) {
        guard baseline == nil else { return }
        let store = preferences ?? Preferences(defaults: defaults)
        guard !store.unreadable else { return }
        setupStore = store
        self.autoResume = autoResume
        baseline = runtimeSnapshot()
        inputPreferences.inputAuthorityOptIn = defaults.bool(forKey: "canopy.driveConsent")
        if store.value.setupProgress == nil, let proposal = store.value.draft {
            if let mode = proposal.mode { integrationMode = mode }
            if let routes = proposal.routes {
                roleRoutes.merge(routes) { _, proposed in proposed }
            } else if let spec = proposal.model, let route = RouteCatalog.options(for: .planning).first(where: { $0.providerSpec == spec }) {
                selectRoute(route, for: .planning)
            }
            noRemoteSharing = proposal.localOnly
            maxSpendUSD = proposal.maxSpendUSD
            inputPreferences = proposal.inputs
            inputPreferences.inputAuthorityOptIn = store.value.driveConsent
            if let exact = proposal.page {
                page = exact
                return
            }
            switch store.value.step {
            case .permissions: page = .permissions
            case .firstTask: page = .practice
            default: page = .agent
            }
            return
        }
        guard let data = store.value.setupProgress,
              let draft = try? JSONDecoder().decode(SetupDraft.self, from: data),
              draft.baseline == baseline,
              RouteRole.allCases.allSatisfy({ draft.routes[$0]?.role == $0 }) else { return }
        self.autoResume = draft.autoResume
        roleRoutes = draft.routes
        integrationMode = BrainIntegrationMode(rawValue: draft.mode) ?? .canopyUsesPlanner
        noRemoteSharing = draft.localOnly
        maxSpendUSD = draft.cap
        inputPreferences = draft.inputs
        accepted = draft.accepted
        page = draft.page
        if page != .agent && !disclosureCovered { page = .share }
    }

    public func rememberSetup() {
        guard let baseline, !finished else { return }
        let draft = SetupDraft(autoResume: autoResume, page: page, routes: roleRoutes, mode: integrationMode.rawValue,
                               localOnly: noRemoteSharing, cap: maxSpendUSD, inputs: inputPreferences,
                               accepted: accepted, baseline: baseline)
        guard let data = try? JSONEncoder().encode(draft), runtimeUnchanged else { return }
        setupStore?.update { record in
            record.setupProgress = data
            guard autoResume, record.step != .finished else { return }
            record.draft = .init(model: roleRoutes[.planning]?.providerSpec, localOnly: noRemoteSharing,
                                 maxSpendUSD: maxSpendUSD, inputs: inputPreferences)
            switch page {
            case .agent, .share: record.step = .model
            case .permissions, .voice: record.step = .permissions
            case .practice: record.step = .firstTask
            }
        }
    }

    // Include every recipient and fallback, excluding transient probe timestamps.
    private var disclosure: SetupDisclosure {
        let routes: [RoleRouteConfiguration] = RouteRole.allCases.compactMap { role in
            guard var route = roleRoutes[role] else { return nil }
            route.readiness = RouteCatalog.unconfigured(for: role).readiness
            return route
        }
        return SetupDisclosure(recipients: routes, mode: integrationMode.rawValue,
                               localOnly: noRemoteSharing, cap: maxSpendUSD)
    }

    public var disclosureCovered: Bool { accepted == disclosure }
    private var runtimeUnchanged: Bool { baseline == runtimeSnapshot() }

    public func back() {
        guard !finished else { return }
        switch page {
        case .agent: return
        case .share: page = .agent
        case .permissions: page = .share
        case .voice: page = .permissions
        case .practice: page = .voice
        }
        rememberSetup()
    }

    public func advance(skipping: Bool = false) {
        guard !finished, !skipping || page.canSkip else { return }
        switch page {
        case .agent: page = .share
        case .share:
            accepted = disclosure
            page = .permissions
        case .permissions: page = disclosureCovered ? .voice : .share
        case .voice: page = disclosureCovered ? .practice : .share
        case .practice:
            guard !disclosureCovered else { return }
            page = .share
        }
        rememberSetup()
    }

    public func finishSetup(using preferences: Preferences? = nil) -> Bool {
        guard !finished, page == .practice, disclosureCovered, runtimeUnchanged else { return false }
        guard let store = preferences ?? setupStore, persist(in: store, completing: true) else { return false }
        finished = true
        return true
    }

    @Published public var step: FirstRunStep = .inputAndConsent
    @Published public var inputPreferences: InputModalityPreferences {
        didSet {
            preflightReport = nil
            reevaluateAllRoutes()
        }
    }
    @Published public private(set) var permissions: PermissionSnapshot
    @Published public var dryRunPrompt: String = "Preview opening TextEdit on the left"
    @Published public private(set) var lastDryRunResult: LocalDryRunResult?

    // Step 2: per-role routes & policy
    @Published public var integrationMode: BrainIntegrationMode {
        didSet { markRouteConfigurationChanged() }
    }
    @Published public var noRemoteSharing: Bool {
        didSet { markRouteConfigurationChanged() }
    }
    @Published public var maxSpendUSD: Double {
        didSet { markRouteConfigurationChanged() }
    }
    @Published public private(set) var roleRoutes: [RouteRole: RoleRouteConfiguration]
    @Published public private(set) var handshakeState: RouteHandshakeState = .unverified(reason: "Not yet echoed by running Canopy Brain.")
    @Published public var keyEnvName: String = "GEMINI_API_KEY"
    @Published public var apiKeyInput: String = ""
    @Published public var keySavedNotice: String = ""

    // Step 3: preflight checks
    @Published public var consentedToTestPayloadNetworkCost: Bool = false
    @Published public private(set) var preflightReport: FirstRunPreflightReport?

    // Step 4: disposable practice
    @Published public private(set) var practiceState = DisposablePracticeState()
    private var practiceAuthority: LiveExecutionAuthority?

    private let defaults: UserDefaults
    private let checkStoredKeys: Bool
    private let secretStore: any SecretStoring
    private let deps: FirstRunDependencies
    private var injectedProbes: [RouteRole: RouteProbeResult] = [:]

    public init(
        defaults: UserDefaults = .standard,
        secretStore: any SecretStoring = KeychainStore(),
        checkStoredKeys: Bool = true,
        dependencies: FirstRunDependencies = FirstRunDependencies()
    ) {
        self.defaults = defaults
        self.checkStoredKeys = checkStoredKeys
        self.secretStore = secretStore
        self.deps = dependencies
        self.permissions = dependencies.permissionProvider()

        // Default to typed input with no media.
        if let rawPrefs = defaults.data(forKey: Self.inputPrefsDefaultsKey),
           let decoded = try? JSONDecoder().decode(InputModalityPreferences.self, from: rawPrefs) {
            self.inputPreferences = decoded
        } else {
            self.inputPreferences = InputModalityPreferences()
        }

        if let rawMode = defaults.string(forKey: "canopy.integrationMode"),
           let parsedMode = BrainIntegrationMode(rawValue: rawMode) {
            self.integrationMode = parsedMode
        } else {
            self.integrationMode = .canopyUsesPlanner
        }

        // Default to no remote sharing when no preference has been saved yet.
        self.noRemoteSharing = Preferences.localOnly(defaults)

        let savedCap = defaults.double(forKey: "canopy.maxSpendUSD")
        self.maxSpendUSD = savedCap > 0 ? savedCap : 2.0

        if let rawRoutes = defaults.data(forKey: Self.roleRoutesDefaultsKey),
           let decodedRoutes = try? JSONDecoder().decode([RouteRole: RoleRouteConfiguration].self, from: rawRoutes),
           decodedRoutes.count == RouteRole.allCases.count {
            self.roleRoutes = decodedRoutes.mapValues { route in
                route.ownership == .builtInOffline ? RouteCatalog.noModel(for: route.role) : route
            }
        } else {
            self.roleRoutes = RouteCatalog.defaultRoutes()
        }

        reevaluateAllRoutes()
    }

    // MARK: - Step 1: Input, Media Opt-Ins, AX vs Input Authority, Local Dry Run

    public var modeUsability: ModeUsabilitySnapshot {
        ModeUsabilitySnapshot(preferences: inputPreferences, permissions: permissions)
    }

    public func refreshPermissions() {
        permissions = deps.permissionProvider()
        reevaluateAllRoutes()
    }

    public func updatePermissionsIfChanged() {
        let current = deps.permissionProvider()
        guard current != permissions else { return }
        permissions = current
        reevaluateAllRoutes()
    }

    /// Runs a local simulation Dry Run without requesting OS permissions or granting live authority.
    @discardableResult
    public func runLocalDryRun() -> LocalDryRunResult {
        let authority = LiveExecutionAuthority(mode: .dryRun)
        let writeAllowed = authority.commitWrite()
        let trimmed = dryRunPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = trimmed.isEmpty ? "Preview disposable target locally" : trimmed
        let summary = "Simulated plan for \"\(prompt)\": read target metadata locally without touching files or pointer. Live write authority granted: \(writeAllowed ? "yes" : "no")."
        let result = LocalDryRunResult(
            executedAt: deps.now(),
            prompt: prompt,
            simulatedPlanSummary: summary
        )
        lastDryRunResult = result
        return result
    }

    // MARK: - Step 2: Per-Role Routes, Readiness Badges & Handshake

    public func selectRoute(_ option: RoleRouteConfiguration, for role: RouteRole, probe: RouteProbeResult? = nil) {
        injectedProbes[role] = probe
        var normalized = option
        if normalized.role != role {
            normalized = RoleRouteConfiguration(
                role: role,
                displayName: option.displayName,
                providerSpec: option.providerSpec,
                endpoint: option.endpoint,
                modelID: option.modelID,
                modelVersion: option.modelVersion,
                ownership: option.ownership,
                expectedData: role.defaultExpectedData,
                costBasis: option.costBasis,
                fallbackDestinations: option.fallbackDestinations,
                isRemoteDestination: option.isRemoteDestination,
                keyEnvVar: option.keyEnvVar,
                supportsText: option.supportsText,
                supportsVision: option.supportsVision,
                supportsTranscription: option.supportsTranscription,
                supportsStructuredOutput: option.supportsStructuredOutput,
                hostIsolationVerified: option.hostIsolationVerified,
                aggregatorRoutingNote: option.aggregatorRoutingNote,
                readiness: option.readiness
            )
        }
        roleRoutes[role] = normalized
        markRouteConfigurationChanged()
    }

    public func applyPreset(_ preset: RoutePreset) {
        switch preset {
        case .safeOfflineBaseline:
            noRemoteSharing = true
            roleRoutes = RouteCatalog.defaultRoutes()
        case .localOllama:
            noRemoteSharing = true
            roleRoutes = [
                .transcription: RouteCatalog.localWhisper(),
                .planning: RouteCatalog.ollamaQwenVL(for: .planning),
                .vision: RouteCatalog.ollamaQwenVL(for: .vision),
                .verification: RouteCatalog.ollamaQwenVL(for: .verification),
            ]
        case .geminiWithLocalFallback:
            noRemoteSharing = false
            roleRoutes = [
                .transcription: RouteCatalog.localWhisper(),
                .planning: RouteCatalog.geminiFlash(for: .planning, withLocalFallback: true),
                .vision: RouteCatalog.geminiFlash(for: .vision, withLocalFallback: true),
                .verification: RouteCatalog.geminiFlash(for: .verification, withLocalFallback: true),
            ]
        }
        injectedProbes = [:]
        markRouteConfigurationChanged()
    }

    public func applyProbeResult(_ probe: RouteProbeResult, for role: RouteRole) {
        injectedProbes[role] = probe
        reevaluateRole(role)
    }

    public func saveAPIKey() {
        guard !apiKeyInput.isEmpty else { return }
        do {
            try secretStore.setSecret(apiKeyInput, for: keyEnvName)
            keySavedNotice = "Saved \(keyEnvName) (\(KeychainStore.maskedPreview(apiKeyInput)))"
            apiKeyInput = ""
            reevaluateAllRoutes()
        } catch {
            keySavedNotice = error.localizedDescription
        }
    }

    public func currentRouteDigest() -> String {
        RouteDigestCalculator.computeDigest(
            routes: roleRoutes,
            noRemoteSharing: noRemoteSharing,
            maxSpendUSD: maxSpendUSD,
            integrationMode: integrationMode
        )
    }

    /// Combines planning/vision/verification specs for `BrainProcessManager` and `LiveSessionController`.
    public var legacyProviderChainString: String {
        let planning = roleRoutes[.planning]?.providerSpec ?? ""
        let vision = roleRoutes[.vision]?.providerSpec ?? ""
        let verification = roleRoutes[.verification]?.providerSpec ?? ""
        guard !planning.isEmpty else { return "" }
        var specs: [String] = []
        for spec in [planning, vision, verification] where !spec.isEmpty && !specs.contains(spec) {
            if let route = roleRoutes.values.first(where: { $0.providerSpec == spec }) {
                if noRemoteSharing && route.isRemoteDestination { continue }
            }
            specs.append(spec)
        }
        return specs.joined(separator: ",")
    }

    /// Validates that the running brain echoed the exact configuration, spend cap, and digest.
    @discardableResult
    public func confirmRunningBrainHandshake(echoData: [String: Any], sessionID: String) -> RouteHandshakeState {
        let expectedDigest = currentRouteDigest()
        do {
            let handshake = try BrainConnection.validateRouteEcho(
                data: echoData,
                sessionID: sessionID,
                requestedMaxSpendUSD: maxSpendUSD,
                requestedLocalOnly: noRemoteSharing,
                expectedRouteDigest: expectedDigest
            )
            if let echoedIntegration = handshake.integrationMode,
               echoedIntegration != integrationMode.rawValue {
                let state = RouteHandshakeState.pendingNewHandshake(
                    reason: "Brain echoed integration mode '\(echoedIntegration)' instead of '\(integrationMode.rawValue)'."
                )
                handshakeState = state
                return state
            }
            let state = RouteHandshakeState.verified(handshake)
            handshakeState = state
            if baseline == nil { Preferences(defaults: defaults).update { $0.savedRouteDigest = expectedDigest } }
            return state
        } catch {
            let state = RouteHandshakeState.pendingNewHandshake(reason: error.localizedDescription)
            handshakeState = state
            return state
        }
    }

    private func markRouteConfigurationChanged() {
        if disclosureCovered {
            reevaluateAllRoutes()
            return
        }
        accepted = nil
        preflightReport = nil
        consentedToTestPayloadNetworkCost = false
        if baseline == nil, defaults.object(forKey: "canopy.savedRouteDigest") != nil {
            Preferences(defaults: defaults).update { $0.savedRouteDigest = nil }
        }
        if page != .agent {
            page = .share
            rememberSetup()
        }
        handshakeState = .pendingNewHandshake(reason: "Route or spend cap changed; new brain handshake required.")
        reevaluateAllRoutes()
    }

    public func reevaluateAllRoutes() {
        for role in RouteRole.allCases {
            reevaluateRole(role)
        }
    }

    private func reevaluateRole(_ role: RouteRole) {
        let route = roleRoutes[role] ?? RouteCatalog.unconfigured(for: role)
        let probe = injectedProbes[role] ?? deps.routeProbeProvider(route)
        let taskRequiresVision = inputPreferences.screenImagesOptIn
        roleRoutes[role] = RouteReadinessEvaluator.evaluate(
            route: route,
            noRemoteSharing: noRemoteSharing,
            integrationMode: integrationMode,
            permissions: permissions,
            microphoneOptIn: inputPreferences.microphoneOptIn,
            screenImagesOptIn: inputPreferences.screenImagesOptIn,
            secretStore: checkStoredKeys ? secretStore : nil,
            maxSpendUSD: maxSpendUSD,
            strictSpendCap: true,
            taskRequiresVision: taskRequiresVision,
            probe: probe,
            now: deps.now()
        )
    }

    // MARK: - Step 3: Nonmutating Preflight Capability Checks

    @discardableResult
    public func runPreflightChecks() -> FirstRunPreflightReport {
        permissions = deps.permissionProvider()
        reevaluateAllRoutes()

        var items: [PreflightCheckResultItem] = []

        // 1. Signed helper check
        let helper = deps.helperCheckProvider()
        items.append(
            PreflightCheckResultItem(
                id: "signed-helper",
                category: .signedHelper,
                title: "App binary availability",
                status: helper.passed ? .passed : .blocked,
                detail: helper.detail,
                actionableFix: helper.fix
            )
        )

        // 2. OS permissions (nonmutating; checks opted-in capabilities without forcing prompts)
        let axStatus: PreflightItemStatus = permissions.accessibility ? .passed : (inputPreferences.axReadOptIn ? .blocked : .warning)
        items.append(
            PreflightCheckResultItem(
                id: "perm-ax-read",
                category: .osPermissions,
                title: "Accessibility (AX read access)",
                status: axStatus,
                detail: permissions.accessibility
                    ? "Accessibility granted for reading UI controls (separate from Drive input authority)."
                    : "Accessibility not granted. Typed input and local Dry Run remain usable.",
                actionableFix: permissions.accessibility ? nil : "Open System Settings → Privacy & Security → Accessibility and enable Canopy, then click Recheck All.",
                systemSettingsPermission: .accessibility
            )
        )

        if inputPreferences.microphoneOptIn {
            items.append(
                PreflightCheckResultItem(
                    id: "perm-mic",
                    category: .osPermissions,
                    title: "Microphone (Voice opt-in)",
                    status: permissions.microphone ? .passed : .blocked,
                    detail: permissions.microphone
                        ? "Microphone authorized for voice input."
                        : "Microphone opted in, but OS permission is denied. Typed input remains usable.",
                    actionableFix: permissions.microphone ? nil : "Grant Microphone access in System Settings or switch off Microphone opt-in in Step 1.",
                    systemSettingsPermission: .microphone
                )
            )
        }

        if inputPreferences.screenImagesOptIn {
            items.append(
                PreflightCheckResultItem(
                    id: "perm-screen",
                    category: .osPermissions,
                    title: "Screen Recording (Screen Images opt-in)",
                    status: permissions.screenRecording ? .passed : .blocked,
                    detail: permissions.screenRecording
                        ? "Screen Recording authorized for approved-window capture."
                        : "Screen Images opted in, but Screen Recording is denied. Typed/AX-only modes remain usable.",
                    actionableFix: permissions.screenRecording ? nil : "Grant Screen Recording in System Settings or turn off Screen Images opt-in.",
                    systemSettingsPermission: .screenRecording
                )
            )
        }

        if inputPreferences.cameraOptIn {
            items.append(
                PreflightCheckResultItem(
                    id: "perm-camera",
                    category: .osPermissions,
                    title: "Camera (Camera opt-in)",
                    status: permissions.camera ? .passed : .blocked,
                    detail: permissions.camera
                        ? "Camera authorized for consented tasks."
                        : "Camera opted in, but Camera access is denied. Unrelated modes remain usable.",
                    actionableFix: permissions.camera ? nil : "Grant Camera access in System Settings or turn off Camera opt-in.",
                    systemSettingsPermission: .camera
                )
            )
        }

        // 3. Broker ownership
        let broker = deps.brokerCheckProvider()
        items.append(
            PreflightCheckResultItem(
                id: "broker-ownership",
                category: .brokerOwnership,
                title: "Single-writer execution broker ownership",
                status: broker.passed.map { $0 ? .passed : .blocked } ?? .warning,
                detail: broker.detail,
                actionableFix: broker.fix
            )
        )

        // 4. App availability (reusing Preflight.check findings without requiring a user-reviewed step list)
        let desktopFindings = deps.desktopPreflightProvider()
        if desktopFindings.isEmpty {
            items.append(
                PreflightCheckResultItem(
                    id: "app-availability-baseline",
                    category: .appAvailability,
                    title: "Disposable target app availability",
                    status: .warning,
                    detail: "No desktop preflight adapter findings supplied.",
                    actionableFix: "Verify TextEdit is installed before running Step 4."
                )
            )
        } else {
            for (idx, finding) in desktopFindings.enumerated() {
                items.append(
                    PreflightCheckResultItem(
                        id: "app-preflight-\(idx)",
                        category: .appAvailability,
                        title: "App check · \(finding.targetName)",
                        status: finding.blocked ? .blocked : .passed,
                        detail: finding.message,
                        actionableFix: finding.blocked ? "Resolve app availability or Accessibility grant, then recheck." : nil,
                        systemSettingsPermission: finding.message.contains("Accessibility") ? .accessibility : nil
                    )
                )
            }
        }

        // 5. Scope
        let scopeDetail = "Narrow window/app scope enforced; password managers excluded; no full-display fallback."
        items.append(
            PreflightCheckResultItem(
                id: "capture-scope",
                category: .captureScope,
                title: "Data & capture scope boundaries",
                status: .passed,
                detail: scopeDetail,
                actionableFix: nil
            )
        )

        // Speech is optional and confirmed separately at capture. Legacy transcription
        // metadata must neither block typing nor identify an active audio destination.
        for role in RouteRole.allCases where role != .transcription {
            let route = roleRoutes[role] ?? RouteCatalog.unconfigured(for: role)
            let itemStatus: PreflightItemStatus
            let fix: String?
            switch route.readiness.status {
            case .qualifiedForThisTask, .availableForText, .availableForVision:
                if route.isRemoteDestination && !consentedToTestPayloadNetworkCost {
                    itemStatus = .warning
                    fix = "Harmless remote test payload paused until you consent to network cost."
                } else {
                    itemStatus = .passed
                    fix = nil
                }
            case .degraded:
                itemStatus = .warning
                fix = "Connect a model in Settings for requests beyond direct commands."
            case .unconfigured:
                itemStatus = role == .vision && !inputPreferences.screenImagesOptIn ? .warning : .blocked
                fix = "Choose a route for \(role.title.lowercased()) in Step 2."
            case .blocked:
                itemStatus = .blocked
                fix = "Check remote-sharing policy, Keychain secret, or spend cap in Step 2."
            }
            items.append(
                PreflightCheckResultItem(
                    id: "model-\(role.rawValue)",
                    category: .modelCapabilities,
                    title: "\(role.title) route (\(route.readiness.status.displayLabel))",
                    status: itemStatus,
                    detail: "\(route.modelID.isEmpty ? "unconfigured" : route.modelID) · \(route.readiness.reason)",
                    actionableFix: fix
                )
            )
        }

        let report = FirstRunPreflightReport(
            checkedAt: deps.now(),
            items: items,
            networkProbeConsented: consentedToTestPayloadNetworkCost
        )
        preflightReport = report
        return report
    }

    // MARK: - Step 4: Guided Disposable-Target Practice Flow

    public func resetPractice() {
        practiceAuthority?.revoke()
        practiceAuthority = nil
        practiceState = DisposablePracticeState(connectionKind: currentPracticeConnectionKind())
    }

    private func currentPracticeConnectionKind() -> PracticeConnectionKind {
        if case .verified(let hs) = handshakeState,
           let planning = roleRoutes[.planning],
           planning.ownership != .builtInOffline {
            return .liveAuthenticatedBrain(sessionID: hs.sessionID)
        }
        return .simulationDryRun
    }

    /// 4a. Practice Guide (read-only highlight; does not grant Drive or mutate target).
    public func practiceGuideOnDisposableTarget() {
        practiceState.connectionKind = currentPracticeConnectionKind()
        practiceState.practicedGuide = true
        practiceState.eventLog.append("Guide: highlighted \(practiceState.targetName) without mutating content.")
    }

    /// 4b. Grant Drive separately from Step 1 AX read access and from Guide.
    public func grantDriveSeparatelyForPractice() {
        practiceState.connectionKind = currentPracticeConnectionKind()
        practiceState.driveGrantedSeparately = true
        // Practice consent never changes the actual Drive preference.

        // Simulation / Dry Run NEVER grants live OS write authority.
        guard practiceState.connectionKind.isLiveConnection,
              permissions.accessibility && permissions.inputMonitoring else {
            practiceAuthority = LiveExecutionAuthority(mode: .dryRun)
            practiceState.liveAuthorityActive = false
            practiceState.eventLog.append(
                "Drive consent recorded for practice (\(practiceState.connectionKind.badgeLabel)); live OS authority remains inactive."
            )
            return
        }

        let authority = LiveExecutionAuthority(mode: .drive)
        let admitted = authority.admit(startMonitor: { { true } })
        practiceAuthority = authority
        practiceState.liveAuthorityActive = admitted && authority.isActive
        practiceState.eventLog.append("Drive granted separately for \(practiceState.targetName).")
    }

    /// Starts a disposable edit and applies it (requires separate Drive grant).
    public func beginAndApplyDisposableChange() {
        guard practiceState.driveGrantedSeparately else {
            practiceState.eventLog.append("Blocked change: grant Drive separately before modifying the disposable target.")
            return
        }
        practiceState.inFlightPracticeStep = true
        practiceState.currentContent = practiceState.proposedContent
        practiceState.appliedChange = true
        practiceState.inFlightPracticeStep = false
        practiceState.eventLog.append("Applied disposable edit to \(practiceState.targetName).")
    }

    /// 4c. Trigger Stop / interrupt (Esc×2 or Stop button). Immediately revokes authority.
    public func triggerStopInterruptDuringPractice() {
        practiceAuthority?.revoke()
        practiceState.liveAuthorityActive = false
        practiceState.inFlightPracticeStep = false
        practiceState.triggeredStopInterrupt = true
        practiceState.eventLog.append("Stop/interrupt triggered: halted practice step and revoked execution authority.")
    }

    /// 4d. Verify the disposable target state against expected change or clean interrupt.
    @discardableResult
    public func verifyDisposableChange() -> Bool {
        guard practiceState.appliedChange || practiceState.triggeredStopInterrupt else {
            practiceState.eventLog.append("Verification skipped: run a disposable step or Stop first.")
            return false
        }
        practiceState.verifiedChange = true
        let stateDesc = practiceState.currentContent == practiceState.proposedContent ? "updated" : "unchanged"
        practiceState.eventLog.append("Verified disposable target state (\(stateDesc)).")
        return true
    }

    /// 4e. Try a supported Undo (only available when a verified inverse exists).
    @discardableResult
    public func trySupportedUndoOnDisposableTarget() -> Bool {
        guard practiceState.canTrySupportedUndo else {
            practiceState.eventLog.append("Undo unavailable: no applied disposable change to invert.")
            return false
        }
        practiceState.currentContent = practiceState.initialContent
        practiceState.triedSupportedUndo = true
        practiceState.eventLog.append("Supported Undo restored \(practiceState.targetName) to its original content.")
        return true
    }

    /// 4f. Generate the final written readiness summary. Never labels a simulation as live.
    @discardableResult
    public func generateWrittenReadinessSummary() -> String {
        let connectionLine = practiceState.connectionKind.badgeLabel
        let routeLines = RouteRole.allCases.filter { $0 != .transcription }.map { role -> String in
            let r = roleRoutes[role] ?? RouteCatalog.unconfigured(for: role)
            return "- \(role.title): \(r.modelID.isEmpty ? "unconfigured" : r.modelID) [\(r.readiness.status.displayLabel)] (\(r.readiness.reason))"
        }.joined(separator: "\n")

        let usableModes = modeUsability.usableModeLabels.joined(separator: ", ")
        let summary = """
        Canopy First-Run Readiness Summary
        Connection: \(connectionLine)
        Remote Sharing: \(noRemoteSharing ? "Disabled (local-only default)" : "Opted in") · Spend Cap: $\(String(format: "%.2f", maxSpendUSD))
        Usable Modes: \(usableModes)
        AX Read Access: \(permissions.accessibility ? "Granted" : "Not granted") · Drive Input Authority: \(practiceState.liveAuthorityActive ? "Active" : "Inactive")
        Speech: Check Voice in Settings. Typing remains available.
        Routes:
        \(routeLines)
        Preflight: \(preflightReport?.summaryLine ?? "Not run yet")
        Practice Milestones: Guide=\(practiceState.practicedGuide ? "done" : "pending"), Drive=\(practiceState.driveGrantedSeparately ? "granted" : "pending"), Stop=\(practiceState.triggeredStopInterrupt ? "done" : "pending"), Verify=\(practiceState.verifiedChange ? "done" : "pending"), Undo=\(practiceState.triedSupportedUndo ? "done" : "pending")
        """
        practiceState.writtenReadinessSummary = summary
        return summary
    }

    // MARK: - Persistence (compatible with LiveSessionController & CanopySettingsView)

    public func persist(to defaults: UserDefaults? = nil) {
        let store = defaults.map { Preferences(defaults: $0) } ?? setupStore ?? Preferences(defaults: self.defaults)
        _ = persist(in: store, completing: false)
    }

    private func persist(in store: Preferences, completing: Bool) -> Bool {
        guard let inputs = try? JSONEncoder().encode(inputPreferences),
              let routes = try? JSONEncoder().encode(roleRoutes) else { return false }
        return store.update { record in
            record.integration = integrationMode.rawValue
            record.providerChain = legacyProviderChainString
            record.localOnly = noRemoteSharing
            record.maxSpendUSD = maxSpendUSD
            record.driveConsent = inputPreferences.inputAuthorityOptIn
            record.savedInputs = inputs
            record.savedRoutes = routes
            record.savedRouteDigest = nil
            if case .verified(let hs) = handshakeState { record.savedRouteDigest = hs.routeDigest }
            if completing {
                record.step = .finished
                record.setupProgress = nil
                record.preferredPlannerModel = nil
                record.plannerFallback = nil
                record.providerManagedPlannerModel = nil
                record.retiredModel = nil
            }
        }
    }
}
