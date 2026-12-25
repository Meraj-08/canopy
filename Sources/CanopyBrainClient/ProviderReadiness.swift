import CryptoKit
import Foundation

/// Functional roles configured independently during Canopy first-run setup.
public enum RouteRole: String, CaseIterable, Identifiable, Codable, Sendable {
    case transcription
    case planning
    case vision
    case verification

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .transcription: "Transcription"
        case .planning: "Planning"
        case .vision: "Vision"
        case .verification: "Verification"
        }
    }

    public var defaultExpectedData: [String] {
        switch self {
        case .transcription:
            ["Microphone PCM16 audio (only when Mic opted in)"]
        case .planning:
            ["Typed request", "Redacted AX summary (no secrets/passwords)"]
        case .vision:
            ["Cropped approved-window image (only when Screen Images opted in)"]
        case .verification:
            ["Post-action AX & window bounds snapshot"]
        }
    }
}

/// Explicit route readiness badges required by Section 5.
public enum ReadinessStatus: String, CaseIterable, Codable, Sendable, Equatable {
    case unconfigured
    case blocked
    case availableForText = "available_for_text"
    case availableForVision = "available_for_vision"
    case qualifiedForThisTask = "qualified_for_this_task"
    case degraded

    public var displayLabel: String {
        switch self {
        case .unconfigured: "unconfigured"
        case .blocked: "blocked"
        case .availableForText: "available for text"
        case .availableForVision: "available for vision"
        case .qualifiedForThisTask: "qualified for this task"
        case .degraded: "degraded"
        }
    }

    public var isUsable: Bool {
        switch self {
        case .availableForText, .availableForVision, .qualifiedForThisTask, .degraded:
            true
        case .unconfigured, .blocked:
            false
        }
    }
}

/// Who owns and operates the selected route endpoint.
public enum RouteOwnership: String, CaseIterable, Codable, Sendable, Equatable {
    case noModel = "No model (this Mac)"
    case localRuntime = "Local runtime (this Mac)"
    case userAPIAccount = "User API account"
    case userOwnedSubscription = "User-owned subscription host"
    case unknown = "Unknown"

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        if let value = Self(rawValue: raw) {
            self = value
        } else if raw.hasPrefix("Built-in ") && raw.hasSuffix("simulation") {
            self = .noModel
        } else {
            self = .unknown
        }
    }
}

/// Cost structure disclosed before routing any request.
public enum RouteCostBasis: String, CaseIterable, Codable, Sendable, Equatable {
    case zeroDirect = "$0.00 (direct commands)"
    case zeroLocalCompute = "$0.00 (local compute)"
    case meteredAPI = "Metered API (per 1M tokens)"
    case subscriptionQuota = "User subscription quota"
    case unpriceable = "Unpriceable (unknown rate)"

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        if let value = Self(rawValue: raw) {
            self = value
        } else if raw.hasPrefix("$0.00 ") && raw.hasSuffix("(offline simulation)") {
            self = .zeroDirect
        } else {
            self = .unpriceable
        }
    }
}

public struct RouteCostDetail: Codable, Sendable, Equatable {
    public let basis: RouteCostBasis
    public let inputPer1MTokensUSD: Double?
    public let outputPer1MTokensUSD: Double?
    public let summary: String

    private enum CodingKeys: String, CodingKey {
        case basis, inputPer1MTokensUSD, outputPer1MTokensUSD, summary
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawBasis = try container.decode(String.self, forKey: .basis)
        let decodedBasis = try container.decode(RouteCostBasis.self, forKey: .basis)
        let knownLegacyCost = rawBasis.hasPrefix("$0.00 ") && rawBasis.hasSuffix("(offline simulation)")
        let recognized = RouteCostBasis(rawValue: rawBasis) != nil || knownLegacyCost
        self.basis = decodedBasis
        if recognized {
            self.inputPer1MTokensUSD = try container.decodeIfPresent(Double.self, forKey: .inputPer1MTokensUSD)
            self.outputPer1MTokensUSD = try container.decodeIfPresent(Double.self, forKey: .outputPer1MTokensUSD)
            self.summary = try container.decode(String.self, forKey: .summary)
        } else {
            self.inputPer1MTokensUSD = nil
            self.outputPer1MTokensUSD = nil
            self.summary = "Unknown cost"
        }
    }

