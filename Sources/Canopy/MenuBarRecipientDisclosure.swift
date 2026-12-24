import CanopyBrainClient
import Foundation

/// Concise, truthful data-recipient and sharing summary for the Mac menu-bar popover.
/// Built from authoritative session state and existing diagnostic recipient types
/// without polling permissions, reading Keychain/secrets, opening network connections,
/// inferring sharing-off from free-form text, or exposing endpoints or raw identifiers.
public struct MenuBarRecipientDisclosure: Equatable, Sendable {
    public enum Tone: Equatable, Sendable {
        case neutral
        case local
        case active
        case caution
    }

    public let headline: String
    public let plannerLabel: String
    public let fallbackLabel: String?
    public let voiceLabel: String
    public let windowLabel: String
    public let footnote: String?
    public let tone: Tone
    public let accessibilitySummary: String

    public init(
        headline: String,
        plannerLabel: String,
        fallbackLabel: String? = nil,
        voiceLabel: String,
        windowLabel: String,
        footnote: String? = nil,
        tone: Tone = .caution,
        accessibilitySummary: String
    ) {
        self.headline = headline
        self.plannerLabel = plannerLabel
        self.fallbackLabel = fallbackLabel
        self.voiceLabel = voiceLabel
        self.windowLabel = windowLabel
        self.footnote = footnote
        self.tone = tone
        self.accessibilitySummary = accessibilitySummary
    }

    /// Fail-closed default used when no session snapshot is supplied.
    public static let unavailable = MenuBarRecipientDisclosure(
        headline: "Recipients unknown",
        plannerLabel: "Not provided to this popover",
        fallbackLabel: nil,
        voiceLabel: "Unknown",
        windowLabel: "Unknown",
        footnote: "Open Diagnostics for current recipient and sharing details.",
        tone: .caution,
        accessibilitySummary: "Data recipients unknown. Open Diagnostics for current recipient and sharing details."
    )

    private static let neutralPermissions = PermissionSnapshot(
        screenRecording: false,
        accessibility: false,
        microphone: false,
        inputMonitoring: false
    )

    @MainActor
    static func from(
        liveSession: LiveSessionController,
        defaults: UserDefaults = .standard
    ) -> MenuBarRecipientDisclosure {
        let target = liveSession.diagnosticTarget
        let integrationRaw = defaults.string(forKey: "canopy.integrationMode")
        let integration = target == .external
            ? BrainIntegrationMode.externalAgentUsesCanopy
            : (integrationRaw.flatMap(BrainIntegrationMode.init(rawValue:)) ?? .canopyUsesPlanner)
        let providerChain = defaults.string(forKey: "canopy.providerChain") ?? ""

        let planner = resolvePlannerRecipient(
            integrationMode: integration,
            connectionState: liveSession.connectionState,
            isRunning: liveSession.isRunning,
            plannerModelStatus: liveSession.plannerModelStatus,
            preferredPlannerModel: liveSession.preferredPlannerModel,
            providerChain: providerChain,
            connectedProviders: liveSession.connectedProviders
        )
        let fallback = liveSession.plannerFallback.map {
            recipient(routeID: $0.routeID, role: .planning)
        }

        let speech = liveSession.speechRecipient

        // Never pass free-form status text here: a reply mentioning "target changed"
        // or "held" must not be inferred as sharing being off without a confirmed hold.
        let input = CanopyDiagnosticInput(
            integrationMode: integration,
            activeMode: liveSession.activeMode,
            connectionState: liveSession.connectionState,
            isRunning: liveSession.isRunning,
            permissions: neutralPermissions,
            plannerRecipient: planner,
            plannerFallbackRecipient: fallback,
            speechRecipient: speech,
            microphoneEnabled: liveSession.micEnabled || liveSession.reviewedVoice.activity == .listening,
            microphoneStreaming: liveSession.isLiveStreaming || liveSession.reviewedVoice.activity == .listening,
            windowSharingEnabled: liveSession.screenCaptureEnabled,
            target: target,
            localOnly: Preferences.localOnly(defaults),
            driveConsent: defaults.bool(forKey: "canopy.driveConsent"),
            unresolvedEffectCount: liveSession.unresolvedActions.count,
            statusText: "",
            plannerStatusText: ""
        )
        let configured = liveSession.preferredPlannerModel.map { [$0.providerSpec] }
            ?? providerChain.split(separator: ",").map(String.init)
        let routes = liveSession.connectedProviders.isEmpty ? configured : liveSession.connectedProviders
        return from(input: input, providers: routes)
    }

