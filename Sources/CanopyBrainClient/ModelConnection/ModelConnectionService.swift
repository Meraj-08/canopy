import Foundation

/// Share one instance per settings/session context. A later scan supersedes an earlier one.
public actor ModelConnectionService {
    public nonisolated let sessionID: UUID
    private let root: URL
    private let keyRevision: @Sendable (String) -> UUID?
    private let presence: @Sendable (String) -> Bool?
    private var active: Task<ModelConnectionReport, Error>?
    private var revision = 0

    public init(repoRoot: URL, sessionID: UUID = UUID(),
                presence: @escaping @Sendable (String) -> Bool? = { KeychainStore().containsAccount($0) }) {
        self.init(repoRoot: repoRoot, sessionID: sessionID,
                  keyRevision: { KeychainStore().keyRevision(for: $0) }, presence: presence)
    }

    public init(repoRoot: URL, sessionID: UUID = UUID(),
                keyRevision: @escaping @Sendable (String) -> UUID?,
                presence: @escaping @Sendable (String) -> Bool?) {
        self.sessionID = sessionID
        root = repoRoot
        self.presence = presence
        self.keyRevision = keyRevision
    }

    public func cancel() {
        revision += 1
        active?.cancel()
        active = nil
    }

    /// Leave checkOnline nil for passive discovery. Only pass verified local-only chat IDs
    /// and the exact model that answered successfully in this session.
    public func discover(
        checkOnline: ModelAccountCheck? = nil,
        creditsApprovedFor: ModelAccountCheck? = nil,
        verifiedLocal: [String: [String]] = [:],
        savedAPIModel: PlannerModelSelection? = nil,
        answered: ModelReplyProof? = nil,
        compatible: CompatibleServer? = nil
    ) async throws -> ModelConnectionReport {
        cancel()
        let generation = revision
        let task = Task.detached(priority: .userInitiated) { [root, presence, sessionID, keyRevision] in
            try Task.checkCancellation()
            _ = try Self.runtimePlan(root: root)
            var accounts = ["openai-api": "OPENAI_API_KEY", "anthropic-api": "ANTHROPIC_API_KEY",
                            "gemini-api": "GEMINI_API_KEY", "openrouter-api": "OPENROUTER_API_KEY",
                            "deepseek-api": "DEEPSEEK_API_KEY"]
            accounts["compatible-api"] = compatible?.keychainAccount
            let request = ConnectionRequest(
                check_online: checkOnline?.rawValue,
                managed_billing: checkOnline != nil && creditsApprovedFor == checkOnline,
                stored_keys: accounts.compactMapValues(presence),
                verified_local: verifiedLocal,
                saved_api_model: savedAPIModel?.providerSpec, compatible: compatible
            )
            let data = try await Self.run(request, root: root, module: "canopy_brain.connections")
            try Task.checkCancellation()
            do {
                let account = answered.flatMap { ModelReplyAccount(provider: $0.model.routeID) }
                return try ModelConnectionReport(data: data, request: request, answered: answered,
                                                 sessionID: sessionID, keyRevision: account.flatMap { keyRevision(answered?.compatible?.keychainAccount ?? $0.rawValue) })
            } catch {
                throw ModelConnectionError.invalidReport
            }
        }
        active = task
        defer { if generation == revision { active = nil } }
        return try await withTaskCancellationHandler {
            let result = try await task.value
            try Task.checkCancellation()
            guard generation == revision else { throw CancellationError() }
            return result
        } onCancel: {
            task.cancel()
        }
    }

    static func send(_ input: Data, to handle: FileHandle) throws {
        guard fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw ModelConnectionError.helperUnavailable
        }
        do {
            try handle.write(contentsOf: input)
            try handle.close()
        } catch {
            throw ModelConnectionError.helperUnavailable
        }
    }

    /// Only the supplied installation's bundled runtime or checkout venv may
    /// receive a request. Resolve links for validation but launch via the venv.
    private static func runtimePlan(root: URL) throws -> BrainLaunchPlan {
        guard root.isFileURL, let path = BrainProcessManager.resolveRuntimePython(in: root) else {
            throw ModelConnectionError.helperUnavailable
        }
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard target.lastPathComponent.lowercased().wholeMatch(of: /python(3(\.[0-9]+)?t?)?/) != nil,
              (try? target.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let plan = try? BrainProcessManager.makeLaunchPlan(repoRoot: root, pythonExecutable: path),
              plan.executablePath == path else {
            throw ModelConnectionError.helperUnavailable
        }
        return plan
    }

    static func run<Request: Encodable & Sendable>(
        _ request: Request, root: URL, module: String,
        authorization: ModelReplyAuthorization? = nil,
        configureAPI: ModelReplyCheckService.ConfigureAPI? = nil, timeout: TimeInterval = 55
    ) async throws -> Data {
        let input = try JSONEncoder().encode(request)
        guard input.count <= 65536 else { throw ModelConnectionError.requestTooLarge }
        let plan = try runtimePlan(root: root)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: plan.executablePath)
        process.arguments = ["-m", module]
        process.currentDirectoryURL = root
        var environment = PlannerProviderUtility.helperEnvironment(for: plan)
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        if let authorization {
            let denied = ModelReplyCheckError.rejected("auth_required")
            guard module == "canopy_brain.connection_reply", let configureAPI,
                  ModelReplyAccount(provider: authorization.model.routeID) == authorization.account else {
                throw denied
            }
            var attempted = false
            var accepted = false
            do {
                try configureAPI(authorization) { receipt, value in
                    accepted = false
                    defer { attempted = true }
                    guard !attempted, receipt == authorization, !value.isEmpty,
                          !value.utf8.contains(0) else { throw denied }
                    environment[authorization.account.rawValue] = value
                    accepted = true
                }
            } catch {
                try Task.checkCancellation()
                throw denied
            }
            guard accepted else { throw denied }
            // The synchronous store lookup may have outlived the runtime.
            guard try runtimePlan(root: root).executablePath == plan.executablePath else {
                throw ModelConnectionError.helperUnavailable
            }
        }
        process.environment = environment
        try Task.checkCancellation()
        try process.run()
        let stop: @Sendable () -> Void = {
            guard process.isRunning else { return }
            process.terminate()
            // Allow the Python signal handler to reap its own tools before escalation.
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        let deadline = DispatchWorkItem(block: stop)
        let expires = DispatchTime.now() + timeout
        DispatchQueue.global().asyncAfter(deadline: expires, execute: deadline)
        defer {
            deadline.cancel()
            stop()
            try? stdin.fileHandleForWriting.close()
            try? stdout.fileHandleForReading.close()
        }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try send(input, to: stdin.fileHandleForWriting)
            var data = Data()
            while let chunk = try stdout.fileHandleForReading.read(upToCount: 16384), !chunk.isEmpty {
                guard data.count + chunk.count <= 4_194_304 else { throw ModelConnectionError.invalidReport }
                data.append(chunk)
            }
            process.waitUntilExit()
            let expired = DispatchTime.now() >= expires
            if authorization != nil, !data.isEmpty,
               Task.isCancelled || expired || process.terminationStatus != 0 {
                // Never accept a partial answer. Let the caller validate any
                // reservation already written before the process was stopped.
                throw InterruptedReply(output: data, expired: expired)
            }
            try Task.checkCancellation()
            guard !expired else { throw ModelConnectionError.timedOut }
            guard process.terminationStatus == 0, !data.isEmpty else { throw ModelConnectionError.helperUnavailable }
            return data
        } onCancel: { stop() }
    }
}