    public init(
        basis: RouteCostBasis,
        inputPer1MTokensUSD: Double? = nil,
        outputPer1MTokensUSD: Double? = nil,
        summary: String
    ) {
        self.basis = basis
        self.inputPer1MTokensUSD = inputPer1MTokensUSD
        self.outputPer1MTokensUSD = outputPer1MTokensUSD
        self.summary = summary
    }

    public var isPriceable: Bool {
        switch basis {
        case .zeroDirect, .zeroLocalCompute, .subscriptionQuota:
            true
        case .meteredAPI:
            inputPer1MTokensUSD != nil && outputPer1MTokensUSD != nil
        case .unpriceable:
            false
        }
    }
}

/// Recorded readiness status, timestamp, disclosed backend version, and human-readable reason.
public struct RouteReadinessCheck: Codable, Sendable, Equatable {
    public let status: ReadinessStatus
    public let checkedAt: Date?
    public let reason: String
    public let disclosedVersion: String

    public init(
        status: ReadinessStatus,
        checkedAt: Date? = nil,
        reason: String,
        disclosedVersion: String = "unknown"
    ) {
        self.status = status
        self.checkedAt = checkedAt
        self.reason = reason
        let trimmed = disclosedVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        self.disclosedVersion = trimmed.isEmpty ? "unknown" : trimmed
    }

    public var formattedLastCheck: String {
        guard let checkedAt else { return "not checked yet" }
        return checkedAt.formatted(.iso8601)
    }
}

/// A fallback destination associated with a primary route.
public struct FallbackDestination: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(providerSpec)@\(endpoint)" }
    public let providerSpec: String
    public let endpoint: String
    public let isRemote: Bool

    public init(providerSpec: String, endpoint: String, isRemote: Bool) {
        self.providerSpec = providerSpec
        self.endpoint = endpoint
        self.isRemote = isRemote
    }
}

/// Full configuration and readiness state for one functional role.
public struct RoleRouteConfiguration: Codable, Sendable, Equatable, Identifiable {
    public var id: RouteRole { role }
    public let role: RouteRole
    public let displayName: String
    public let providerSpec: String
    public let endpoint: String
    public let modelID: String
    public let modelVersion: String
    public let ownership: RouteOwnership
    public let expectedData: [String]
    public let costBasis: RouteCostDetail
    public let fallbackDestinations: [FallbackDestination]
    public let isRemoteDestination: Bool
    public let keyEnvVar: String?
    public let supportsText: Bool
    public let supportsVision: Bool
    public let supportsTranscription: Bool
    public let supportsStructuredOutput: Bool
    public let hostIsolationVerified: Bool
    public let aggregatorRoutingNote: String?
    public var readiness: RouteReadinessCheck

    public init(
        role: RouteRole,
        displayName: String,
        providerSpec: String,
        endpoint: String,
        modelID: String,
        modelVersion: String = "unknown",
        ownership: RouteOwnership,
        expectedData: [String],
        costBasis: RouteCostDetail,
        fallbackDestinations: [FallbackDestination] = [],
        isRemoteDestination: Bool,
        keyEnvVar: String? = nil,
        supportsText: Bool,
        supportsVision: Bool,
        supportsTranscription: Bool = false,
        supportsStructuredOutput: Bool = true,
        hostIsolationVerified: Bool = true,
        aggregatorRoutingNote: String? = nil,
        readiness: RouteReadinessCheck
    ) {
        self.role = role
        self.displayName = displayName
        self.providerSpec = providerSpec
        self.endpoint = endpoint
        self.modelID = modelID
        let trimmedVersion = modelVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        self.modelVersion = trimmedVersion.isEmpty ? "unknown" : trimmedVersion
        self.ownership = ownership
        self.expectedData = expectedData
        self.costBasis = costBasis
        self.fallbackDestinations = fallbackDestinations
        self.isRemoteDestination = isRemoteDestination
        self.keyEnvVar = keyEnvVar
        self.supportsText = supportsText
        self.supportsVision = supportsVision
        self.supportsTranscription = supportsTranscription
        self.supportsStructuredOutput = supportsStructuredOutput
        self.hostIsolationVerified = hostIsolationVerified
        self.aggregatorRoutingNote = aggregatorRoutingNote
        self.readiness = readiness
    }

