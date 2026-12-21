import CanopyBrainClient
import Foundation
import SwiftUI

/// Local desktop runtimes detected purely via read-only filesystem checks (no subprocesses, no network).
enum SetupLocalRuntime: String, CaseIterable, Sendable, Hashable {
    case ollama
    case lmstudio

    var title: String {
        switch self {
        case .ollama: "Ollama"
        case .lmstudio: "LM Studio"
        }
    }

    var installPaths: [String] {
        switch self {
        case .ollama:
            [
                "/Applications/Ollama.app",
                "/opt/homebrew/bin/ollama",
                "/usr/local/bin/ollama",
            ]
        case .lmstudio:
            [
                "/Applications/LM Studio.app",
                "/opt/homebrew/bin/lms",
                "/usr/local/bin/lms",
            ]
        }
    }
}

/// Optional locally measured performance/outcome evidence loaded from disk when present.
/// Never fabricated and never sent over the network.
struct LocalRouteMeasurement: Codable, Equatable, Sendable {
    let providerSpec: String
    let sampleCount: Int
    let medianLatencyMs: Int?
    let successRate: Double?

    /// Returns `successRate` only when finite and within `0...1`.
    /// Shared by both `summary` and scoring paths so invalid records cannot skew rankings.
    var validatedSuccessRate: Double? {
        guard let successRate, successRate.isFinite, (0.0...1.0).contains(successRate) else { return nil }
        return successRate
    }

    var summary: String? {
        guard sampleCount > 0 else { return nil }
        var parts: [String] = []
        if let medianLatencyMs, medianLatencyMs > 0 {
            if medianLatencyMs >= 1000 {
                let tenths = medianLatencyMs / 100 + (medianLatencyMs % 100 >= 50 ? 1 : 0)
                parts.append("\(tenths / 10).\(tenths % 10)s median")
            } else {
                parts.append("\(medianLatencyMs) ms median")
            }
        }
        if let rate = validatedSuccessRate {
            parts.append("\(Int((rate * 100).rounded()))% local pass")
        }
        parts.append("\(sampleCount) local run\(sampleCount == 1 ? "" : "s")")
        return parts.joined(separator: " · ")
    }
}

/// Snapshot of purely local, privacy-preserving evidence gathered without network or account calls.
struct SetupLocalEvidence: Equatable, Sendable {
    let installedRuntimes: Set<SetupLocalRuntime>
    let storedKeyEnvVars: Set<String>
    let physicalMemoryBytes: UInt64
    let measurements: [String: LocalRouteMeasurement]
    /// False when credential presence was not checked (e.g. Keychain checks disabled during setup).
    /// Prevents unchecked credentials from being misreported as missing keys.
    let keyCheckPerformed: Bool

    init(
        installedRuntimes: Set<SetupLocalRuntime>,
        storedKeyEnvVars: Set<String>,
        physicalMemoryBytes: UInt64,
        measurements: [String: LocalRouteMeasurement],
        keyCheckPerformed: Bool = true
    ) {
        self.installedRuntimes = installedRuntimes
        self.storedKeyEnvVars = storedKeyEnvVars
        self.physicalMemoryBytes = physicalMemoryBytes
        self.measurements = measurements
        self.keyCheckPerformed = keyCheckPerformed
    }

    var physicalMemoryGB: Int {
        Int((Double(physicalMemoryBytes) / 1_073_741_824.0).rounded())
    }

    static func collect(
        fileExists: (String) -> Bool = { path in FileManager.default.fileExists(atPath: path) },
        hasStoredKey: ((String) -> Bool)? = nil,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        measurementsURL: URL? = defaultMeasurementsURL
    ) -> SetupLocalEvidence {
        var runtimes = Set<SetupLocalRuntime>()
        for runtime in SetupLocalRuntime.allCases {
            if runtime.installPaths.contains(where: fileExists) {
                runtimes.insert(runtime)
            }
        }

        var keys = Set<String>()
        if let hasStoredKey {
            for envVar in BrainProcessManager.knownKeyEnvVars {
                if hasStoredKey(envVar) {
                    keys.insert(envVar)
                }
            }
        }

        let measurements = loadMeasurements(from: measurementsURL)
        return SetupLocalEvidence(
            installedRuntimes: runtimes,
            storedKeyEnvVars: keys,
            physicalMemoryBytes: physicalMemoryBytes,
            measurements: measurements,
            keyCheckPerformed: hasStoredKey != nil
        )
    }

    static var defaultMeasurementsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Canopy/local-route-measurements.json")
    }

    static func loadMeasurements(from url: URL?) -> [String: LocalRouteMeasurement] {
        guard let url,
              let data = try? Data(contentsOf: url),
              let items = try? JSONDecoder().decode([LocalRouteMeasurement].self, from: data) else {
            return [:]
        }
        var map: [String: LocalRouteMeasurement] = [:]
        for item in items where !item.providerSpec.isEmpty && item.sampleCount > 0 {
            map[item.providerSpec] = item
        }
        return map
    }
}