    static func from(
        input: CanopyDiagnosticInput,
        providers: [String] = [],
        confirmedWindowHold: Bool = false
    ) -> MenuBarRecipientDisclosure {
        var sanitized = input
        sanitized.statusText = ""
        sanitized.plannerStatusText = ""
        return from(
            snapshot: CanopyDiagnosticsModel.snapshot(input: sanitized),
            providers: providers,
            confirmedWindowHold: confirmedWindowHold
        )
    }

    static func from(
        snapshot: CanopyDiagnosticSnapshot,
        providers: [String] = [],
        confirmedWindowHold: Bool = false
    ) -> MenuBarRecipientDisclosure {
        let isExternal = snapshot.integrationMode == .externalAgentUsesCanopy
            || snapshot.plannerRecipient == .external
        let effectivePlannerRecipient: CanopyDiagnosticRecipient = isExternal ? .external : snapshot.plannerRecipient
        let planner = shortTitle(effectivePlannerRecipient)
        var others: [CanopyDiagnosticRecipient] = []
        if !isExternal {
            let recipients = providers.map { spec in
                PlannerModelSelection(providerSpec: spec).map { recipient(routeID: $0.routeID, role: .planning) }
                    ?? .unknown
            }
            for company in recipients + [snapshot.plannerFallbackRecipient].compactMap({ $0 })
                where company != effectivePlannerRecipient && !others.contains(company) {
                others.append(company)
            }
        }
        let fallbackLabel = others.isEmpty ? nil : "Fallback: " + others.map(shortTitle).joined(separator: ", ")

        // Treat `.held` as unverified unless a caller explicitly confirms the capture hold.
        let effectiveWindowCapture: CanopyDiagnosticCapture =
            (snapshot.windowCapture == .held && !confirmedWindowHold)
            ? .enabled
            : snapshot.windowCapture

        let voice = voiceLabel(
            capture: snapshot.microphoneCapture,
            recipient: snapshot.speechRecipient
        )
        let window = windowLabel(
            capture: effectiveWindowCapture,
            recipient: effectivePlannerRecipient
        )
        let (headline, tone) = headlineAndTone(
            snapshot: snapshot,
            windowCapture: effectiveWindowCapture,
            isExternal: isExternal,
            planner: planner
        )
        let footnote = footnoteText(snapshot: snapshot, isExternal: isExternal)

        var parts = [headline, "Planner: \(planner)"]
        if let fallbackLabel { parts.append(fallbackLabel) }
        parts.append("Voice: \(voice)")
        parts.append("Window: \(window)")
        if let footnote { parts.append(footnote) }

        return MenuBarRecipientDisclosure(
            headline: headline,
            plannerLabel: planner,
            fallbackLabel: fallbackLabel,
            voiceLabel: voice,
            windowLabel: window,
            footnote: footnote,
            tone: tone,
            accessibilitySummary: parts.joined(separator: ". ")
        )
    }

