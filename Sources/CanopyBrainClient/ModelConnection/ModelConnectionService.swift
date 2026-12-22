import Foundation

/// Share one instance per settings/session context. A later scan supersedes an earlier one.
public actor ModelConnectionService {
    private let root: URL
    private let presence: @Sendable (String) -> Bool?
    private var active: Task<ModelConnectionReport, Error>?
    private var revision = 0

    public init(repoRoot: URL, presence: @escaping @Sendable (String) -> Bool? = {
        KeychainStore().containsAccount($0)
    }) {
        root = repoRoot
        self.presence = presence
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
        answered: PlannerModelSelection? = nil
    ) async throws -> ModelConnectionReport {
        cancel()
        let generation = revision
        let task = Task.detached(priority: .userInitiated) { [root, presence] in
            try Task.checkCancellation()
            let accounts = ["openai-api": "OPENAI_API_KEY", "anthropic-api": "ANTHROPIC_API_KEY",
                            "gemini-api": "GEMINI_API_KEY", "openrouter-api": "OPENROUTER_API_KEY"]
            let request = ConnectionRequest(
                check_online: checkOnline?.rawValue,
                managed_billing: checkOnline != nil && creditsApprovedFor == checkOnline,
                stored_keys: accounts.compactMapValues(presence),
                verified_local: verifiedLocal,
                saved_api_model: savedAPIModel?.providerSpec
            )
            let data = try await Self.run(request, root: root, module: "canopy_brain.connections")
            try Task.checkCancellation()
            do {
                return try ModelConnectionReport(data: data, request: request, answered: answered)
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

    static func run<Request: Encodable & Sendable>(
        _ request: Request, root: URL, module: String,
        configure: @Sendable (Process) throws -> Void = { _ in }
    ) async throws -> Data {
        let input = try JSONEncoder().encode(request)
        guard input.count <= 65536 else { throw ModelConnectionError.requestTooLarge }
        let plan = try BrainProcessManager.makeLaunchPlan(repoRoot: root)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: plan.executablePath)
        process.arguments = (plan.executablePath == "/usr/bin/env" ? ["python3"] : []) +
            ["-m", module]
        process.currentDirectoryURL = root
        process.environment = PlannerProviderUtility.helperEnvironment(for: plan)
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try configure(process)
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
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: deadline)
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
            try Task.checkCancellation()
            guard process.terminationStatus == 0, !data.isEmpty else { throw ModelConnectionError.helperUnavailable }
            return data
        } onCancel: { stop() }
    }
}
