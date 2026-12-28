import CanopyBrainClient
import Foundation

enum CanopyDiagnosticRecipient: String, Equatable, Sendable {
    case unavailable
    case external
    case noModel
    case localRuntime = "local_runtime"
    case appleSpeech = "apple_speech"
    case localWhisper = "local_whisper"
    case openAI = "openai"
    case googleGemini = "google_gemini"
    case anthropic
    case openRouter = "openrouter"
    case codex
    case antigravity
    case grok
    case unknown

    var title: String {
        switch self {
        case .unavailable: "No recipient configured"
        case .external: "External agent · recipient not visible to Canopy"
        case .noModel: "No model · direct commands only"
        case .localRuntime: "This Mac · configured local runtime"
        case .appleSpeech: "This Mac · Apple Speech"
        case .localWhisper: "This Mac · Whisper"
        case .openAI: "OpenAI"
        case .googleGemini: "Google Gemini"
        case .anthropic: "Anthropic"
        case .openRouter: "OpenRouter and its downstream model host"
        case .codex: "OpenAI Codex through the configured local client"
        case .antigravity: "Antigravity through the configured local client"
        case .grok: "Grok through the configured local client"
        case .unknown: "Unknown or custom route · recipient not verified"
        }
    }

    var isRemote: Bool {
        switch self {
        case .openAI, .googleGemini, .anthropic, .openRouter, .codex, .antigravity, .grok:
            true
        case .unavailable, .external, .noModel, .localRuntime, .localWhisper, .appleSpeech, .unknown:
            false
        }
    }
}

enum CanopyDiagnosticCapture: String, Equatable, Sendable {
    case off
    case enabled
    case active
    case held
    case unknown
}

enum CanopyDiagnosticIssue: String, Equatable, Hashable, Sendable {
    case unresolvedEffects = "unresolved_effects"
    case accessibility
    case screenRecording = "screen_recording"
    case microphone
    case inputMonitoring = "input_monitoring"
    case driveConsent = "drive_consent"
    case plannerKey = "planner_key"
    case speechKey = "speech_key"
    case plannerRoute = "planner_route"
    case speechRoute = "speech_route"
    case connection
    case ambiguousTarget = "ambiguous_target"
    case shortcutUnavailable = "shortcut_unavailable"
    case unknownFailure = "unknown_failure"

    var title: String {
        switch self {
        case .unresolvedEffects: "Unresolved desktop effects"
        case .accessibility: "Accessibility is not granted"
        case .screenRecording: "Screen Recording is not granted"
        case .microphone: "Microphone is not granted"
        case .inputMonitoring: "Input Monitoring is unavailable"
        case .driveConsent: "Pip may not use your pointer and keyboard yet"
        case .plannerKey: "Planner credentials need attention"
        case .speechKey: "Transcription credentials need attention"
        case .plannerRoute: "Planner route needs review"
        case .speechRoute: "Transcription route needs review"
        case .connection: "Canopy Brain connection failed"
        case .ambiguousTarget: "The app or window target is unresolved"
        case .shortcutUnavailable: "Global assistant shortcut is unavailable"
        case .unknownFailure: "The available failure detail is not classified"
        }
    }