enum SetupRouteReadinessStatus: String, Equatable, Sendable {
    case readyOffline
    case localRuntimeInstalled
    case localRuntimeMissing
    case keyStoredUnverified
    case keyUnchecked
    case blockedByPrivacyPolicy
    case missingAPIKey

    var badge: String {
        switch self {
        case .readyOffline: "Ready offline"
        case .localRuntimeInstalled: "Installed · unverified"
        case .localRuntimeMissing: "Runtime not found"
        case .keyStoredUnverified: "Key saved · unverified"
        case .keyUnchecked: "Key not checked"
        case .blockedByPrivacyPolicy: "Sharing off"
        case .missingAPIKey: "Key needed"
        }
    }

    var systemImage: String {
        switch self {
        case .readyOffline: "checkmark.circle.fill"
        case .localRuntimeInstalled: "desktopcomputer"
        case .localRuntimeMissing: "arrow.down.circle"
        case .keyStoredUnverified: "key.fill"
        case .keyUnchecked: "key.horizontal"
        case .blockedByPrivacyPolicy: "lock.fill"
        case .missingAPIKey: "key"
        }
    }
}

struct SetupRouteAssessment: Equatable, Identifiable, Sendable {
    let route: RoleRouteConfiguration
    let choice: SetupModelChoice
    let status: SetupRouteReadinessStatus
    let score: Int
    let reasons: [String]
    let guidance: String
    let measuredSummary: String?

    var id: String { route.providerSpec }
}

struct SetupRecommendationResult: Equatable, Sendable {
    let primary: SetupRouteAssessment
    let alternatives: [SetupRouteAssessment]
    let respectsSavedChoice: Bool
    let privacyNotice: String

    var allRanked: [SetupRouteAssessment] { [primary] + alternatives }
}

enum SetupModelRecommendationEngine {
    static let privacyNotice = "Computed locally from installed tools and saved preferences. No network requests or account checks were made."

    static func recommend(
        currentRoute: RoleRouteConfiguration,
        noRemoteSharing: Bool,
        evidence: SetupLocalEvidence,
        options: [RoleRouteConfiguration] = RouteCatalog.options(for: .planning)
    ) -> SetupRecommendationResult {
        let actionableOptions = options.filter { !$0.providerSpec.isEmpty }
        let assessed = actionableOptions.map { route in
            assess(route: route, noRemoteSharing: noRemoteSharing, evidence: evidence)
        }
        let sorted = assessed.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.route.providerSpec < rhs.route.providerSpec
        }

        let fallback = assess(
            route: RouteCatalog.fakeDemo(for: .planning),
            noRemoteSharing: noRemoteSharing,
            evidence: evidence
        )
        let primary = sorted.first ?? fallback
        let alternatives = Array(sorted.dropFirst())
        let hasExplicitSavedChoice = !currentRoute.providerSpec.isEmpty && currentRoute.providerSpec != "fake:demo"

