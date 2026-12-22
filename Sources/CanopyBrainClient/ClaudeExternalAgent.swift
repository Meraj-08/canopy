import Darwin
import Foundation

/// Official native authentication methods offered by the user's unmodified `claude` CLI.
public enum ClaudeExternalAuthMethod: String, CaseIterable, Codable, Sendable, Identifiable {
    case claudeai
    case console
    case sso
    case native

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .claudeai: "Claude Subscription (claude.ai)"
        case .console: "Anthropic Console (API Billing)"
        case .sso: "Enterprise SSO"
        case .native: "Default CLI Login"
        }
    }

    public var cliDisplay: String {
        switch self {
        case .native, .claudeai: "claude auth login"
        default: "claude auth login --\(rawValue)"
        }
    }
}

public struct ClaudeExternalBinaryStatus: Decodable, Equatable, Sendable {
    public let installed: Bool
    public let path: String?

    public init(installed: Bool, path: String?) {
        self.installed = installed
        self.path = path
    }
}

public struct ClaudeExternalAuthReport: Decodable, Equatable, Sendable {
    public let authenticated: Bool?
    public let authMethod: String?
    public let subscriptionType: String?
    public let code: String
    public let detail: String
    public let supportedMethods: [String]

    enum CodingKeys: String, CodingKey {
        case authenticated
        case authMethod = "auth_method"
        case subscriptionType = "subscription_type"
        case code
        case detail
        case supportedMethods = "supported_methods"
    }

    public init(
        authenticated: Bool?,
        authMethod: String?,
        subscriptionType: String?,
        code: String,
        detail: String,
        supportedMethods: [String] = ClaudeExternalAuthMethod.allCases.map(\.rawValue)
    ) {
        self.authenticated = authenticated
        self.authMethod = authMethod
        self.subscriptionType = subscriptionType
        self.code = code
        self.detail = detail
        self.supportedMethods = supportedMethods
    }
}

public struct ClaudeExternalMCPReport: Codable, Equatable, Sendable {
    public let native: String
    public let externalAgentMCP: String
    public let managedPolicy: String
    public let managedSettingsPath: String?
    public let detail: String

    enum CodingKeys: String, CodingKey {
        case native
        case externalAgentMCP = "external_agent_mcp"
        case managedPolicy = "managed_policy"
        case managedSettingsPath = "managed_settings_path"
        case detail
    }

    public init(
        native: String,
        externalAgentMCP: String,
        managedPolicy: String,
        managedSettingsPath: String? = nil,
        detail: String
    ) {
        self.native = native
        self.externalAgentMCP = externalAgentMCP
        self.managedPolicy = managedPolicy
        self.managedSettingsPath = managedSettingsPath
        self.detail = detail
    }
}

public struct ClaudeExternalAgentStatus: Decodable, Equatable, Sendable {
    public let schemaVersion: Int
    public let agent: String
    public let optInEnabled: Bool
    public let code: String
    public let detail: String
    public let deploymentTerms: String
    public let docs: [String]
    public let claudeBinary: ClaudeExternalBinaryStatus
    public let acpAdapter: ClaudeExternalBinaryStatus
    public let auth: ClaudeExternalAuthReport
    public let mcp: ClaudeExternalMCPReport

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case agent
        case optInEnabled = "opt_in_enabled"
        case code
        case detail
        case deploymentTerms = "deployment_terms"
        case docs
        case claudeBinary = "claude_binary"
        case acpAdapter = "acp_adapter"
        case auth
        case mcp
    }

    public static func decode(_ data: Data) throws -> Self {
        let report = try JSONDecoder().decode(Self.self, from: data)
        guard report.schemaVersion == 1, report.agent == "claude-code" else {
            throw BrainProtocolError.invalidEnvelope("Unexpected external Claude status response")
        }
        return report
    }
}

public struct ClaudeExternalLoginReport: Decodable, Equatable, Sendable {
    public let schemaVersion: Int
    public let agent: String
    public let code: String
    public let method: String?
    public let detail: String

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case agent
        case code
        case method
        case detail
    }

    public static func decode(_ data: Data) throws -> Self {
        let report = try JSONDecoder().decode(Self.self, from: data)
        guard report.schemaVersion == 1, report.agent == "claude-code" else {
            throw BrainProtocolError.invalidEnvelope("Unexpected external Claude login response")
        }
        return report
    }
}