    /// Fallback destinations actually permitted under the current remote-sharing setting.
    public func effectiveFallbacks(noRemoteSharing: Bool) -> [FallbackDestination] {
        noRemoteSharing ? fallbackDestinations.filter { !$0.isRemote } : fallbackDestinations
    }

    public func hasBlockedRemoteFallback(noRemoteSharing: Bool) -> Bool {
        noRemoteSharing && fallbackDestinations.contains(where: \.isRemote)
    }
}

/// Optional deterministic probe input for evaluating a route offline or from a live server probe.
public struct RouteProbeResult: Sendable, Equatable {
    public let isReachable: Bool
    public let disclosedVersion: String
    public let supportsText: Bool
    public let supportsVision: Bool
    public let supportsTranscription: Bool
    public let isDegraded: Bool
    public let reason: String?
    public let checkedAt: Date

    public init(
        isReachable: Bool,
        disclosedVersion: String = "unknown",
        supportsText: Bool = true,
        supportsVision: Bool = false,
        supportsTranscription: Bool = false,
        isDegraded: Bool = false,
        reason: String? = nil,
        checkedAt: Date = Date()
    ) {
        self.isReachable = isReachable
        let trimmed = disclosedVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        self.disclosedVersion = trimmed.isEmpty ? "unknown" : trimmed
        self.supportsText = supportsText
        self.supportsVision = supportsVision
        self.supportsTranscription = supportsTranscription
        self.isDegraded = isDegraded
        self.reason = reason
        self.checkedAt = checkedAt
    }
}

/// Catalog of known route presets aligned with `brain/src/canopy_brain/providers.py`.
public enum RouteCatalog {
    public static func unconfigured(for role: RouteRole) -> RoleRouteConfiguration {
        RoleRouteConfiguration(
            role: role,
            displayName: "Unconfigured",
            providerSpec: "",
            endpoint: "none",
            modelID: "",
            modelVersion: "unknown",
            ownership: .localRuntime,
            expectedData: role.defaultExpectedData,
            costBasis: RouteCostDetail(basis: .zeroLocalCompute, summary: "No route configured"),
            fallbackDestinations: [],
            isRemoteDestination: false,
            supportsText: false,
            supportsVision: false,
            supportsTranscription: false,
            supportsStructuredOutput: false,
            readiness: RouteReadinessCheck(
                status: .unconfigured,
                reason: "No route configured for \(role.title.lowercased())."
            )
        )
    }

    public static func noModel(for role: RouteRole) -> RoleRouteConfiguration {
        RoleRouteConfiguration(
            role: role,
            displayName: "No model",
            providerSpec: "",
            endpoint: "",
            modelID: "",
            modelVersion: "",
            ownership: .noModel,
            expectedData: ["Direct commands on this Mac"],
            costBasis: RouteCostDetail(basis: .zeroDirect, summary: "$0.00"),
            fallbackDestinations: [],
            isRemoteDestination: false,
            supportsText: false,
            supportsVision: false,
            supportsTranscription: false,
            supportsStructuredOutput: false,
            readiness: RouteReadinessCheck(
                status: .degraded,
                reason: "No model. Direct commands only.",
                disclosedVersion: ""
            )
        )
    }

    public static func localWhisper() -> RoleRouteConfiguration {
        RoleRouteConfiguration(
            role: .transcription,
            displayName: "Local Whisper (whisper-cli)",
            providerSpec: "local:whisper-base",
            endpoint: "local://whisper-cli",
            modelID: "ggml-base.bin",
            modelVersion: "unknown",
            ownership: .localRuntime,
            expectedData: ["Microphone PCM16 audio (stays on this Mac; stops when Mic toggles off)"],
            costBasis: RouteCostDetail(basis: .zeroLocalCompute, summary: "$0.00 (local Mac CPU/GPU)"),
            fallbackDestinations: [],
            isRemoteDestination: false,
            supportsText: false,
            supportsVision: false,
            supportsTranscription: true,
            supportsStructuredOutput: false,
            readiness: RouteReadinessCheck(
                status: .degraded,
                reason: "Local Whisper configured; verify microphone opt-in and bundled binary."
            )
        )
    }