    var remedy: String {
        switch self {
        case .unresolvedEffects:
            "A desktop change may already have occurred. Do not retry automatically. Inspect the target app and History; only eligible window geometry has a supported Undo."
        case .accessibility:
            "Open Setup > Permissions and press Allow. \(CanopyPermission.accessibility.allowStep) If it is already allowed, that entry may belong to an older build: remove it and press Allow again."
        case .screenRecording:
            "Turn window sharing off, or allow the running Canopy.app in Privacy & Security > \(CanopyPermission.screenRecording.settingsName). Return to Canopy and explicitly enable sharing again."
        case .microphone:
            "Keep the microphone off and use typed input, or allow Canopy in Privacy & Security > Microphone. Permission alone does not start recording."
        case .inputMonitoring:
            "Use Guide, or allow Canopy in Privacy & Security > Input Monitoring before trying Act again. Stop and verify that no input remains held."
        case .driveConsent:
            "Choose Guide, or start a task in Act and press Allow when Pip asks. This is separate from Accessibility."
        case .plannerKey:
            "Open Settings > API Keys and configure the credential required by the selected planner, or choose an available local model. Keep credentials out of support reports."
        case .speechKey:
            "Check Voice in Settings or keep typing. Local speech requires no API key."
        case .plannerRoute:
            "Review the selected planner and fallback in Settings. If the route changed, approve a fresh route handshake. With Local-only on, choose a local route instead."
        case .speechRoute:
            "Choose a configured transcription route in Setup > Voice, or turn the microphone off and use typed input."
        case .connection:
            "Check Start local Canopy Brain automatically, stop the session, and retry. If it still fails, inspect the local brain installation and selected route. This panel ran no connection test."
        case .ambiguousTarget:
            "Bring one intended, non-secure window to the front, distinguish duplicate windows, and try again. Canopy will not substitute another app or fall back to full-screen capture."
        case .shortcutUnavailable:
            "The selected global assistant shortcut could not be registered (often used by macOS Input Sources or another app). Choose another shortcut from the Canopy menu bar item → Shortcut, or check System Settings > Keyboard > Keyboard Shortcuts > Input Sources. You can still open Canopy from the menu bar or Dock."
        case .unknownFailure:
            "Stop and inspect the current target and route before retrying. Copy the allowlisted support report if the problem persists; no raw failure text is included."
        }
    }

    fileprivate var priority: Int {
        switch self {
        case .unresolvedEffects: 0
        case .accessibility: 1
        case .screenRecording: 2
        case .microphone: 3
        case .inputMonitoring: 4
        case .driveConsent: 5
        case .plannerKey: 6
        case .speechKey: 7
        case .plannerRoute: 8
        case .speechRoute: 9
        case .connection: 10
        case .ambiguousTarget: 11
        case .shortcutUnavailable: 12
        case .unknownFailure: 13
        }
    }
}

enum CanopyDiagnosticTarget: Equatable, Sendable {
    case unknown, external, submitted(String), bound(String)

    static func current(bound: DesktopTarget?, observed: DesktopTarget?) -> Self {
        guard let bound, bound.window != nil, bound == observed else { return .unknown }
        return .bound(bound.bundle)
    }
}

/// Privacy-safe, value-equatable production timing metric for the Diagnostics surface.
/// Holds only bounded numeric percentiles, counts, and fixed stage/clock labels — never content.
struct CanopyDiagnosticTimingMetric: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let stage: TelemetryTimingStage
    let clockOrigin: String
    let p50Ms: Double?
    let p95Ms: Double?
    let budgetMs: Double?
    let strictBudget: Bool
    let sampleCount: Int
    let missingCount: Int

    var hasMeasurements: Bool {
        sampleCount > 0 && (p50Ms != nil || p95Ms != nil)
    }

    var withinBudget: Bool? {
        guard let p95Ms, let budgetMs else { return nil }
        return strictBudget ? p95Ms < budgetMs : p95Ms <= budgetMs
    }

    var summary: String {
        TelemetryClockSample(
            label: label,
            route: "this Mac",
            p50Ms: p50Ms,
            p95Ms: p95Ms,
            budgetMs: budgetMs,
            strictBudget: strictBudget,
            stage: stage,
            clockOrigin: clockOrigin,
            sampleCount: sampleCount,
            missingCount: missingCount
        ).diagnosticSummary
    }

    init(
        id: String,
        label: String,
        stage: TelemetryTimingStage,
        clockOrigin: String = ProductionTimingLedger.macUptimeClockOrigin,
        p50Ms: Double?,
        p95Ms: Double?,
        budgetMs: Double? = nil,
        strictBudget: Bool = false,
        sampleCount: Int,
        missingCount: Int = 0
    ) {
        self.id = id
        self.label = label
        self.stage = stage
        self.clockOrigin = clockOrigin
        self.p50Ms = p50Ms
        self.p95Ms = p95Ms
        self.budgetMs = budgetMs
        self.strictBudget = strictBudget
        self.sampleCount = sampleCount
        self.missingCount = missingCount
    }

    init(id: String, sample: TelemetryClockSample) {
        self.id = id
        self.label = sample.label
        self.stage = sample.stage ?? .endToEnd
        self.clockOrigin = sample.clockOrigin ?? ProductionTimingLedger.macUptimeClockOrigin
        self.p50Ms = sample.p50Ms
        self.p95Ms = sample.p95Ms
        self.budgetMs = sample.budgetMs
        self.strictBudget = sample.strictBudget
        self.sampleCount = sample.sampleCount
        self.missingCount = sample.missingCount
    }
}

