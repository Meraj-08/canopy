import CanopyBrainClient
import Foundation

struct CanopyShortcutReadiness: Codable, Equatable, Sendable {
    let preferred: String
    let active: String?
    let status: String

    static let allowedStatuses: Set<String> = [
        "active", "fallback", "unavailable", "disabled", "unknown"
    ]

    var title: String {
        let preferredLabel = AssistantShortcut(rawValue: preferred)?.title ?? preferred
        let activeLabel = active.flatMap(AssistantShortcut.init(rawValue:))?.title
        return switch status {
        case "disabled": "Off"
        case "active": "Active · \(preferredLabel)"
        case "fallback": "Fallback · \(activeLabel ?? "alternative") (\(preferredLabel) unavailable)"
        case "unavailable": "Unavailable · \(preferredLabel)"
        default: "Unknown · \(preferredLabel)"
        }
    }
}

struct CanopyPermissionReadiness: Codable, Equatable, Sendable {
    let accessibility: Bool
    let screenRecording: Bool
    let microphone: Bool
    let inputMonitoring: Bool
    let camera: Bool

    enum CodingKeys: String, CodingKey {
        case accessibility
        case screenRecording = "screen_recording"
        case microphone
        case inputMonitoring = "input_monitoring"
        case camera
    }

    init(snapshot: PermissionSnapshot) {
        accessibility = snapshot.accessibility
        screenRecording = snapshot.screenRecording
        microphone = snapshot.microphone
        inputMonitoring = snapshot.inputMonitoring
        camera = snapshot.camera
    }
}

/// App-owned, allowlist-only readiness snapshot persisted to Application Support.
/// Contains no credentials, prompts, Accessibility text, paths, endpoints, app IDs, audio, or images.
struct CanopyAppReadiness: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let excludedFields = [
        "free_text", "goals", "ax_content", "paths", "endpoints",
        "app_identifiers", "credentials", "audio", "images"
    ]

    let schemaVersion: Int
    let privacy: String
    let source: String
    let updatedAt: String
    let pid: Int32
    let bundleIdentifier: String
    let appVersion: String
    let integration: String
    let mode: String
    let taskState: String
    let connection: String
    let plannerRecipient: String
    let plannerFallbackRecipient: String?
    let sttRecipient: String
    let microphoneCapture: String
    let windowCapture: String
    let appTarget: String
    let permissions: CanopyPermissionReadiness
    let localOnly: Bool
    let driveConsent: Bool
    let shortcut: CanopyShortcutReadiness
    let unresolvedEffects: Int
    let issues: [String]
    let excluded: [String]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case privacy
        case source
        case updatedAt = "updated_at"
        case pid
        case bundleIdentifier = "bundle_identifier"
        case appVersion = "app_version"
        case integration
        case mode
        case taskState = "task_state"
        case connection
        case plannerRecipient = "planner_recipient"
        case plannerFallbackRecipient = "planner_fallback_recipient"
        case sttRecipient = "stt_recipient"
        case microphoneCapture = "microphone_capture"
        case windowCapture = "window_capture"
        case appTarget = "app_target"
        case permissions
        case localOnly = "local_only"
        case driveConsent = "drive_consent"
        case shortcut
        case unresolvedEffects = "unresolved_effects"
        case issues
        case excluded
    }

    init(
        snapshot: CanopyDiagnosticSnapshot,
        now: Date = Date(),
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "dev.canopy.Canopy",
        appVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
    ) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        schemaVersion = Self.currentSchemaVersion
        privacy = "allowlist_only"
        source = "app"
        updatedAt = formatter.string(from: now)
        self.pid = pid
        self.bundleIdentifier = Self.safeIdentifier(bundleIdentifier, fallback: "dev.canopy.Canopy")
        self.appVersion = Self.safeVersion(appVersion)
        integration = snapshot.integrationMode.rawValue
        mode = snapshot.activeMode.rawValue
        taskState = snapshot.isRunning ? "running" : "idle"
        connection = snapshot.connectionState.rawValue
        plannerRecipient = snapshot.plannerRecipient.rawValue
        plannerFallbackRecipient = snapshot.plannerFallbackRecipient?.rawValue
        sttRecipient = snapshot.speechRecipient.rawValue
        microphoneCapture = snapshot.microphoneCapture.rawValue
        windowCapture = snapshot.windowCapture.rawValue
        appTarget = switch snapshot.integrationMode {
        case .externalAgentUsesCanopy: "external"
        case .canopyUsesPlanner: snapshot.targetApp == nil ? "unknown" : "known"
        }
        permissions = CanopyPermissionReadiness(snapshot: snapshot.permissions)
        localOnly = snapshot.localOnly
        driveConsent = snapshot.driveConsent
        shortcut = snapshot.shortcut ?? CanopyShortcutReadiness(
            preferred: AssistantShortcut.controlSpace.rawValue,
            active: nil,
            status: "unknown"
        )
        unresolvedEffects = max(0, snapshot.unresolvedEffectCount)
        issues = snapshot.issues.map(\.rawValue)
        excluded = Self.excludedFields
    }

    private static func safeIdentifier(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 160, trimmed.contains(".") else { return fallback }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        return trimmed.unicodeScalars.allSatisfy(allowed.contains) ? trimmed : fallback
    }

    private static func safeVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return "unknown" }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_+"))
        return trimmed.unicodeScalars.allSatisfy(allowed.contains) ? trimmed : "unknown"
    }
}

enum CanopyReadinessStore {
    static var defaultURL: URL {
        URL.applicationSupportDirectory
            .appending(path: "Canopy", directoryHint: .isDirectory)
            .appending(path: "readiness.json")
    }

    static func encode(_ readiness: CanopyAppReadiness) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(readiness)
    }

    static func write(_ readiness: CanopyAppReadiness, to url: URL = defaultURL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let data = try encode(readiness)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func read(from url: URL = defaultURL) -> CanopyAppReadiness? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CanopyAppReadiness.self, from: data)
    }
}
