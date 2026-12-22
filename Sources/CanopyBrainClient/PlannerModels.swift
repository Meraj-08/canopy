import Foundation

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
        guard !route.isEmpty, route != "fake", !model.isEmpty, !model.contains(","),
              !model.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        self.init(routeID: route, modelID: model)
    }

    /// Strip retired simulation entries in memory. Preserve custom model IDs and order.
    public static func runtimeChain(_ saved: String?) -> String {
        let specs = (saved ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // A retired primary never needed a paid fallback. Do not promote one
        // or make it reachable after a local failure. Match egress.policy.LOCAL_VENDORS.
        let localOnly = specs.first.map(isRetired) == true
        return specs.filter { spec in
            guard localOnly else { return !isRetired(spec) }
            guard let model = Self(providerSpec: spec) else { return false }
            return ["ollama", "lmstudio", "vllm"].contains(model.routeID)
        }.joined(separator: ",")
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
            let permitted = ["HOME", "PATH", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "XDG_CONFIG_HOME"]
            var environment = ProcessInfo.processInfo.environment.filter { permitted.contains($0.key) }
            environment["PYTHONPATH"] = plan.brainSourcePath
            process.environment = BrainProcessManager.pythonEnvironment(environment, executablePath: plan.executablePath)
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