struct CanopyDiagnosticSnapshot: Equatable, Sendable {
    let integrationMode: BrainIntegrationMode
    let activeMode: BrainExecutionMode
    let connectionState: BrainConnectionState
    let isRunning: Bool
    let permissions: PermissionSnapshot
    let plannerRecipient: CanopyDiagnosticRecipient
    let plannerFallbackRecipient: CanopyDiagnosticRecipient?
    let speechRecipient: CanopyDiagnosticRecipient
    let microphoneCapture: CanopyDiagnosticCapture
    let windowCapture: CanopyDiagnosticCapture
    let target: CanopyDiagnosticTarget
    var targetApp: String? {
        if case .bound(let bundle) = target { return bundle }
        return nil
    }
    let localOnly: Bool
    let driveConsent: Bool
    let shortcut: CanopyShortcutReadiness?
    let unresolvedEffectCount: Int
    let issues: [CanopyDiagnosticIssue]
    let timingMetrics: [CanopyDiagnosticTimingMetric]
    let timingClockOrigin: String
    let timingCapacity: Int
    let timingClockMismatches: Int
    let timingOutOfOrder: Int

    var targetTitle: String {
        switch target {
        case .external: "Not exposed for an external-agent session"
        case .submitted(let bundle): "Submitted · \(bundle) (unconfirmed)"
        case .bound(let bundle): "Bound · \(bundle)"
        case .unknown: "Unknown · no confirmed app target"
        }
    }

    var microphoneCaptureTitle: String {
        switch microphoneCapture {
        case .off: "Off"
        case .enabled: "Enabled · audio streaming has not started"
        case .active: "Active · microphone audio is being captured"
        case .held: "Held"
        case .unknown: "Unknown · inconsistent session state"
        }
    }

    var windowCaptureTitle: String {
        switch windowCapture {
        case .off: "Off"
        case .enabled: "Enabled · latest successful frame state is not exposed"
        case .active: "Active"
        case .held: "Held · no eligible window image is being shared"
        case .unknown: "Unknown · inconsistent session state"
        }
    }

    var windowRecipientTitle: String {
        switch windowCapture {
        case .off: "No recipient · window sharing is off"
        case .held: "No current image recipient · capture is held"
        case .enabled, .active: plannerRecipient.title
        case .unknown: "Unknown · window capture state is inconsistent"
        }
    }

    var supportReport: String {
        let targetState = switch integrationMode {
        case .externalAgentUsesCanopy: "external"
        case .canopyUsesPlanner: targetApp == nil ? "unknown" : "known"
        }
        let issueField = issues.isEmpty ? "none" : issues.map(\.rawValue).joined(separator: ",")
        return [
            "Canopy Support Report",
            "schema_version=1",
            "privacy=allowlist_only",
            "integration=\(integrationMode.rawValue)",
            "mode=\(activeMode.rawValue)",
            "task_state=\(isRunning ? "running" : "idle")",
            "connection=\(connectionState.rawValue)",
            "planner_recipient=\(plannerRecipient.rawValue)",
            "planner_fallback_recipient=\(plannerFallbackRecipient?.rawValue ?? "none")",
            "stt_recipient=\(speechRecipient.rawValue)",
            "microphone_capture=\(microphoneCapture.rawValue)",
            "window_capture=\(windowCapture.rawValue)",
            "app_target=\(targetState)",
            "accessibility=\(Self.grantField(permissions.accessibility))",
            "screen_recording=\(Self.grantField(permissions.screenRecording))",
            "microphone_permission=\(Self.grantField(permissions.microphone))",
            "input_monitoring=\(Self.grantField(permissions.inputMonitoring))",
            "camera_permission=\(Self.grantField(permissions.camera))",
            "local_only=\(localOnly)",
            "drive_consent=\(driveConsent)",
            "unresolved_effects=\(unresolvedEffectCount)",
            "issues=\(issueField)",
            "excluded=free_text,goals,ax_content,paths,endpoints,app_identifiers,credentials,audio,images"
        ].joined(separator: "\n")
    }