public struct ClaudeHandoffActionRecord: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let actionID: String
    public let action: String
    public let target: String
    public let status: String
    public let evidence: String

    public var id: String { actionID }

    enum CodingKeys: String, CodingKey {
        case actionID = "action_id"
        case action
        case target
        case status
        case evidence
    }

    public init(
        actionID: String = UUID().uuidString,
        action: String,
        target: String = "",
        status: String = "verified",
        evidence: String = ""
    ) {
        self.actionID = actionID
        self.action = action
        self.target = target
        self.status = status
        self.evidence = evidence
    }
}

public struct ClaudeHandoffPackage: Codable, Equatable, Sendable {
    public let handoffID: String
    public let goal: String
    public let mode: String
    public let targetApp: String?
    public let progressSummary: String
    public let verifiedActions: [ClaudeHandoffActionRecord]
    public let unresolvedActions: [ClaudeHandoffActionRecord]
    public let mcpAttached: Bool
    public let mcpStatus: ClaudeExternalMCPReport?

    enum CodingKeys: String, CodingKey {
        case handoffID = "handoff_id"
        case goal
        case mode
        case targetApp = "target_app"
        case progressSummary = "progress_summary"
        case verifiedActions = "verified_actions"
        case unresolvedActions = "unresolved_actions"
        case mcpAttached = "mcp_attached"
        case mcpStatus = "mcp_status"
    }

    public init(
        handoffID: String = UUID().uuidString,
        goal: String,
        mode: String = "dry-run",
        targetApp: String? = nil,
        progressSummary: String = "",
        verifiedActions: [ClaudeHandoffActionRecord] = [],
        unresolvedActions: [ClaudeHandoffActionRecord] = [],
        mcpAttached: Bool = false,
        mcpStatus: ClaudeExternalMCPReport? = nil
    ) {
        self.handoffID = handoffID
        self.goal = goal
        self.mode = mode
        self.targetApp = targetApp
        self.progressSummary = progressSummary
        self.verifiedActions = verifiedActions
        self.unresolvedActions = unresolvedActions
        self.mcpAttached = mcpAttached
        self.mcpStatus = mcpStatus
    }
}

public struct ClaudePermissionOption: Decodable, Equatable, Identifiable, Sendable {
    public let optionID: String
    public let name: String
    public let kind: String

    public var id: String { optionID }

    enum CodingKeys: String, CodingKey {
        case optionID = "option_id"
        case name
        case kind
    }

    public init(optionID: String, name: String, kind: String) {
        self.optionID = optionID
        self.name = name
        self.kind = kind
    }
}

public struct ClaudePermissionRequest: Equatable, Identifiable, Sendable {
    public let requestID: String
    public let title: String
    public let toolName: String
    public let options: [ClaudePermissionOption]

    public var id: String { requestID }

    public init(requestID: String, title: String, toolName: String, options: [ClaudePermissionOption]) {
        self.requestID = requestID
        self.title = title
        self.toolName = toolName
        self.options = options
    }
}

public enum ClaudeExternalAgentEvent: Equatable, Sendable {
    case sessionReady(sessionID: String, mcpAttached: Bool, mcp: ClaudeExternalMCPReport?)
    case mcpStatus(ClaudeExternalMCPReport)
    case outputChunk(String)
    case thoughtChunk(String)
    case toolCall(id: String, title: String, toolName: String, status: String)
    case permissionRequest(ClaudePermissionRequest)
    case turnDone(stopReason: String, output: String)
    case turnCancelled(stopReason: String, output: String)
    case error(code: String, detail: String)
    case closed

    public static func parse(line: String) -> ClaudeExternalAgentEvent? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else {
            return nil
        }

        func decodeMCP(_ raw: Any?) -> ClaudeExternalMCPReport? {
            guard let dict = raw as? [String: Any],
                  let bytes = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
            return try? JSONDecoder().decode(ClaudeExternalMCPReport.self, from: bytes)
        }