        return SetupRecommendationResult(
            primary: primary,
            alternatives: alternatives,
            respectsSavedChoice: hasExplicitSavedChoice,
            privacyNotice: privacyNotice
        )
    }

    static func assess(
        route: RoleRouteConfiguration,
        noRemoteSharing: Bool,
        evidence: SetupLocalEvidence
    ) -> SetupRouteAssessment {
        let provider = SetupAgentProvider.forRoute(route)
        let measurement = evidence.measurements[route.providerSpec]?.summary
        let memGB = evidence.physicalMemoryGB

        // 1. Offline scripted baseline (always works with zero keys or network).
        if provider == .fake {
            var reasons = ["Runs scripted local responses immediately with no API key or network."]
            if noRemoteSharing {
                reasons.append("Matches your local-only privacy setting.")
            }
            return SetupRouteAssessment(
                route: route,
                choice: .offline,
                status: .readyOffline,
                score: 60,
                reasons: reasons,
                guidance: "Best for exploring setup safely before connecting a local server or cloud key.",
                measuredSummary: measurement
            )
        }

        // 2. Local runtime routes (Ollama / LM Studio).
        if !route.isRemoteDestination {
            let runtime: SetupLocalRuntime? = switch provider {
            case .ollama: .ollama
            case .lmstudio: .lmstudio
            default: nil
            }
            let installed = runtime.map { evidence.installedRuntimes.contains($0) } ?? false
            let runtimeName = runtime?.title ?? "local server"

            if installed {
                var score = 88
                var reasons = ["\(runtimeName) appears installed on this Mac (filesystem check only)."]
                if noRemoteSharing {
                    score += 8
                    reasons.append("Keeps all planning data on this Mac.")
                }
                if route.supportsVision {
                    if memGB >= 16 {
                        score += 6
                        reasons.append("Supports screen vision (\(memGB) GB memory detected).")
                    } else if memGB > 0 {
                        score -= 6
                        reasons.append("Vision models may feel heavy on \(memGB) GB memory.")
                    }
                }
                if let m = evidence.measurements[route.providerSpec], let rate = m.validatedSuccessRate, rate >= 0.8 {
                    score += 5
                    reasons.append("Strong local measured outcomes (\(m.summary ?? "")).")
                }
                return SetupRouteAssessment(
                    route: route,
                    choice: .local,
                    status: .localRuntimeInstalled,
                    score: score,
                    reasons: reasons,
                    guidance: "Start \(runtimeName), pull/load '\(route.modelID)', then run a task to confirm it responds.",
                    measuredSummary: measurement
                )
            } else {
                var reasons = ["\(runtimeName) was not found in standard macOS app/bin locations."]
                if noRemoteSharing {
                    reasons.append("Preserves local-only privacy once installed.")
                }
                return SetupRouteAssessment(
                    route: route,
                    choice: .local,
                    status: .localRuntimeMissing,
                    score: 30,
                    reasons: reasons,
                    guidance: "Install \(runtimeName) and load '\(route.modelID)', or choose Offline practice for now.",
                    measuredSummary: measurement
                )
            }
        }

        // 3. Remote cloud routes (always respect noRemoteSharing consent and never claim account verified).
        let keyName = route.keyEnvVar ?? ""
        let hasKey = !keyName.isEmpty && evidence.storedKeyEnvVars.contains(keyName)

        if noRemoteSharing {
            var reasons = ["Cloud sharing is currently off in your privacy settings."]
            if hasKey {
                reasons.append("A local Keychain entry exists for \(keyName), but it will not be used while sharing is off.")
            }
            return SetupRouteAssessment(
                route: route,
                choice: .cloud,
                status: .blockedByPrivacyPolicy,
                score: 10,
                reasons: reasons,
                guidance: "Enable cloud sharing on the Sharing step only if you want to send prompts/screenshots to \(provider?.title ?? "this provider").",
                measuredSummary: measurement
            )
        }

        if hasKey {
            var score = 74
            var reasons = ["A local Keychain entry exists for \(keyName) (account & quota are NOT verified yet)."]
            if route.supportsVision {
                score += 4
                reasons.append("Supports both text planning and screen vision.")
            }
            if let m = evidence.measurements[route.providerSpec], let rate = m.validatedSuccessRate, rate >= 0.8 {
                score += 4
                reasons.append("Good prior local outcomes (\(m.summary ?? "")).")
            }
            return SetupRouteAssessment(
                route: route,
                choice: .cloud,
                status: .keyStoredUnverified,
                score: score,
                reasons: reasons,
                guidance: "Review sharing/cost caps next. Your key is only verified when you run a task.",
                measuredSummary: measurement
            )
        }

        if !evidence.keyCheckPerformed {
            return SetupRouteAssessment(
                route: route,
                choice: .cloud,
                status: .keyUnchecked,
                score: 25,
                reasons: ["Stored credential presence for \(keyName.isEmpty ? "this provider" : keyName) is not checked during setup."],
                guidance: "Save an API key in your login Keychain below, or pick Offline practice / a local model.",
                measuredSummary: measurement
            )
        }

        return SetupRouteAssessment(
            route: route,
            choice: .cloud,
            status: .missingAPIKey,
            score: 20,
            reasons: ["No local Keychain entry found for \(keyName.isEmpty ? "this provider" : keyName)."],
            guidance: "Save an API key in your login Keychain below, or pick Offline practice / a local model.",
            measuredSummary: measurement
        )
    }
}

/// In-memory per-setup-session tracker for API key account names saved during onboarding.
/// Keyed weakly by `FirstRunSetupModel` so entries survive `OnboardingView` page switches
/// (and `.id(model.page)` view recreation) without leaking across sessions or touching Keychain.
@MainActor
enum SetupSessionSavedKeys {
    private final class Box {
        var accounts: Set<String> = []
    }

    private static let table = NSMapTable<FirstRunSetupModel, Box>.weakToStrongObjects()

    static func record(_ account: String, for model: FirstRunSetupModel) {
        let trimmed = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let existing = table.object(forKey: model) {
            existing.accounts.insert(trimmed)
        } else {
            let box = Box()
            box.accounts.insert(trimmed)
            table.setObject(box, forKey: model)
        }
    }

    static func accounts(for model: FirstRunSetupModel) -> Set<String> {
        table.object(forKey: model)?.accounts ?? []
    }
}

