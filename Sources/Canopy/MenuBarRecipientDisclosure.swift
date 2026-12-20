import CanopyBrainClient
import Foundation

/// Concise, truthful data-recipient and sharing summary for the Mac menu-bar popover.
/// Built from existing diagnostic snapshot types without polling permissions,
/// reading Keychain/secrets, opening network connections, or exposing endpoints
/// or raw identifiers.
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
        let snapshot = CanopyDiagnosticsModel.snapshot(
            liveSession: liveSession,
            defaults: defaults,
            permissions: neutralPermissions
        )
        return from(snapshot: snapshot)
    }

    static func from(input: CanopyDiagnosticInput) -> MenuBarRecipientDisclosure {
        from(snapshot: CanopyDiagnosticsModel.snapshot(input: input))
    }

    static func from(snapshot: CanopyDiagnosticSnapshot) -> MenuBarRecipientDisclosure {
        let isExternal = snapshot.integrationMode == .externalAgentUsesCanopy
            || snapshot.plannerRecipient == .external
        let effectivePlannerRecipient: CanopyDiagnosticRecipient = isExternal ? .external : snapshot.plannerRecipient
        let planner = shortTitle(effectivePlannerRecipient)
        let fallbackLabel: String? = if !isExternal,
            let fallback = snapshot.plannerFallbackRecipient,
            fallback != snapshot.plannerRecipient
        {
            "Fallback: \(shortTitle(fallback))"
        } else {
            nil
        }

        let voice = voiceLabel(
            capture: snapshot.microphoneCapture,
            recipient: snapshot.speechRecipient
        )
        let window = windowLabel(
            capture: snapshot.windowCapture,
            recipient: effectivePlannerRecipient
        )
        let (headline, tone) = headlineAndTone(snapshot: snapshot, isExternal: isExternal, planner: planner)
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

    static func shortTitle(_ recipient: CanopyDiagnosticRecipient) -> String {
        switch recipient {
        case .unavailable: "None configured"
        case .external: "External agent (unknown)"
        case .demo: "Offline simulation (no network)"
        case .localRuntime: "This Mac (local runtime)"
        case .localWhisper: "This Mac (whisper-cli)"
        case .openAI: "OpenAI"
        case .googleGemini: "Google Gemini"
        case .anthropic: "Anthropic"
        case .openRouter: "OpenRouter (downstream host)"
        case .codex: "OpenAI Codex (local client)"
        case .antigravity: "Antigravity (local client)"
        case .grok: "Grok (local client)"
        case .unknown: "Unknown / custom (unverified)"
        }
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
        if snapshot.microphoneCapture == .unknown || snapshot.windowCapture == .unknown {
            return ("Sharing state unknown", .caution)
        }
        if snapshot.microphoneCapture == .active {
            let speech = shortTitle(snapshot.speechRecipient)
            if snapshot.speechRecipient.isRemote {
                return ("Audio streaming → \(speech)", .active)
            }
            return ("Audio streaming · \(speech)", .local)
        }
        if snapshot.windowCapture == .enabled {
            if snapshot.plannerRecipient == .demo {
                return ("Window on · offline sim", .local)
            }
            return ("Window on · frame unverified", snapshot.plannerRecipient.isRemote ? .caution : .local)
        }
        if snapshot.windowCapture == .held {
            return ("Window held · none shared", .neutral)
        }
        if snapshot.microphoneCapture == .enabled {
            return ("Mic on · not streaming", snapshot.speechRecipient.isRemote ? .caution : .local)
        }
        if snapshot.isRunning {
            if snapshot.plannerRecipient == .demo {
                return ("Offline simulation running", .local)
            }
            if snapshot.plannerRecipient.isRemote {
                return ("May send to \(planner)", .active)
            }
            return ("Local · \(planner)", .local)
        }
        if snapshot.plannerRecipient == .demo {
            return ("Offline · no external recipient", .local)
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
        return nil
    }
}