        switch type {
        case "session.ready":
            guard let sid = obj["session_id"] as? String, !sid.isEmpty else { return nil }
            let attached = (obj["mcp_attached"] as? Bool) ?? false
            return .sessionReady(sessionID: sid, mcpAttached: attached, mcp: decodeMCP(obj["mcp"]))
        case "mcp.status":
            guard let mcp = decodeMCP(obj["mcp"]) else { return nil }
            return .mcpStatus(mcp)
        case "output.chunk":
            guard let text = obj["text"] as? String else { return nil }
            return .outputChunk(text)
        case "thought.chunk":
            guard let text = obj["text"] as? String else { return nil }
            return .thoughtChunk(text)
        case "tool.call":
            return .toolCall(
                id: (obj["tool_call_id"] as? String) ?? "",
                title: (obj["title"] as? String) ?? "",
                toolName: (obj["tool_name"] as? String) ?? "",
                status: (obj["status"] as? String) ?? ""
            )
        case "permission.request":
            guard let rid = obj["request_id"] as? String, !rid.isEmpty,
                  let rawOptions = obj["options"],
                  let optBytes = try? JSONSerialization.data(withJSONObject: rawOptions),
                  let options = try? JSONDecoder().decode([ClaudePermissionOption].self, from: optBytes) else {
                return nil
            }
            return .permissionRequest(ClaudePermissionRequest(
                requestID: rid,
                title: (obj["title"] as? String) ?? "Permission required",
                toolName: (obj["tool_name"] as? String) ?? "",
                options: options
            ))
        case "turn.done":
            return .turnDone(
                stopReason: (obj["stop_reason"] as? String) ?? "end_turn",
                output: (obj["output"] as? String) ?? ""
            )
        case "turn.cancelled":
            return .turnCancelled(
                stopReason: (obj["stop_reason"] as? String) ?? "cancelled",
                output: (obj["output"] as? String) ?? ""
            )
        case "error":
            return .error(
                code: (obj["code"] as? String) ?? "acp_error",
                detail: (obj["detail"] as? String) ?? "External Claude Code error"
            )
        case "closed":
            return .closed
        default:
            return nil
        }
    }
}