    /// Resolves the planner recipient from authoritative active route state while
    /// connected or running, falling back to `.unknown` instead of reading mutable
    /// defaults when the active route cannot be confirmed.
    static func resolvePlannerRecipient(
        integrationMode: BrainIntegrationMode,
        connectionState: BrainConnectionState,
        isRunning: Bool,
        plannerModelStatus: String?,
        preferredPlannerModel: PlannerModelSelection?,
        providerChain: String,
        connectedProviders: [String]? = nil
    ) -> CanopyDiagnosticRecipient {
        if integrationMode == .externalAgentUsesCanopy {
            return .external
        }
        if connectionState == .connected && connectedProviders?.isEmpty == true { return .noModel }
        if connectionState == .connected || isRunning {
            if let activeSpec = activeProviderSpec(from: plannerModelStatus),
               let selection = PlannerModelSelection(providerSpec: activeSpec)
            {
                return recipient(routeID: selection.routeID, role: .planning)
            }
            return .unknown
        }
        if let preferredPlannerModel {
            return recipient(routeID: preferredPlannerModel.routeID, role: .planning)
        }
        let first = providerChain.split(separator: ",").first.map(String.init) ?? ""
        if first.isEmpty { return .noModel }
        return PlannerModelSelection(providerSpec: first)
            .map { recipient(routeID: $0.routeID, role: .planning) } ?? .unknown
    }

    static func activeProviderSpec(from plannerModelStatus: String?) -> String? {
        guard let status = plannerModelStatus else { return nil }
        if status.hasPrefix("Active: ") {
            let spec = String(status.dropFirst("Active: ".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return spec.isEmpty ? nil : spec
        }
        if status.hasPrefix("Last used: ") {
            let rest = status.dropFirst("Last used: ".count)
            let spec = rest.components(separatedBy: " · Selected:").first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return spec.isEmpty ? nil : spec
        }
        return nil
    }

    static func shortTitle(_ recipient: CanopyDiagnosticRecipient) -> String {
        switch recipient {
        case .unavailable: "None configured"
        case .external: "External agent (unknown)"
        case .noModel: "No model · direct commands only"
        case .localRuntime: "This Mac (local runtime)"
        case .appleSpeech: "This Mac (Apple Speech)"
        case .localWhisper: "This Mac (whisper-cli)"
        case .openAI: "OpenAI"
        case .googleGemini: "Google Gemini"
        case .anthropic: "Anthropic"
        case .openRouter: "OpenRouter (downstream host)"
        case .codex: "OpenAI Codex (local client)"
        case .antigravity: "Google Antigravity (local client)"
        case .grok: "xAI Grok (local client)"
        case .unknown: "Unknown / custom (unverified)"
        }
    }

    private static func recipient(
        routeID: String,
        role: RouteRole
    ) -> CanopyDiagnosticRecipient {
        switch routeID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "fake": .noModel
        case "local": role == .transcription ? .localWhisper : .localRuntime
        case "ollama", "lmstudio": .localRuntime
        case "openai": .openAI
        case "gemini": .googleGemini
        case "anthropic": .anthropic
        case "openrouter": .openRouter
        case "codex-acp", "codex-app-server": .codex
        case "antigravity-acp": .antigravity
        case "grok-acp": .grok
        default: .unknown
        }
    }

    /// Resolves the speech-to-text recipient for the popover.
    /// While the microphone is enabled or streaming, only a live route confirmed
    /// by the Brain is trusted; missing confirmation fails closed to `.unknown`
    /// so env-configured cloud STT (such as `CANOPY_STT=openai`) is never labeled local.
    static func resolveSpeechRecipient(
        liveRouteReportedByBrain: String?,
        savedRouteSpec: String?,
        microphoneActive: Bool
    ) -> CanopyDiagnosticRecipient {
        if let liveRoute = liveRouteReportedByBrain?.trimmingCharacters(in: .whitespacesAndNewlines),
           !liveRoute.isEmpty
        {
            return PlannerModelSelection(providerSpec: liveRoute)
                .map { recipient(routeID: $0.routeID, role: .transcription) } ?? .unknown
        }
        if microphoneActive {
            return .unknown
        }
        guard let saved = savedRouteSpec?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return .unknown
        }
        if saved.isEmpty {
            return .unavailable
        }
        return PlannerModelSelection(providerSpec: saved)
            .map { recipient(routeID: $0.routeID, role: .transcription) } ?? .unknown
    }

