import Foundation

/// Only the explicitly requested company may receive an account status check.
/// Codex manages ChatGPT login itself, including for third-party App Server clients.
/// https://openai.com/index/unlocking-the-codex-harness/
/// https://developers.openai.com/codex/app-server/
public enum ModelAccountCheck: String, Sendable {
    case codex = "codex-app-server"
    case antigravity = "antigravity-acp"
    case grok = "grok-acp"

    public static let antigravityUnavailable = """
    Canopy can’t verify that Antigravity’s built-in tools are off or that requests stay within your Google plan. \
    Choose another model.
    """

    public static let antigravityDisclosure = """
    Uses your Google plan. Tasks can cost extra if overages are turned on in your Google account, and Canopy can’t \
    check or limit that. Google may use interactions to improve products unless you opt out in Antigravity settings. \
    Uses your Antigravity sign-in on this Mac. Disconnect removes Canopy’s Antigravity settings without signing out \
    the Antigravity app.
    """

    public static let antigravitySuspended = """
    Your Google Antigravity access is suspended. Check your account or appeal with Google.
    """

    public var recipient: String {
        switch self {
        case .codex: "OpenAI"
        case .antigravity: "Google"
        case .grok: "xAI"
        }
    }

    /// Accepts both names of the Codex route. Settings saved by older versions use `codex-acp`.
    public init?(route: String) {
        self.init(rawValue: Self.canonicalRoute(route))
    }

    /// One ID per plan, so every screen and check agrees on the company.
    public static func canonicalRoute(_ route: String) -> String {
        let route = route.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return route == "codex-acp" ? ModelAccountCheck.codex.rawValue : route
    }

    /// True when any model in the chain uses a plan instead of an API key.
    static func usesPlan(_ providerChain: String) -> Bool {
        providerChain.split(separator: ",").contains { spec in
            let route = canonicalRoute(String(spec.prefix { $0 != ":" }))
            return ModelAccountCheck(rawValue: route) != nil || route == "claude-code"
        }
    }
}

public struct PlannerModelSelection: Codable, Equatable, Hashable, Sendable {
    public let routeID: String
    public let modelID: String

    public init(routeID: String, modelID: String) {
        self.routeID = routeID
        self.modelID = modelID
    }

    public init?(providerSpec: String) {
        let parts = providerSpec.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let route = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let model = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !route.isEmpty, !model.isEmpty, !model.contains(","),
              !model.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        self.init(routeID: route, modelID: model)
    }

    public var providerSpec: String { "\(routeID):\(modelID)" }
}

public struct PlannerSwitchState: Equatable, Sendable {
    public struct Request: Equatable, Sendable {
        public let id: UUID
        public let model: PlannerModelSelection
    }

    public private(set) var pending: Request?
    public private(set) var active: PlannerModelSelection?
    public private(set) var error: String?

    public init() {}

    public mutating func begin(_ model: PlannerModelSelection) -> Request? {
        guard pending == nil else { return nil }
        let request = Request(id: UUID(), model: model)
        pending = request
        error = nil
        return request
    }

    public mutating func confirmActive(_ model: PlannerModelSelection?) {
        active = model
    }

    public mutating func finish(id: UUID, error: String? = nil) {
        guard let pending, pending.id == id else { return }
        self.pending = nil
        self.error = error
    }

    public mutating func disconnect() {
        if pending != nil { error = "The session ended before the model switch was confirmed." }
        pending = nil
        active = nil
    }
}

public struct PlannerProviderReport: Decodable, Equatable, Sendable {
    public struct Model: Decodable, Equatable, Sendable {
        public let id: String
        public let capabilities: [String]
    }

    public let schemaVersion: Int
    public let routeID: String
    public let code: String
    let detail: String?
    public let models: [Model]
    public let quotaAvailable: Bool?
    public let noPaidFallback: Bool
    public let providerManagedEligible: Bool?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case routeID = "route_id"
        case code, detail, models
        case quotaAvailable = "quota_available"
        case noPaidFallback = "no_paid_fallback"
        case providerManagedEligible = "provider_managed_eligible"
    }

    /// Why the provider said no, in words that are safe to show. The helper only sends its own
    /// fixed sentences; anything that looks like a path, link, account or token is dropped here too.
    public var problem: String? {
        guard code != "ok", code != "signed_in", code != "signed_out",
              let detail = detail?.trimmingCharacters(in: .whitespacesAndNewlines),
              (1...200).contains(detail.count),
              !detail.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !detail.contains(where: { "/\\@{}<>=".contains($0) }),
              !detail.split(separator: " ").contains(where: { $0.count > 32 }) else { return nil }
        return detail
    }

    public static func decode(_ data: Data, for routeID: String) throws -> Self {
        let report = try JSONDecoder().decode(Self.self, from: data)
        guard report.schemaVersion == 1, report.routeID == routeID else {
            throw BrainProtocolError.invalidEnvelope("Unexpected provider response")
        }
        return report
    }
}

public enum PlannerProviderUtility {
    public enum Action: String, Sendable { case status, models, login, logout }

    static func searchPath(_ path: String) -> String {
        let paths = path.split(separator: ":").filter { $0.hasPrefix("/") }
        return paths.isEmpty ? "/usr/bin:/bin" : paths.joined(separator: ":")
    }

    /// All a helper that starts a company's own tool may inherit. Never keys, tokens or addresses.
    static let inheritedNames = ["HOME", "PATH", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "XDG_CONFIG_HOME",
                                 "CANOPY_DATA_ROOT_NAME"]

    static func helperEnvironment(for plan: BrainLaunchPlan) -> [String: String] {
        var environment = [String: String]()
        for key in inheritedNames {
            if let value = getenv(key) { environment[key] = String(cString: value) }
        }
        environment["PATH"] = searchPath(environment["PATH"] ?? "")
        environment["PYTHONPATH"] = plan.brainSourcePath
        environment["PYTHONNOUSERSITE"] = "1"
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        return environment
    }

    public static func run(_ action: Action, routeID: String, repoRoot: URL) async throws -> PlannerProviderReport {
        try await Task.detached(priority: .userInitiated) {
            let plan = try BrainProcessManager.makeLaunchPlan(repoRoot: repoRoot)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: plan.executablePath)
            let launcher = plan.executablePath == "/usr/bin/env" ? ["python3"] : []
            process.arguments = launcher + [
                "-m", "canopy_brain.cli", "subscription", action.rawValue, "--route", routeID, "--allow-cloud",
            ]
            process.currentDirectoryURL = repoRoot
            process.environment = helperEnvironment(for: plan)
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            try process.run()
            let deadline = DispatchWorkItem {
                if process.isRunning { process.terminate() }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + (action == .login ? 300 : (routeID == "antigravity-acp" ? 55 : 30)), execute: deadline)
            defer { deadline.cancel() }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let report = try PlannerProviderReport.decode(data, for: routeID)
            if ["ok", "signed_in", "signed_out"].contains(report.code) {
                guard process.terminationStatus == 0 else {
                    throw BrainProtocolError.invalidEnvelope("Provider utility exited unsuccessfully")
                }
            }
            return report
        }.value
    }
}