    private static func grantField(_ granted: Bool) -> String {
        granted ? "granted" : "not_granted"
    }
}

struct CanopyDiagnosticInput {
    var integrationMode = BrainIntegrationMode.canopyUsesPlanner
    var activeMode = BrainExecutionMode.dryRun
    var connectionState = BrainConnectionState.disconnected
    var isRunning = false
    var permissions = PermissionSnapshot(
        screenRecording: false,
        accessibility: false,
        microphone: false,
        inputMonitoring: false
    )
    var plannerRecipient = CanopyDiagnosticRecipient.noModel
    var plannerFallbackRecipient: CanopyDiagnosticRecipient?
    var speechRecipient = CanopyDiagnosticRecipient.localWhisper
    var microphoneEnabled = false
    var microphoneStreaming = false
    var windowSharingEnabled = false
    var target: CanopyDiagnosticTarget = .unknown
    var localOnly = false
    var driveConsent = false
    var shortcut: CanopyShortcutReadiness?
    var unresolvedEffectCount = 0
    var statusText = ""
    var plannerStatusText = ""
    var timingMetrics: [CanopyDiagnosticTimingMetric] = []
    var timingClockOrigin: String = ProductionTimingLedger.macUptimeClockOrigin
    var timingCapacity: Int = ResponseTiming.limit
    var timingClockMismatches: Int = 0
    var timingOutOfOrder: Int = 0
}

enum CanopyDiagnosticsModel {
    @MainActor
    static func snapshot(
        liveSession: LiveSessionController,
        defaults: UserDefaults = .standard,
        permissions: PermissionSnapshot,
        shortcut: CanopyShortcutReadiness? = nil
    ) -> CanopyDiagnosticSnapshot {
        let integrationRaw = defaults.string(forKey: "canopy.integrationMode")
        let target = liveSession.diagnosticTarget
        let integration = target == .external ? BrainIntegrationMode.externalAgentUsesCanopy :
            (integrationRaw.flatMap(BrainIntegrationMode.init(rawValue:)) ?? .canopyUsesPlanner)
        let planner: CanopyDiagnosticRecipient
        if integration == .externalAgentUsesCanopy {
            planner = .external
        } else if liveSession.connectionState == .connected && liveSession.connectedProviders.isEmpty {
            planner = .noModel
        } else if let selected = liveSession.preferredPlannerModel {
            planner = recipient(routeID: selected.routeID, role: .planning)
        } else {
            let chain = defaults.string(forKey: "canopy.providerChain") ?? ""
            let first = chain.split(separator: ",").first.map(String.init) ?? ""
            planner = first.isEmpty ? .noModel : PlannerModelSelection(providerSpec: first)
                .map { recipient(routeID: $0.routeID, role: .planning) } ?? .unknown
        }
        let fallback = liveSession.plannerFallback.map {
            recipient(routeID: $0.routeID, role: .planning)
        }
        let plannerStatus = liveSession.plannerModelStatus.flatMap { status in
            ["Active:", "Selected:", "Last used:", "Switch pending:"].contains {
                status.hasPrefix($0)
            } ? nil : status
        }
        return snapshot(input: CanopyDiagnosticInput(
            integrationMode: integration,
            activeMode: liveSession.activeMode,
            connectionState: liveSession.connectionState,
            isRunning: liveSession.isRunning,
            permissions: permissions,
            plannerRecipient: planner,
            plannerFallbackRecipient: fallback,
            speechRecipient: liveSession.speechRecipient,
            microphoneEnabled: liveSession.micEnabled || liveSession.reviewedVoice.activity == .listening,
            microphoneStreaming: liveSession.isLiveStreaming || liveSession.reviewedVoice.activity == .listening,
            windowSharingEnabled: liveSession.screenCaptureEnabled,
            target: target,
            localOnly: Preferences.localOnly(defaults),
            driveConsent: defaults.bool(forKey: "canopy.driveConsent"),
            shortcut: shortcut,
            unresolvedEffectCount: liveSession.unresolvedActions.count,
            statusText: [liveSession.statusLine, liveSession.plannerCatalogStatus]
                .compactMap { $0 }.joined(separator: "\n"),
            plannerStatusText: plannerStatus ?? "",
            timingMetrics: liveSession.responseTiming.diagnosticMetrics(),
            timingClockOrigin: ResponseTiming.clockOrigin,
            timingCapacity: ResponseTiming.limit,
            timingClockMismatches: liveSession.responseTiming.clockMismatchCount,
            timingOutOfOrder: liveSession.responseTiming.outOfOrderCount
        ))
    }