/// Runs sanitized one-shot `canopy-brain external-agent` commands without injecting Canopy Keychain secrets.
public enum ClaudeExternalAgentUtility {
    // The general launch plan permits an env fallback. External-agent commands
    // must have a runtime before Python can apply its own helper discovery rules.
    static func launchPlan(repoRoot: URL, pythonExecutable: String?) throws -> BrainLaunchPlan {
        guard let interpreter = pythonExecutable ?? BrainProcessManager.resolveRuntimePython(in: repoRoot) else {
            throw BrainProcessError.executableNotFound("python/bin/python3 or .venv/bin/python3")
        }
        let plan = try BrainProcessManager.makeLaunchPlan(repoRoot: repoRoot, pythonExecutable: interpreter)
        let target = URL(fileURLWithPath: plan.executablePath).resolvingSymlinksInPath()
        guard !["env", "sh", "bash", "zsh", "dash", "ksh", "csh", "tcsh", "fish"].contains(target.lastPathComponent),
              try target.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw BrainProcessError.executableNotFound(plan.executablePath)
        }
        // Keep the original venv path, even if its interpreter is a symlink.
        return plan
    }

    // Match external_claude._account_home without consulting HOME or shell startup files.
    private static func accountHome() throws -> String {
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 16_384)
        return try buffer.withUnsafeMutableBufferPointer { storage in
            guard getpwuid_r(getuid(), &entry, storage.baseAddress!, storage.count, &result) == 0,
                  let directory = result?.pointee.pw_dir, String(cString: directory).hasPrefix("/") else {
                throw BrainProtocolError.invalidEnvelope("Could not locate the account home for Claude Code.")
            }
            return String(cString: directory)
        }
    }

    static func sanitizedEnvironment(
        executablePath: String,
        brainSourcePath: String,
        mcpToken: String? = nil,
        extraEnv: [String: String] = [:],
        ambient: (String) -> String? = { getenv($0).map { String(cString: $0) } }
    ) throws -> [String: String] {
        // Python independently selects Claude and ACP from known installation
        // directories and builds the tool PATH from their parents and system bins.
        var env = [
            "HOME": try accountHome(), "PATH": "/usr/bin:/bin",
            "PYTHONPATH": brainSourcePath, "PYTHONNOUSERSITE": "1",
        ]
        for key in ["LANG", "LC_ALL", "TERM"] {
            env[key] = extraEnv[key] ?? ambient(key)
        }
        if let temp = ambient("TMPDIR"), temp.hasPrefix("/") { env["TMPDIR"] = temp }
        if let mcpToken, !mcpToken.isEmpty { env["CANOPY_MCP_TOKEN"] = mcpToken }
        return BrainProcessManager.pythonEnvironment(env, executablePath: executablePath)
    }

    public static func status(
        repoRoot: URL,
        optInEnabled: Bool,
        attachMCP: Bool = false,
        mcpToken: String? = nil,
        managedSettingsPath: URL? = nil,
        skipAuthCheck: Bool = false,
        pythonExecutable: String? = nil,
        extraEnv: [String: String] = [:]
    ) async throws -> ClaudeExternalAgentStatus {
        try await Task.detached(priority: .userInitiated) {
            let plan = try launchPlan(
                repoRoot: repoRoot,
                pythonExecutable: pythonExecutable
            )
            let process = Process()
            process.executableURL = URL(fileURLWithPath: plan.executablePath)
            var args = ["-m", "canopy_brain.cli", "external-agent", "status"]
            if optInEnabled { args.append("--enable-external-agent") }
            if attachMCP { args.append("--attach-mcp") }
            if skipAuthCheck { args.append("--skip-auth-check") }
            if let managedSettingsPath {
                args += ["--managed-settings", managedSettingsPath.path]
            }
            process.arguments = args
            process.currentDirectoryURL = repoRoot
            process.environment = try sanitizedEnvironment(
                executablePath: plan.executablePath,
                brainSourcePath: plan.brainSourcePath,
                mcpToken: attachMCP ? mcpToken : nil,
                extraEnv: extraEnv
            )
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            try process.run()
            let deadline = DispatchWorkItem {
                if process.isRunning { process.terminate() }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: deadline)
            defer { deadline.cancel() }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return try ClaudeExternalAgentStatus.decode(data)
        }.value
    }

    public static func login(
        method: ClaudeExternalAuthMethod = .claudeai,
        repoRoot: URL,
        optInEnabled: Bool,
        pythonExecutable: String? = nil,
        extraEnv: [String: String] = [:]
    ) async throws -> ClaudeExternalLoginReport {
        try await Task.detached(priority: .userInitiated) {
            let plan = try launchPlan(
                repoRoot: repoRoot,
                pythonExecutable: pythonExecutable
            )
            let process = Process()
            process.executableURL = URL(fileURLWithPath: plan.executablePath)
            var args = [
                "-m", "canopy_brain.cli", "external-agent", "login", "--method", method.rawValue,
            ]
            if optInEnabled { args.append("--enable-external-agent") }
            process.arguments = args
            process.currentDirectoryURL = repoRoot
            process.environment = try sanitizedEnvironment(
                executablePath: plan.executablePath,
                brainSourcePath: plan.brainSourcePath,
                mcpToken: nil,
                extraEnv: extraEnv
            )
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            try process.run()
            let deadline = DispatchWorkItem {
                if process.isRunning { process.terminate() }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 250, execute: deadline)
            defer { deadline.cancel() }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let report = try ClaudeExternalLoginReport.decode(data)
            if report.code == "signed_in" {
                guard process.terminationStatus == 0 else {
                    throw BrainProtocolError.invalidEnvelope("Claude sign-in exited unsuccessfully")
                }
            }
            return report
        }.value
    }
}