    public static func openAIWhisper() -> RoleRouteConfiguration {
        RoleRouteConfiguration(
            role: .transcription,
            displayName: "OpenAI Transcription (whisper-1)",
            providerSpec: "openai:whisper-1",
            endpoint: "https://api.openai.com/v1/audio/transcriptions",
            modelID: "whisper-1",
            modelVersion: "unknown",
            ownership: .userAPIAccount,
            expectedData: ["Microphone audio sent to api.openai.com after explicit Mic & remote opt-in"],
            costBasis: RouteCostDetail(
                basis: .meteredAPI,
                inputPer1MTokensUSD: 0.0,
                outputPer1MTokensUSD: 0.0,
                summary: "Metered audio API ($0.006/min; requires explicit remote opt-in)"
            ),
            fallbackDestinations: [
                FallbackDestination(providerSpec: "local:whisper-base", endpoint: "local://whisper-cli", isRemote: false)
            ],
            isRemoteDestination: true,
            keyEnvVar: "OPENAI_API_KEY",
            supportsText: false,
            supportsVision: false,
            supportsTranscription: true,
            supportsStructuredOutput: false,
            readiness: RouteReadinessCheck(status: .blocked, reason: "Pending remote sharing and Keychain check.")
        )
    }

    public static func ollamaQwenVL(for role: RouteRole) -> RoleRouteConfiguration {
        RoleRouteConfiguration(
            role: role,
            displayName: "Ollama Local (qwen2.5-vl)",
            providerSpec: "ollama:qwen2.5-vl",
            endpoint: "http://127.0.0.1:11434/v1",
            modelID: "qwen2.5-vl",
            modelVersion: "unknown",
            ownership: .localRuntime,
            expectedData: role.defaultExpectedData + ["Note: verify loopback endpoint is purely local."],
            costBasis: RouteCostDetail(basis: .zeroLocalCompute, summary: "$0.00 (local loopback inference)"),
            fallbackDestinations: [],
            isRemoteDestination: false,
            supportsText: true,
            supportsVision: true,
            supportsTranscription: false,
            supportsStructuredOutput: true,
            readiness: RouteReadinessCheck(status: .availableForVision, reason: "Local Ollama VLM configured.")
        )
    }

    public static func ollamaLlamaText(for role: RouteRole) -> RoleRouteConfiguration {
        RoleRouteConfiguration(
            role: role,
            displayName: "Ollama Local Text (llama3.2)",
            providerSpec: "ollama:llama3.2",
            endpoint: "http://127.0.0.1:11434/v1",
            modelID: "llama3.2",
            modelVersion: "unknown",
            ownership: .localRuntime,
            expectedData: ["Typed request", "Redacted AX summary (text only)"],
            costBasis: RouteCostDetail(basis: .zeroLocalCompute, summary: "$0.00 (local loopback inference)"),
            fallbackDestinations: [],
            isRemoteDestination: false,
            supportsText: true,
            supportsVision: false,
            supportsTranscription: false,
            supportsStructuredOutput: true,
            readiness: RouteReadinessCheck(status: .availableForText, reason: "Local Ollama text model configured.")
        )
    }

    public static func lmStudioQwenVL(for role: RouteRole) -> RoleRouteConfiguration {
        RoleRouteConfiguration(
            role: role,
            displayName: "LM Studio Local (qwen2.5-vl-7b)",
            providerSpec: "lmstudio:qwen2.5-vl-7b",
            endpoint: "http://127.0.0.1:1234/v1",
            modelID: "qwen2.5-vl-7b",
            modelVersion: "unknown",
            ownership: .localRuntime,
            expectedData: role.defaultExpectedData,
            costBasis: RouteCostDetail(basis: .zeroLocalCompute, summary: "$0.00 (local loopback inference)"),
            fallbackDestinations: [],
            isRemoteDestination: false,
            supportsText: true,
            supportsVision: true,
            supportsTranscription: false,
            supportsStructuredOutput: true,
            readiness: RouteReadinessCheck(status: .availableForVision, reason: "Local LM Studio VLM configured.")
        )
    }

