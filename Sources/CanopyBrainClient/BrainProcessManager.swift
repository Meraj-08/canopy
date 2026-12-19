import Foundation

public struct BrainLaunchPlan: Sendable, Equatable {
    public let executablePath: String
    public let arguments: [String]
    public let workingDirectory: String
    public let host: String
    public let port: Int
    public let providerChain: String
    public let maxSpendUSD: Double
    public let localOnly: Bool
    public let logFilePath: String

    public var websocketURL: URL {
        URL(string: "ws://\(host):\(port)/v1/session")!
    }
}

public enum BrainProcessError: Error, LocalizedError, Sendable, Equatable {
    case nonLoopbackHost(String)
    case invalidPort(Int)
    case executableNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .nonLoopbackHost(let h): "Refusing to spawn local brain on non-loopback host \(h)."
        case .invalidPort(let p): "Invalid brain port: \(p)."
        case .executableNotFound(let p): "Python executable not found at \(p)."
        }
    }
}

/// Spawns and supervises the local `canopy-brain` Python server on loopback, injecting Keychain
/// secrets strictly into the child process environment and stopping cleanly on app quit.
public actor BrainProcessManager {
    public static let knownKeyEnvVars = [
        "OPENAI_API_KEY",
        "ANTHROPIC_API_KEY",
        "GEMINI_API_KEY",
        "OPENROUTER_API_KEY",
        "CANOPY_DEXTER_KEY",
    ]

    private var process: Process?
    public private(set) var ownerToken: String?
    public private(set) var activePlan: BrainLaunchPlan?

    public init() {}

    public static func makeLaunchPlan(
        repoRoot: URL,
        host: String = "127.0.0.1",
        port: Int = 8765,
        providerChain: String = "fake:demo",
        maxSpendUSD: Double = 2.0,
        localOnly: Bool = false
    ) throws -> BrainLaunchPlan {
        guard host == "127.0.0.1" || host == "localhost" || host == "::1" else {
            throw BrainProcessError.nonLoopbackHost(host)
        }
        guard (1024...65535).contains(port) else {
            throw BrainProcessError.invalidPort(port)
        }
        let effectiveCap = maxSpendUSD.isFinite && maxSpendUSD > 0 ? maxSpendUSD : 2.0
        let venvPython = repoRoot.appendingPathComponent(".venv/bin/python3").path
        let executable = FileManager.default.isExecutableFile(atPath: venvPython) ? venvPython : "/usr/bin/env"
        var args: [String] = executable == "/usr/bin/env"
            ? ["python3", "-m", "canopy_brain.cli", "serve", "--host", host, "--port", "\(port)", "--provider", providerChain, "--max-cost", String(format: "%.6f", effectiveCap)]
            : ["-m", "canopy_brain.cli", "serve", "--host", host, "--port", "\(port)", "--provider", providerChain, "--max-cost", String(format: "%.6f", effectiveCap)]
        if localOnly {
            args.append("--local-only")
        }

        let logsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Canopy", isDirectory: true)
        let logFile = logsDir.appendingPathComponent("brain.log").path

        return BrainLaunchPlan(
            executablePath: executable,
            arguments: args,
            workingDirectory: repoRoot.path,
            host: host,
            port: port,
            providerChain: providerChain,
            maxSpendUSD: effectiveCap,
            localOnly: localOnly,
            logFilePath: logFile
        )
    }

    /// scripts/bundle.sh opts in via CANOPY_WHISPER_DIR. A user-configured
    /// recognizer always takes precedence over the bundled local pair.
    static func configureBundledSpeech(in env: inout [String: String], bundle: URL) {
        guard env["CANOPY_STT"]?.lowercased() ?? "local" == "local",
              env["CANOPY_WHISPER_MODEL"] == nil, env["CANOPY_WHISPER_BIN"] == nil else { return }
        let binary = bundle.appendingPathComponent("Contents/MacOS/whisper-cli").path
        let model = bundle.appendingPathComponent("Contents/Resources/ggml-base.bin").path
        guard FileManager.default.isExecutableFile(atPath: binary),
              FileManager.default.isReadableFile(atPath: model) else { return }
        env["CANOPY_WHISPER_BIN"] = binary
        env["CANOPY_WHISPER_MODEL"] = model
    }

    public func start(plan: BrainLaunchPlan, secrets: any SecretStoring) throws {
        stop()
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        self.ownerToken = token
        self.activePlan = plan

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: plan.executablePath)
        proc.arguments = plan.arguments
        proc.currentDirectoryURL = URL(fileURLWithPath: plan.workingDirectory)

        var env = ProcessInfo.processInfo.environment
        env["CANOPY_MCP_TOKEN"] = nil
        env["CANOPY_MCP_PAIRS"] = nil
        let brainSrc = URL(fileURLWithPath: plan.workingDirectory).appendingPathComponent("brain/src").path
        env["PYTHONPATH"] = brainSrc
        env["CANOPY_OWNER_TOKEN"] = token
        Self.configureBundledSpeech(in: &env, bundle: Bundle.main.bundleURL)
        for keyName in Self.knownKeyEnvVars {
            if let value = try? secrets.getSecret(for: keyName), !value.isEmpty {
                env[keyName] = value
            }
        }
        proc.environment = env

        let logURL = URL(fileURLWithPath: plan.logFilePath)
        try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        if let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile()
            proc.standardOutput = handle
            proc.standardError = handle
        }

        try proc.run()
        self.process = proc
    }

    public var isRunning: Bool {
        process?.isRunning ?? false
    }

    public func stop() {
        if let proc = process, proc.isRunning {
            proc.terminate()
        }
        process = nil
        activePlan = nil
    }
}
