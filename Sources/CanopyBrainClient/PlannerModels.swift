import Foundation

/// Only the explicitly requested company may receive an account status check.
/// Codex manages ChatGPT login itself, including for third-party App Server clients.
/// https://openai.com/index/unlocking-the-codex-harness/
/// https://developers.openai.com/codex/app-server/
public enum ModelAccountCheck: String, Sendable {
    case codex = "codex-app-server"
    case antigravity = "antigravity-acp"
    case grok = "grok-acp"

    public var recipient: String {
        switch self {
        case .codex: "OpenAI"
        case .antigravity: "Google"
        case .grok: "xAI"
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

    /// Strip retired simulation entries in memory. Preserve custom model IDs and order.
    public static func runtimeChain(_ saved: String?) -> String {
        let specs = (saved ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // Fallbacks behind a retired primary were never chosen as the model.
        // An independent explicit preference is resolved before this chain.
        guard specs.first.map(isRetired) != true else { return "" }
        var chain = [String]()
        for spec in specs where !isRetired(spec) {
            guard let model = Self(providerSpec: spec) else { break }
            if model.routeID == "claude-code" { break }
            chain.append(spec)
            // A failed plan must stop the chain, even for migrated settings.
            if ModelAccountCheck(rawValue: model.routeID) != nil || model.routeID == "codex-acp" { break }
        }
        return chain.joined(separator: ",")
    }

    public static func isRetired(_ spec: String) -> Bool {
        spec.split(separator: ":", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "fake"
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
    public let models: [Model]
    public let quotaAvailable: Bool?
    public let noPaidFallback: Bool
    public let providerManagedEligible: Bool?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case routeID = "route_id"
        case code, models
        case quotaAvailable = "quota_available"
        case noPaidFallback = "no_paid_fallback"
        case providerManagedEligible = "provider_managed_eligible"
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
    public enum Action: String, Sendable { case status, models, login }

    static func searchPath(_ path: String) -> String {
        let paths = path.split(separator: ":").filter { $0.hasPrefix("/") }
        return paths.isEmpty ? "/usr/bin:/bin" : paths.joined(separator: ":")
    }

    static func helperEnvironment(for plan: BrainLaunchPlan) -> [String: String] {
        var environment = [String: String]()
        for key in ["HOME", "PATH", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "XDG_CONFIG_HOME"] {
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
            DispatchQueue.global().asyncAfter(deadline: .now() + (action == .login ? 300 : 30), execute: deadline)
            defer { deadline.cancel() }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let report = try PlannerProviderReport.decode(data, for: routeID)
            if report.code == "ok" || report.code == "signed_in" {
                guard process.terminationStatus == 0 else {
                    throw BrainProtocolError.invalidEnvelope("Provider utility exited unsuccessfully")
                }
            }
            return report
        }.value
    }
}