    public static func geminiFlash(for role: RouteRole, withLocalFallback: Bool = true) -> RoleRouteConfiguration {
        RoleRouteConfiguration(
            role: role,
            displayName: "Google Gemini (gemini-2.5-flash)",
            providerSpec: "gemini:gemini-2.5-flash",
            endpoint: "https://generativelanguage.googleapis.com/v1beta",
            modelID: "gemini-2.5-flash",
            modelVersion: "unknown",
            ownership: .userAPIAccount,
            expectedData: role.defaultExpectedData,
            costBasis: RouteCostDetail(
                basis: .meteredAPI,
                inputPer1MTokensUSD: 0.15,
                outputPer1MTokensUSD: 0.60,
                summary: "Metered API ($0.15 in / $0.60 out per 1M tokens)"
            ),
            fallbackDestinations: withLocalFallback
                ? [FallbackDestination(providerSpec: "ollama:qwen2.5-vl", endpoint: "http://127.0.0.1:11434/v1", isRemote: false)]
                : [],
            isRemoteDestination: true,
            keyEnvVar: "GEMINI_API_KEY",
            supportsText: true,
            supportsVision: true,
            supportsTranscription: false,
            supportsStructuredOutput: true,
            readiness: RouteReadinessCheck(status: .blocked, reason: "Pending remote opt-in and GEMINI_API_KEY check.")
        )
    }

    public static func openAIGPT41Mini(for role: RouteRole) -> RoleRouteConfiguration {
        RoleRouteConfiguration(
            role: role,
            displayName: "OpenAI (gpt-4.1-mini)",
            providerSpec: "openai:gpt-4.1-mini",
            endpoint: "https://api.openai.com/v1",
            modelID: "gpt-4.1-mini",
            modelVersion: "unknown",
            ownership: .userAPIAccount,
            expectedData: role.defaultExpectedData,
            costBasis: RouteCostDetail(
                basis: .meteredAPI,
                inputPer1MTokensUSD: 2.50,
                outputPer1MTokensUSD: 10.00,
                summary: "Metered API ($2.50 in / $10.00 out per 1M tokens)"
            ),
            fallbackDestinations: [],
            isRemoteDestination: true,
            keyEnvVar: "OPENAI_API_KEY",
            supportsText: true,
            supportsVision: true,
            supportsTranscription: false,
            supportsStructuredOutput: true,
            readiness: RouteReadinessCheck(status: .blocked, reason: "Pending remote opt-in and OPENAI_API_KEY check.")
        )
    }

    public static func anthropicClaude(for role: RouteRole) -> RoleRouteConfiguration {
        RoleRouteConfiguration(
            role: role,
            displayName: "Anthropic (claude-sonnet-4)",
            providerSpec: "anthropic:claude-sonnet-4",
            endpoint: "https://api.anthropic.com/v1",
            modelID: "claude-sonnet-4",
            modelVersion: "unknown",
            ownership: .userAPIAccount,
            expectedData: role.defaultExpectedData,
            costBasis: RouteCostDetail(
                basis: .meteredAPI,
                inputPer1MTokensUSD: 3.00,
                outputPer1MTokensUSD: 15.00,
                summary: "Metered API ($3.00 in / $15.00 out per 1M tokens)"
            ),
            fallbackDestinations: [],
            isRemoteDestination: true,
            keyEnvVar: "ANTHROPIC_API_KEY",
            supportsText: true,
            supportsVision: true,
            supportsTranscription: false,
            supportsStructuredOutput: true,
            readiness: RouteReadinessCheck(status: .blocked, reason: "Pending remote opt-in and ANTHROPIC_API_KEY check.")
        )
    }

    public static func openRouterGPT41Mini(for role: RouteRole) -> RoleRouteConfiguration {
        RoleRouteConfiguration(
            role: role,
            displayName: "OpenRouter Aggregator (openai/gpt-4.1-mini)",
            providerSpec: "openrouter:openai/gpt-4.1-mini",
            endpoint: "https://openrouter.ai/api/v1",
            modelID: "openai/gpt-4.1-mini",
            modelVersion: "unknown",
            ownership: .userAPIAccount,
            expectedData: role.defaultExpectedData,
            costBasis: RouteCostDetail(
                basis: .meteredAPI,
                inputPer1MTokensUSD: 1.50,
                outputPer1MTokensUSD: 6.00,
                summary: "Metered aggregator API ($1.50 in / $6.00 out per 1M tokens)"
            ),
            fallbackDestinations: [],
            isRemoteDestination: true,
            keyEnvVar: "OPENROUTER_API_KEY",
            supportsText: true,
            supportsVision: true,
            supportsTranscription: false,
            supportsStructuredOutput: true,
            aggregatorRoutingNote: "Aggregator may route downstream across upstream model hosts; enforce provider limits on OpenRouter.",
            readiness: RouteReadinessCheck(status: .blocked, reason: "Pending remote opt-in and OPENROUTER_API_KEY check.")
        )
    }