/// Compact, privacy-preserving recommendation & readiness card for SetupAgentPage.
/// Never auto-applies a route, never reads Keychain secrets in `body`, and never performs
/// network/account verification.
struct SetupRecommendationCard: View {
    @ObservedObject var model: FirstRunSetupModel
    @Binding var browser: SetupModelBrowser
    /// Keys successfully saved during this setup session (avoids any Keychain reads during render/onAppear).
    var savedKeyAccounts: Set<String> = []
    /// Optional non-interactive evidence loader (e.g. for metadata-only key presence checks).
    /// Defaults to zero Keychain reads so rendering never triggers prompts or bypasses setup policy.
    var evidenceProvider: (() -> SetupLocalEvidence)? = nil
    @Environment(\.colorScheme) private var scheme
    private typealias ViewState = SwiftUI.State<Bool>
    private typealias EvidenceState = SwiftUI.State<SetupLocalEvidence?>
    @ViewState private var showAlternatives = false
    @EvidenceState private var cachedEvidence: SetupLocalEvidence?

    private var blue: Color { .canopySetupBlue(scheme) }

    private var currentPlanning: RoleRouteConfiguration {
        model.roleRoutes[.planning] ?? RouteCatalog.unconfigured(for: .planning)
    }

    private func loadEvidence() -> SetupLocalEvidence {
        let base = evidenceProvider?() ?? SetupLocalEvidence.collect(hasStoredKey: nil)
        // Respect privacy policy: do not expose stored key presence while cloud sharing is off.
        if model.noRemoteSharing {
            return SetupLocalEvidence(
                installedRuntimes: base.installedRuntimes,
                storedKeyEnvVars: [],
                physicalMemoryBytes: base.physicalMemoryBytes,
                measurements: base.measurements,
                keyCheckPerformed: base.keyCheckPerformed
            )
        }
        let sessionKeys = SetupSessionSavedKeys.accounts(for: model).union(savedKeyAccounts)
        return SetupLocalEvidence(
            installedRuntimes: base.installedRuntimes,
            storedKeyEnvVars: base.storedKeyEnvVars.union(sessionKeys),
            physicalMemoryBytes: base.physicalMemoryBytes,
            measurements: base.measurements,
            keyCheckPerformed: base.keyCheckPerformed
        )
    }

    private var recommendation: SetupRecommendationResult {
        let sessionKeys = SetupSessionSavedKeys.accounts(for: model).union(savedKeyAccounts)
        let evidence = cachedEvidence ?? SetupLocalEvidence(
            installedRuntimes: [],
            storedKeyEnvVars: model.noRemoteSharing ? [] : sessionKeys,
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            measurements: [:],
            keyCheckPerformed: false
        )
        return SetupModelRecommendationEngine.recommend(
            currentRoute: currentPlanning,
            noRemoteSharing: model.noRemoteSharing,
            evidence: evidence
        )
    }

    var body: some View {
        let result = recommendation
        let primary = result.primary
        let isAlreadySelected = SetupModelChoice.matches(currentPlanning, primary.route)

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: primary.status.systemImage)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(blue)
                    .accessibilityHidden(true)
                Text(result.respectsSavedChoice ? "Suggested alternative" : "Recommended starting choice")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(blue)
                Spacer(minLength: 4)
                Text(primary.status.badge)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(blue.opacity(0.10), in: Capsule())
            }

            Text(SetupModelChoice.modelName(primary.route))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)

            if let firstReason = primary.reasons.first {
                Text(firstReason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(primary.guidance)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let measured = primary.measuredSummary {
                Text("Local evidence: \(measured)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                if !isAlreadySelected {
                    Button("Use this choice") {
                        SetupModelChoice.choose(primary.route, in: model)
                        browser.browsing = nil
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier("setup.recommendation.apply")
                    .accessibilityHint("Explicitly switches your planning route to \(SetupModelChoice.modelName(primary.route)).")
                } else {
                    Text("Currently selected")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(blue)
                }

                Spacer()

                Text("Local check only")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            DisclosureGroup("Compare local readiness", isExpanded: $showAlternatives) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(result.privacyNotice)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    ForEach(result.alternatives.prefix(5)) { item in
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: item.status.systemImage)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .frame(width: 14)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(SetupModelChoice.modelName(item.route)) · \(item.status.badge)")
                                    .font(.caption2.weight(.medium))
                                Text(item.guidance)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .padding(.top, 4)
            }
            .font(.caption)
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(blue.opacity(scheme == .dark ? 0.12 : 0.055))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(blue.opacity(0.22), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("setup.recommendation.card")
        .onAppear {
            cachedEvidence = loadEvidence()
        }
        .onChange(of: model.noRemoteSharing) { _, _ in
            cachedEvidence = loadEvidence()
        }
        .onChange(of: savedKeyAccounts) { _, _ in
            cachedEvidence = loadEvidence()
        }
    }
}