    private static func voiceLabel(
        capture: CanopyDiagnosticCapture,
        recipient: CanopyDiagnosticRecipient
    ) -> String {
        let name = shortTitle(recipient)
        switch capture {
        case .off:
            return "Off"
        case .enabled:
            return "On · not streaming → \(name)"
        case .active:
            if recipient == .openAI {
                return "Streaming → OpenAI (pre-wake-word)"
            }
            return "Streaming → \(name)"
        case .held:
            return "Held → \(name)"
        case .unknown:
            return "Unknown state → \(name)"
        }
    }

    private static func windowLabel(
        capture: CanopyDiagnosticCapture,
        recipient: CanopyDiagnosticRecipient
    ) -> String {
        switch capture {
        case .off:
            return "Off"
        case .held:
            return "Held · none shared"
        case .enabled:
            return "On · frame state unknown → \(shortTitle(recipient))"
        case .active:
            return "Active → \(shortTitle(recipient))"
        case .unknown:
            return "Unknown state"
        }
    }

    private static func headlineAndTone(
        snapshot: CanopyDiagnosticSnapshot,
        windowCapture: CanopyDiagnosticCapture,
        isExternal: Bool,
        planner: String
    ) -> (String, Tone) {
        if isExternal {
            return ("External agent · recipient unknown", .caution)
        }
        if snapshot.plannerRecipient == .unknown {
            return ("Recipient unverified", .caution)
        }
        if snapshot.plannerRecipient == .unavailable {
            return ("No planner configured", .caution)
        }
        if snapshot.localOnly && snapshot.plannerRecipient.isRemote {
            return ("Blocked by Local-only", .caution)
        }
        if snapshot.microphoneCapture == .unknown || windowCapture == .unknown {
            return ("Sharing state unknown", .caution)
        }
        if snapshot.microphoneCapture == .active {
            let speech = shortTitle(snapshot.speechRecipient)
            if snapshot.speechRecipient == .unknown
                || snapshot.speechRecipient == .unavailable
                || snapshot.speechRecipient == .external
            {
                return ("Audio streaming · recipient unverified", .caution)
            }
            if snapshot.speechRecipient.isRemote {
                return ("Audio streaming → \(speech)", .active)
            }
            return ("Audio streaming · \(speech)", .local)
        }
        if windowCapture == .enabled {
            if snapshot.plannerRecipient == .noModel {
                return ("Window on · direct commands only", .local)
            }
            return ("Window on · frame unverified", snapshot.plannerRecipient.isRemote ? .caution : .local)
        }
        if windowCapture == .held {
            return ("Window held · none shared", .neutral)
        }
        if snapshot.microphoneCapture == .enabled {
            let tone: Tone = (snapshot.speechRecipient == .localWhisper || snapshot.speechRecipient == .noModel)
                ? .local
                : .caution
            return ("Mic on · not streaming", tone)
        }
        if snapshot.isRunning {
            if snapshot.plannerRecipient == .noModel {
                return ("Direct command running", .local)
            }
            if snapshot.plannerRecipient.isRemote {
                return ("May send to \(planner)", .active)
            }
            return ("Local · \(planner)", .local)
        }
        if snapshot.plannerRecipient == .noModel {
            return ("No model · direct commands only", .local)
        }
        if snapshot.plannerRecipient.isRemote {
            return ("Ready · shares when you ask", .neutral)
        }
        return ("Local · \(planner)", .local)
    }

    private static func footnoteText(
        snapshot: CanopyDiagnosticSnapshot,
        isExternal: Bool
    ) -> String? {
        if isExternal {
            return "External agent recipients are outside Canopy’s visibility."
        }
        if snapshot.localOnly && snapshot.plannerRecipient.isRemote {
            return "Local-only privacy mode blocks this remote planner route."
        }
        if snapshot.localOnly {
            return "Local-only blocks cloud fallbacks and remote STT in planner path."
        }
        if snapshot.activeMode == .dryRun && snapshot.plannerRecipient.isRemote {
            return "Dry run can still send typed goals to the hosted planner."
        }
        if snapshot.microphoneCapture == .active && snapshot.speechRecipient == .unknown {
            return "Active voice recipient is not confirmed by the Brain."
        }
        return nil
    }
}