    /// Available route choices for a specific functional role.
    public static func options(for role: RouteRole) -> [RoleRouteConfiguration] {
        switch role {
        case .transcription:
            [
                unconfigured(for: .transcription),
                localWhisper(),
                openAIWhisper(),
            ]
        case .planning, .vision, .verification:
            [
                unconfigured(for: role),
                noModel(for: role),
                ollamaQwenVL(for: role),
                ollamaLlamaText(for: role),
                lmStudioQwenVL(for: role),
                geminiFlash(for: role),
                openAIGPT41Mini(for: role),
                anthropicClaude(for: role),
                openRouterGPT41Mini(for: role),
            ]
        }
    }

    /// Safe initial per-role defaults: no remote sharing, typed/offline safe baseline.
    public static func defaultRoutes() -> [RouteRole: RoleRouteConfiguration] {
        [
            .transcription: localWhisper(),
            .planning: noModel(for: .planning),
            .vision: unconfigured(for: .vision),
            .verification: noModel(for: .verification),
        ]
    }
}

/// Evaluates explicit per-role readiness badges from policy, permissions, Keychain, and optional probes.
public enum RouteReadinessEvaluator {
    public static func evaluate(
        route: RoleRouteConfiguration,
        noRemoteSharing: Bool,
        integrationMode: BrainIntegrationMode,
        permissions: PermissionSnapshot,
        microphoneOptIn: Bool,
        screenImagesOptIn: Bool,
        secretStore: (any SecretStoring)?,
        maxSpendUSD: Double,
        strictSpendCap: Bool = true,
        taskRequiresVision: Bool = false,
        probe: RouteProbeResult? = nil,
        now: Date = Date()
    ) -> RoleRouteConfiguration {
        var updated = route
        let version = probe?.disclosedVersion ?? route.modelVersion
        let checkedAt = probe?.checkedAt ?? now

        func stamp(_ status: ReadinessStatus, _ reason: String) -> RoleRouteConfiguration {
            updated.readiness = RouteReadinessCheck(
                status: status,
                checkedAt: checkedAt,
                reason: reason,
                disclosedVersion: version
            )
            return updated
        }

        if route.ownership == .unknown {
            return stamp(
                .blocked,
                "Saved route ownership is unrecognized; this route is unavailable."
            )
        }

        if route.ownership == .noModel && route.providerSpec.isEmpty {
            return stamp(
                .degraded,
                "No model. Connect one in Settings for other requests."
            )
        }

        if route.providerSpec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || route.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return stamp(.unconfigured, "No route configured for \(route.role.title.lowercased()).")
        }

        if noRemoteSharing && route.isRemoteDestination {
            return stamp(
                .blocked,
                "Blocked by no-remote-sharing default; choose a local route or disable no-remote-sharing."
            )
        }

        if route.ownership == .userOwnedSubscription
            && integrationMode == .canopyUsesPlanner
            && !route.hostIsolationVerified {
            return stamp(
                .blocked,
                "Host cannot verify tool isolation, active account route, or spend policy."
            )
        }

        if route.ownership == .userAPIAccount, let keyEnv = route.keyEnvVar {
            guard let secretStore else {
                return stamp(.blocked, "\(keyEnv) not checked. Setup does not read stored keys.")
            }
            let hasKey = ((try? secretStore.getSecret(for: keyEnv))?.isEmpty == false)
            if !hasKey {
                return stamp(.blocked, "Missing \(keyEnv) in macOS Keychain.")
            }
        }

        if strictSpendCap && route.isRemoteDestination && (!route.costBasis.isPriceable || maxSpendUSD <= 0) {
            return stamp(.blocked, "Unpriceable or zero-cap remote route blocked under strict spend cap.")
        }

        if route.role == .transcription && microphoneOptIn && !permissions.microphone {
            return stamp(
                .blocked,
                "Microphone permission denied in macOS System Settings; typed input remains usable."
            )
        }

        let effectiveText = (probe?.supportsText ?? true) && route.supportsText
        let effectiveVision = (probe?.supportsVision ?? true) && route.supportsVision
        let effectiveTranscription = (probe?.supportsTranscription ?? true) && route.supportsTranscription

        if let probe, !probe.isReachable {
            return stamp(.blocked, probe.reason ?? "Endpoint \(route.endpoint) is unreachable.")
        }