    static func snapshot(input: CanopyDiagnosticInput) -> CanopyDiagnosticSnapshot {
        let status = (input.statusText + "\n" + input.plannerStatusText).lowercased()
        let target: CanopyDiagnosticTarget
        if input.integrationMode == .externalAgentUsesCanopy {
            target = .external
        } else {
            switch input.target {
            case .bound(let id): target = safeBundleIdentifier(id).map(CanopyDiagnosticTarget.bound) ?? .unknown
            case .submitted(let id): target = safeBundleIdentifier(id).map(CanopyDiagnosticTarget.submitted) ?? .unknown
            case .unknown, .external: target = .unknown
            }
        }
        let captureHeld = input.windowSharingEnabled && containsAny(status, [
            "ambiguous", "secure control", "capture held", "observation held",
            "target changed", "target unavailable", "window missing"
        ])
        let microphoneCapture: CanopyDiagnosticCapture = switch (input.microphoneEnabled, input.microphoneStreaming) {
        case (false, false): .off
        case (true, true): .active
        case (true, false): .enabled
        case (false, true): .unknown
        }
        let windowCapture: CanopyDiagnosticCapture = if input.windowSharingEnabled {
            captureHeld ? .held : .enabled
        } else {
            .off
        }

        var issueSet = Set<CanopyDiagnosticIssue>()
        if input.unresolvedEffectCount > 0 || containsAny(status, [
            "may have occurred", "unresolved", "could not deliver verification",
            "dispatch uncertain", "unknown effect"
        ]) {
            issueSet.insert(.unresolvedEffects)
        }
        if (input.activeMode != .dryRun && !input.permissions.accessibility) ||
            containsAny(status, ["accessibility permission", "ax permission", "ax not trusted"]) {
            issueSet.insert(.accessibility)
        }
        if (input.windowSharingEnabled && !input.permissions.screenRecording) ||
            containsAny(status, ["screen recording permission"]) {
            issueSet.insert(.screenRecording)
        }
        if (input.microphoneEnabled && !input.permissions.microphone) ||
            containsAny(status, ["microphone permission", "microphone not authorized"]) {
            issueSet.insert(.microphone)
        }
        if input.activeMode == .drive && !input.driveConsent {
            issueSet.insert(.driveConsent)
        }
        if (input.activeMode == .drive && !input.permissions.inputMonitoring) ||
            containsAny(status, ["input monitoring", "input monitor"]) {
            issueSet.insert(.inputMonitoring)
        }

        let speechFailure = containsAny(status, ["voice", "speech", "transcri", "microphone"])
        if containsAny(status, [
            "api key", "api_key", "apikey", "keychain", "auth_required",
            "authentication", "not authenticated", "sign in", "unauthorized"
        ]) {
            issueSet.insert(speechFailure ? .speechKey : .plannerKey)
        }
        if containsAny(status, [
            "route", "provider", "planner model", "subscription", "local-only",
            "privacy settings block", "route digest", "model unavailable", "not configured"
        ]) {
            issueSet.insert(speechFailure ? .speechRoute : .plannerRoute)
        }
        if input.integrationMode == .canopyUsesPlanner &&
            (input.plannerRecipient == .unknown && input.isRunning ||
             input.localOnly && input.plannerRecipient.isRemote) {
            issueSet.insert(.plannerRoute)
        }
        if input.microphoneEnabled && [.unknown, .unavailable].contains(input.speechRecipient) {
            issueSet.insert(.speechRoute)
        }
        if containsAny(status, [
            "brain error", "brain unavailable", "brain is unavailable", "local brain",
            "could not connect", "cannot connect", "can't connect", "connection failed",
            "connection lost", "failed to connect", "disconnect", "websocket",
            "paired clients unavailable", "writer unavailable", "session no longer active"
        ]) {
            issueSet.insert(.connection)
        }
        if containsAny(status, [
            "ambiguous", "target changed", "target unavailable", "no target",
            "focus a supported app", "focus an accessible window", "secure control",
            "outside canopy", "window missing", "review target unavailable"
        ]) {
            issueSet.insert(.ambiguousTarget)
        }
        if input.shortcut?.status == "unavailable" {
            issueSet.insert(.shortcutUnavailable)
        }
        if containsAny(status, ["error", "failed", "unavailable"]), issueSet.isEmpty {
            issueSet.insert(.unknownFailure)
        }

        let issues = issueSet.sorted { $0.priority < $1.priority }
        return CanopyDiagnosticSnapshot(
            integrationMode: input.integrationMode,
            activeMode: input.activeMode,
            connectionState: input.connectionState,
            isRunning: input.isRunning,
            permissions: input.permissions,
            plannerRecipient: input.plannerRecipient,
            plannerFallbackRecipient: input.plannerFallbackRecipient,
            speechRecipient: input.speechRecipient,
            microphoneCapture: microphoneCapture,
            windowCapture: windowCapture,
            target: target,
            localOnly: input.localOnly,
            driveConsent: input.driveConsent,
            shortcut: input.shortcut,
            unresolvedEffectCount: max(0, input.unresolvedEffectCount),
            issues: issues,
            timingMetrics: input.timingMetrics,
            timingClockOrigin: input.timingClockOrigin,
            timingCapacity: max(1, input.timingCapacity),
            timingClockMismatches: max(0, input.timingClockMismatches),
            timingOutOfOrder: max(0, input.timingOutOfOrder)
        )
    }