/// Interactive streaming session actor managing a local `canopy-brain external-agent run` bridge.
public actor ClaudeExternalAgentSession {
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var readerTask: Task<Void, Never>?
    private var continuation: AsyncStream<ClaudeExternalAgentEvent>.Continuation?
    private var sentHandoffIDs: Set<String> = []
    public private(set) var isRunning = false

    public init() {}

    public func start(
        repoRoot: URL,
        cwd: URL,
        optInEnabled: Bool,
        attachMCP: Bool = false,
        requireMCP: Bool = false,
        mcpToken: String? = nil,
        managedSettingsPath: URL? = nil,
        pythonExecutable: String? = nil,
        extraEnv: [String: String] = [:]
    ) throws -> AsyncStream<ClaudeExternalAgentEvent> {
        guard !isRunning else {
            throw BrainProtocolError.invalidEnvelope("An external Claude Code session is already running")
        }
        guard optInEnabled else {
            throw BrainProtocolError.invalidEnvelope("Enable the local Claude Code external agent opt-in first")
        }
        let plan = try ClaudeExternalAgentUtility.launchPlan(
            repoRoot: repoRoot,
            pythonExecutable: pythonExecutable
        )
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: plan.executablePath)
        var args = [
            "-m", "canopy_brain.cli", "external-agent", "run",
            "--enable-external-agent",
            "--cwd", cwd.path,
        ]
        if attachMCP { args.append("--attach-mcp") }
        if requireMCP { args.append("--require-mcp") }
        if let managedSettingsPath {
            args += ["--managed-settings", managedSettingsPath.path]
        }
        proc.arguments = args
        proc.currentDirectoryURL = repoRoot
        proc.environment = try ClaudeExternalAgentUtility.sanitizedEnvironment(
            executablePath: plan.executablePath,
            brainSourcePath: plan.brainSourcePath,
            mcpToken: attachMCP ? mcpToken : nil,
            extraEnv: extraEnv
        )

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        let (stream, cont) = AsyncStream<ClaudeExternalAgentEvent>.makeStream()
        try proc.run()

        self.process = proc
        self.stdinHandle = inPipe.fileHandleForWriting
        self.continuation = cont
        self.isRunning = true

        let outHandle = outPipe.fileHandleForReading
        readerTask = Task.detached(priority: .userInitiated) {
            var buffer = Data()
            while true {
                let chunk = outHandle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer[..<nl]
                    buffer.removeSubrange(...nl)
                    if let line = String(data: lineData, encoding: .utf8),
                       let event = ClaudeExternalAgentEvent.parse(line: line) {
                        cont.yield(event)
                    }
                }
            }
            if !buffer.isEmpty,
               let line = String(data: buffer, encoding: .utf8),
               let event = ClaudeExternalAgentEvent.parse(line: line) {
                cont.yield(event)
            }
            proc.waitUntilExit()
            await self.markExited(proc)
        }

        return stream
    }

    private func markExited(_ exited: Process) {
        guard process === exited else { return }
        isRunning = false
        try? stdinHandle?.close()
        stdinHandle = nil
        process = nil
        continuation?.yield(.closed)
        continuation?.finish()
        continuation = nil
    }

    private func sendJSON(_ payload: [String: Any]) throws {
        guard isRunning, let handle = stdinHandle else {
            throw BrainProtocolError.invalidEnvelope("External Claude Code session is not active")
        }
        let data = try JSONSerialization.data(withJSONObject: payload) + Data([0x0A])
        guard fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw BrainProtocolError.invalidEnvelope("Could not prepare the Claude Code connection")
        }
        do {
            try handle.write(contentsOf: data)
        } catch {
            throw BrainProtocolError.invalidEnvelope("Could not send to Claude Code. Reconnect and try again.")
        }
    }

    public func sendPrompt(_ text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw BrainProtocolError.invalidEnvelope("Prompt cannot be empty")
        }
        try sendJSON(["type": "prompt", "text": trimmed])
    }

    public func sendHandoff(_ package: ClaudeHandoffPackage) throws {
        guard !package.goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BrainProtocolError.invalidEnvelope("Handoff goal cannot be empty")
        }
        guard sentHandoffIDs.insert(package.handoffID).inserted else {
            throw BrainProtocolError.invalidEnvelope("This handoff was already sent; refusing to replay")
        }
        let encoded = try JSONEncoder().encode(package)
        guard let handoffDict = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
            throw BrainProtocolError.invalidEnvelope("Could not encode handoff payload")
        }
        try sendJSON(["type": "handoff", "handoff": handoffDict])
    }

    public func replyPermission(requestID: String, optionID: String?) throws {
        var payload: [String: Any] = ["type": "permission.reply", "request_id": requestID]
        if let optionID { payload["option_id"] = optionID }
        try sendJSON(payload)
    }

    public func cancel() {
        try? sendJSON(["type": "cancel"])
    }

    public func stop() async {
        try? sendJSON(["type": "close"])
        try? stdinHandle?.close()
        stdinHandle = nil
        guard let proc = process else { return }
        // Allow the bridge to cancel the turn and reap the adapter before escalating.
        for _ in 0..<80 where proc.isRunning {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if proc.isRunning { proc.terminate() }
        guard process === proc else { return }
        readerTask?.cancel()
        readerTask = nil
        markExited(proc)
    }
}