        if let probe, probe.isDegraded {
            return stamp(.degraded, probe.reason ?? "Route running in degraded fallback mode.")
        }

        switch route.role {
        case .transcription:
            guard effectiveTranscription else {
                return stamp(.blocked, "Selected route does not support speech transcription.")
            }
            if !microphoneOptIn {
                return stamp(
                    .degraded,
                    "Microphone opt-in is off; speech route stays idle until you opt in."
                )
            }
            return stamp(.qualifiedForThisTask, "Microphone opted in and transcription backend ready.")

        case .vision:
            guard effectiveVision else {
                return effectiveText
                    ? stamp(.availableForText, "Selected model supports text only; vision capability unavailable.")
                    : stamp(.blocked, "Selected route lacks vision capability.")
            }
            if !screenImagesOptIn {
                return stamp(
                    .availableForVision,
                    "Vision model configured, but Screen Images opt-in is off."
                )
            }
            if !permissions.screenRecording {
                return stamp(
                    .availableForVision,
                    "Vision model configured, but Screen Recording permission is not granted."
                )
            }
            return probe != nil
                ? stamp(.qualifiedForThisTask, "Vision model verified with Screen Images opt-in and permission.")
                : stamp(.availableForVision, "Vision model configured; run preflight or endpoint probe to qualify.")

        case .planning, .verification:
            if route.hasBlockedRemoteFallback(noRemoteSharing: noRemoteSharing) {
                return stamp(
                    .degraded,
                    "Remote fallback suppressed by no-remote-sharing policy; primary local route only."
                )
            }
            if taskRequiresVision {
                if effectiveVision && screenImagesOptIn && permissions.screenRecording && probe != nil {
                    return stamp(.qualifiedForThisTask, "Qualified for vision and structured planning.")
                }
                if effectiveVision {
                    return stamp(
                        .availableForVision,
                        "Vision-capable route selected; verify screen consent and endpoint probe to qualify."
                    )
                }
                return effectiveText
                    ? stamp(.availableForText, "Text & AX capable only; does not support screen image vision.")
                    : stamp(.blocked, "Route lacks required text or vision capability.")
            } else {
                if effectiveText && probe != nil {
                    return stamp(.qualifiedForThisTask, "Endpoint verified for text & AX task planning.")
                }
                if effectiveVision {
                    return stamp(.availableForVision, "Vision and text capable; verify endpoint to qualify for task.")
                }
                if effectiveText {
                    return stamp(.availableForText, "Text & AX capable; verify endpoint to qualify for task.")
                }
                return stamp(.blocked, "Route lacks text planning capability.")
            }
        }
    }
}

/// Tracks whether the running Brain has confirmed the current route configuration and spend caps.
public enum RouteHandshakeState: Sendable, Equatable {
    case unverified(reason: String)
    case pendingNewHandshake(reason: String)
    case verified(BrainRouteHandshake)

    public var isVerified: Bool {
        if case .verified = self { return true }
        return false
    }

    public var summary: String {
        switch self {
        case .unverified(let reason): "Unverified: \(reason)"
        case .pendingNewHandshake(let reason): "New handshake required: \(reason)"
        case .verified(let hs): "Verified digest \(hs.routeDigest ?? "none") (cap $\(String(format: "%.2f", hs.maxSpendUSD ?? 0)))"
        }
    }
}

public enum RouteDigestCalculator {
    public static func computeDigest(
        routes: [RouteRole: RoleRouteConfiguration],
        noRemoteSharing: Bool,
        maxSpendUSD: Double,
        integrationMode: BrainIntegrationMode
    ) -> String {
        let sortedRoles = RouteRole.allCases.map { role -> String in
            let r = routes[role] ?? RouteCatalog.unconfigured(for: role)
            let fallbacks = r.effectiveFallbacks(noRemoteSharing: noRemoteSharing).map(\.providerSpec).joined(separator: ",")
            return "\(role.rawValue)=\(r.providerSpec)|\(r.endpoint)|\(r.modelID)|\(fallbacks)"
        }.joined(separator: ";")
        let canonical = [
            "integration=\(integrationMode.rawValue)",
            "local_only=\(noRemoteSharing)",
            String(format: "max_usd=%.6f", maxSpendUSD),
            sortedRoles,
        ].joined(separator: "\n")
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