    private static func recipient(
        routeID: String,
        role: RouteRole
    ) -> CanopyDiagnosticRecipient {
        switch ModelAccountCheck.canonicalRoute(routeID) {
        case "fake": .noModel
        case "local": role == .transcription ? .localWhisper : .localRuntime
        case "ollama", "lmstudio": .localRuntime
        case "openai": .openAI
        case "gemini": .googleGemini
        case "anthropic": .anthropic
        case "openrouter": .openRouter
        case "codex-app-server": .codex
        case "antigravity-acp": .antigravity
        case "grok-acp": .grok
        default: .unknown
        }
    }

    private static func safeBundleIdentifier(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, raw.count <= 160, raw.contains("."),
              !raw.hasPrefix("."), !raw.hasSuffix(".") else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        return raw.unicodeScalars.allSatisfy(allowed.contains) ? raw : nil
    }

    private static func containsAny(_ text: String, _ needles: [String]) -> Bool {
        needles.contains { text.contains($0) }
    }
}

extension LiveSessionController {
    var speechRecipient: CanopyDiagnosticRecipient {
        if micEnabled || isLiveStreaming {
            return confirmedVoice == nil ? .unknown : .localWhisper
        }
        guard let route = voiceChoice.reviewed else { return .unavailable }
        return route.selection.provider == .apple ? .appleSpeech : .localWhisper
    }
}
