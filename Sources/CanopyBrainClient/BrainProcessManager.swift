import Foundation

public enum BrainReadinessStatus: String, Sendable, Equatable, Codable {
    case ready
    case warning
    case blocked
}

public struct BrainReadinessCheck: Sendable, Equatable, Codable {
    public let id: String
    public let status: BrainReadinessStatus
    public let message: String
    public let remediation: String?

    public init(id: String, status: BrainReadinessStatus, message: String, remediation: String? = nil) {
        self.id = id
        self.status = status
        self.message = message
        self.remediation = remediation
    }
}

public struct BrainReadinessReport: Sendable, Equatable, Codable {
    public let checks: [BrainReadinessCheck]
    public let pythonPath: String?
    public let pythonVersion: String?
    public let brainSourcePath: String

    public init(
        checks: [BrainReadinessCheck],
        pythonPath: String?,
        pythonVersion: String?,
        brainSourcePath: String
    ) {
        self.checks = checks
        self.pythonPath = pythonPath
        self.pythonVersion = pythonVersion
        self.brainSourcePath = brainSourcePath
    }

    public var isReady: Bool {
        !checks.contains { $0.status == .blocked }
    }

    public var blockingChecks: [BrainReadinessCheck] {
        checks.filter { $0.status == .blocked }
    }

    public var warningChecks: [BrainReadinessCheck] {
        checks.filter { $0.status == .warning }
    }

    public var summary: String {
        let state = isReady ? (warningChecks.isEmpty ? "ready" : "ready with warnings") : "blocked"
        var lines = ["Brain launch readiness: \(state)"]
        for check in checks {
            let label = check.status.rawValue.uppercased()
            lines.append("  [\(label)] \(check.id): \(check.message)")
            if let remediation = check.remediation, !remediation.isEmpty {
                lines.append("          fix: \(remediation)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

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

    public var brainSourcePath: String {
        URL(fileURLWithPath: workingDirectory).appendingPathComponent("brain/src").path
    }

    public var isLoopbackHost: Bool {
        BrainProcessManager.isLoopbackHost(host)
    }

    public var usesLiveView: Bool { arguments.contains("--live") }

    public var websocketURL: URL {
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        return URL(string: "ws://\(formattedHost):\(port)/v1/session")!
    }

    /// The same launch on another port, or nil when the arguments do not name the port.
    func moved(to newPort: Int) -> BrainLaunchPlan? {
        guard let flag = arguments.firstIndex(of: "--port"), arguments.indices.contains(flag + 1) else { return nil }
        var moved = arguments
        moved[flag + 1] = "\(newPort)"
        return BrainLaunchPlan(
            executablePath: executablePath, arguments: moved, workingDirectory: workingDirectory, host: host,
            port: newPort, providerChain: providerChain, maxSpendUSD: maxSpendUSD, localOnly: localOnly,
            logFilePath: logFilePath
        )
    }
}

public enum SpeechHelperMode: String, Sendable, Equatable, Codable {
    case none
    case helperOnly = "helper-only"
    case legacyPair = "legacy-pair"
}

public struct BundledSpeechDiscovery: Sendable, Equatable {
    public let mode: SpeechHelperMode
    public let helperBinaryPath: String?
    public let bundledModelPath: String?
    public let hasLicense: Bool
    public let hasHelperManifest: Bool
    public let hasSelfTestFixture: Bool

    public init(
        mode: SpeechHelperMode,
        helperBinaryPath: String?,
        bundledModelPath: String?,
        hasLicense: Bool,
        hasHelperManifest: Bool = false,
        hasSelfTestFixture: Bool = false
    ) {
        self.mode = mode
        self.helperBinaryPath = helperBinaryPath
        self.bundledModelPath = bundledModelPath
        self.hasLicense = hasLicense
        self.hasHelperManifest = hasHelperManifest
        self.hasSelfTestFixture = hasSelfTestFixture
    }
}

public enum BrainProcessError: Error, LocalizedError, Sendable, Equatable {
    case nonLoopbackHost(String)
    case invalidPort(Int)
    case executableNotFound(String)
    case missingOwnerToken
    case portUnavailable(Int)
    case shuttingDown
    case readinessFailed(BrainReadinessReport)

    public var errorDescription: String? {
        switch self {
        case .nonLoopbackHost(let h): "Refusing to spawn local brain on non-loopback host \(h)."
        case .invalidPort(let p): "Invalid brain port: \(p)."
        case .executableNotFound(let p): "Python executable not found at \(p)."
        case .missingOwnerToken: "Refusing to launch local brain without a per-launch owner token."
        case .portUnavailable(let p): "Another program is using port \(p), and no other local port is free."
        case .shuttingDown: "Canopy is quitting."
        case .readinessFailed(let report): report.summary
        }
    }
}

/// Spawns and supervises the local `canopy-brain` Python server on loopback, injecting Keychain
/// secrets strictly into the child process environment and stopping cleanly on app quit.
public actor BrainProcessManager {
    public static let minimumPythonVersion = (major: 3, minor: 11)
    public static let minimumOwnerTokenLength = 32

    public static let knownKeyEnvVars = [
        "OPENAI_API_KEY",
        "ANTHROPIC_API_KEY",
        "GEMINI_API_KEY",
        "OPENROUTER_API_KEY",
        "CANOPY_DEXTER_KEY",
    ]

    private nonisolated let child = BrainChild()
    private var launchNumber = 0
    public private(set) var ownerToken: String?
    /// The plan as asked for. `activePlan` differs only in its port, when the requested one was busy.
    public private(set) var requestedPlan: BrainLaunchPlan?
    public private(set) var activePlan: BrainLaunchPlan?

    public init() {}

    public static func isLoopbackHost(_ host: String) -> Bool {
        host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    public static func generateOwnerToken() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    public static func isValidOwnerToken(_ token: String?) -> Bool {
        guard let token else { return false }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == token,
              trimmed.count >= minimumOwnerTokenLength,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return false
        }
        return true
    }

    public static func parsePythonVersion(_ output: String) -> (major: Int, minor: Int, patch: Int)? {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate = trimmed
            .split(whereSeparator: { $0.isWhitespace })
            .first(where: { $0.contains(".") && $0.first?.isNumber == true })
            .map(String.init) ?? trimmed
        let parts = candidate.split(separator: ".")
        guard parts.count >= 2,
              let major = Int(parts[0]),
              let minor = Int(parts[1]) else {
            return nil
        }
        let patch = parts.count >= 3 ? (Int(parts[2].prefix(while: { $0.isNumber })) ?? 0) : 0
        return (major, minor, patch)
    }

    public static func isSupportedPythonVersion(_ version: (major: Int, minor: Int, patch: Int)) -> Bool {
        version.major > minimumPythonVersion.major
            || (version.major == minimumPythonVersion.major && version.minor >= minimumPythonVersion.minor)
    }

    public static func probePythonVersion(at executablePath: String) -> String? {
        guard executablePath != "/usr/bin/env",
              executablePath.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: executablePath) else {
            return nil
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = [
            "-c",
            "import sys; print(f'{sys.version_info[0]}.{sys.version_info[1]}.{sys.version_info[2]}')"
        ]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
        } catch {
            return nil
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              let raw = String(data: data, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Resolves the preferred Python runtime inside a Canopy root directory.
    /// Checks a bundled relocatable runtime (`python/bin/python3`) first, then a
    /// developer checkout venv (`.venv/bin/python3`). Never falls back to system Python.
    public static func resolveRuntimePython(in root: URL) -> String? {
        let fm = FileManager.default
        let bundled = root.appendingPathComponent("python/bin/python3").path
        if fm.isExecutableFile(atPath: bundled) {
            return bundled
        }
        let venv = root.appendingPathComponent(".venv/bin/python3").path
        if fm.isExecutableFile(atPath: venv) {
            return venv
        }
        return nil
    }

    /// Returns true when the executable resides inside a sealed `.app/Contents/Resources` bundle.
    public static func isSealedBundleRuntime(executablePath: String) -> Bool {
        executablePath.contains("/Contents/Resources/python/")
            || executablePath.contains(".app/Contents/Resources/")
    }

    public static func makeLaunchPlan(
        repoRoot: URL,
        host: String = "127.0.0.1",
        port: Int = 8765,
        providerChain: String = "",
        maxSpendUSD: Double = 2.0,
        localOnly: Bool = true,
        pythonExecutable: String? = nil,
        subscriptionAllowCloud: Bool = false,
        subscriptionAllowFallback: Bool = false,
        subscriptionProviderBilling: String? = nil,
        liveView: Bool = false
    ) throws -> BrainLaunchPlan {
        guard isLoopbackHost(host) else {
            throw BrainProcessError.nonLoopbackHost(host)
        }
        guard (1024...65535).contains(port) else {
            throw BrainProcessError.invalidPort(port)
        }
        let hosted = selectsHostedAccount(providerChain)
        if hosted && (!maxSpendUSD.isFinite || maxSpendUSD <= 0) {
            throw HostedModelError.invalidSpendingLimit
        }
        let effectiveCap = maxSpendUSD.isFinite && maxSpendUSD > 0 ? maxSpendUSD : 2.0
        let capArgument = hosted ? String(effectiveCap) : String(format: "%.6f", effectiveCap)
        let executable: String
        if let pythonExecutable {
            let trimmed = pythonExecutable.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.hasPrefix("/"),
                  FileManager.default.isExecutableFile(atPath: trimmed) else {
                throw BrainProcessError.executableNotFound(pythonExecutable)
            }
            executable = trimmed
        } else {
            executable = resolveRuntimePython(in: repoRoot) ?? "/usr/bin/env"
        }
        let selections = providerChain.components(separatedBy: ",").map(PlannerModelSelection.init(providerSpec:))
        let providerChain: String
        if let first = selections.first ?? nil, first.routeID != "fake" {
            providerChain = selections.compactMap { $0 }.filter { $0.routeID != "fake" }
                .map(\.providerSpec).joined(separator: ",")
        } else {
            providerChain = ""
        }
        var args = executable == "/usr/bin/env" ? ["python3"] : []
        args += ["-m", "canopy_brain.cli", "serve", "--host", host, "--port", "\(port)"]
        if !providerChain.isEmpty { args += ["--provider", providerChain] }
        args += ["--max-cost", capArgument]
        if localOnly {
            args.append("--local-only")
        }

        if subscriptionAllowCloud { args.append("--subscription-allow-cloud") }
        if subscriptionAllowFallback { args.append("--subscription-allow-fallback") }
        if let subscriptionProviderBilling { args += ["--subscription-provider-billing", subscriptionProviderBilling] }
        if liveView, !localOnly, LiveView.supports(providers: providerChain.components(separatedBy: ",")) {
            args += ["--live", LiveView.provider]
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

    /// Evaluates clean-Mac launch-plan readiness without modifying system state, touching
    /// Keychain, or making network calls.
    public static func validateLaunchPlanReadiness(
        _ plan: BrainLaunchPlan,
        ownerToken: String?,
        pythonVersionProbe: ((String) -> String?)? = nil,
        signingIdentity: String? = nil
    ) -> BrainReadinessReport {
        let fm = FileManager.default
        var checks: [BrainReadinessCheck] = []

        // 1. Loopback-only host enforcement
        if isLoopbackHost(plan.host) {
            checks.append(BrainReadinessCheck(
                id: "loopback_host",
                status: .ready,
                message: "Brain bind host '\(plan.host)' is loopback-only."
            ))
        } else {
            checks.append(BrainReadinessCheck(
                id: "loopback_host",
                status: .blocked,
                message: "Host '\(plan.host)' is not a loopback address; refusing non-loopback brain bind.",
                remediation: "Set host to 127.0.0.1, localhost, or ::1."
            ))
        }

        // 2. Unprivileged port check
        if (1024...65535).contains(plan.port) {
            checks.append(BrainReadinessCheck(
                id: "port",
                status: .ready,
                message: "Port \(plan.port) is in the valid unprivileged range (1024-65535)."
            ))
        } else {
            checks.append(BrainReadinessCheck(
                id: "port",
                status: .blocked,
                message: "Port \(plan.port) is outside the valid unprivileged range (1024-65535).",
                remediation: "Choose a port between 1024 and 65535 (default: 8765)."
            ))
        }

        // 3. Per-launch owner token presence & minimum strength
        if isValidOwnerToken(ownerToken) {
            checks.append(BrainReadinessCheck(
                id: "owner_token",
                status: .ready,
                message: "Per-launch owner token is present (value redacted)."
            ))
        } else {
            let reason: String
            if ownerToken == nil || ownerToken?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
                reason = "Per-launch owner token is missing."
            } else {
                reason = "Per-launch owner token is invalid or shorter than \(minimumOwnerTokenLength) characters."
            }
            checks.append(BrainReadinessCheck(
                id: "owner_token",
                status: .blocked,
                message: reason,
                remediation: "Generate a fresh random per-launch token with BrainProcessManager.generateOwnerToken()."
            ))
        }

        // 4. Explicit Python 3.11+ binary path
        var resolvedPythonPath: String?
        var resolvedPythonVersion: String?
        if plan.executablePath == "/usr/bin/env" {
            checks.append(BrainReadinessCheck(
                id: "python_executable",
                status: .blocked,
                message: "Launch plan falls back to /usr/bin/env python3 instead of an explicit Python 3.11+ binary path.",
                remediation: "Create .venv with Python 3.11+ (e.g. python3.11 -m venv .venv) or pass an explicit pythonExecutable path."
            ))
        } else if !plan.executablePath.hasPrefix("/") {
            checks.append(BrainReadinessCheck(
                id: "python_executable",
                status: .blocked,
                message: "Python executable path '\(plan.executablePath)' is not an absolute path.",
                remediation: "Provide an explicit absolute path to a Python 3.11+ binary."
            ))
        } else if !fm.isExecutableFile(atPath: plan.executablePath) {
            checks.append(BrainReadinessCheck(
                id: "python_executable",
                status: .blocked,
                message: "Python executable not found or not executable at '\(plan.executablePath)'.",
                remediation: "Verify the Python 3.11+ binary exists and has execute permissions."
            ))
        } else {
            resolvedPythonPath = plan.executablePath
            checks.append(BrainReadinessCheck(
                id: "python_executable",
                status: .ready,
                message: "Explicit Python executable found at '\(plan.executablePath)'."
            ))

            if !plan.executablePath.contains("/.venv/") && !plan.executablePath.contains("/Contents/Resources/python/") {
                checks.append(BrainReadinessCheck(
                    id: "python_isolation",
                    status: .warning,
                    message: "Python executable is outside .venv and not bundled inside Canopy.app; clean-Mac dependency isolation is not guaranteed.",
                    remediation: "Prefer .venv/bin/python3 or a relocatable runtime under Canopy.app/Contents/Resources/python."
                ))
            }

            let probe = pythonVersionProbe ?? Self.probePythonVersion
            if let versionText = probe(plan.executablePath),
               let parsed = parsePythonVersion(versionText) {
                resolvedPythonVersion = "\(parsed.major).\(parsed.minor).\(parsed.patch)"
                if isSupportedPythonVersion(parsed) {
                    checks.append(BrainReadinessCheck(
                        id: "python_version",
                        status: .ready,
                        message: "Python version \(resolvedPythonVersion!) meets requirement (>= \(minimumPythonVersion.major).\(minimumPythonVersion.minor))."
                    ))
                } else {
                    checks.append(BrainReadinessCheck(
                        id: "python_version",
                        status: .blocked,
                        message: "Python version \(resolvedPythonVersion!) at '\(plan.executablePath)' is below required \(minimumPythonVersion.major).\(minimumPythonVersion.minor)+.",
                        remediation: "Install Python 3.11+ and recreate .venv with it."
                    ))
                }
            } else {
                checks.append(BrainReadinessCheck(
                    id: "python_version",
                    status: .blocked,
                    message: "Could not determine Python version for '\(plan.executablePath)'.",
                    remediation: "Ensure the Python executable runs cleanly and outputs a valid semantic version."
                ))
            }
        }

        // 5. Brain source/package availability
        let repoRootURL = URL(fileURLWithPath: plan.workingDirectory)
        let brainSrcURL = repoRootURL.appendingPathComponent("brain/src")
        let pkgInitURL = brainSrcURL.appendingPathComponent("canopy_brain/__init__.py")
        let pkgCLIURL = brainSrcURL.appendingPathComponent("canopy_brain/cli.py")
        let pyprojectURL = repoRootURL.appendingPathComponent("brain/pyproject.toml")

        if fm.isReadableFile(atPath: pkgInitURL.path) && fm.isReadableFile(atPath: pkgCLIURL.path) {
            checks.append(BrainReadinessCheck(
                id: "brain_package",
                status: .ready,
                message: "Found canopy_brain package sources at '\(brainSrcURL.path)'."
            ))
            if !fm.isReadableFile(atPath: pyprojectURL.path) {
                checks.append(BrainReadinessCheck(
                    id: "brain_pyproject",
                    status: .warning,
                    message: "Missing brain/pyproject.toml at '\(pyprojectURL.path)'; dependency metadata may be incomplete.",
                    remediation: "Ensure the complete brain/ directory is packaged alongside brain/src."
                ))
            }
        } else {
            checks.append(BrainReadinessCheck(
                id: "brain_package",
                status: .blocked,
                message: "Missing canopy_brain package files under '\(brainSrcURL.path)' (expected canopy_brain/__init__.py and canopy_brain/cli.py).",
                remediation: "Point workingDirectory at the Canopy repository root or bundle brain/src/canopy_brain."
            ))
        }

        // 6. Optional signing identity caveat reporting
        if let signingIdentity {
            let trimmed = signingIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == "-" || trimmed.lowercased() == "adhoc" || trimmed.lowercased() == "ad-hoc" {
                checks.append(BrainReadinessCheck(
                    id: "signing_identity",
                    status: .warning,
                    message: "App uses ad-hoc signing; rebuilds change CDHash and risk breaking TCC permission persistence across upgrades.",
                    remediation: "Sign release builds with a stable 'Developer ID Application: <Team>' identity."
                ))
            } else if trimmed.hasPrefix("Developer ID Application:") {
                checks.append(BrainReadinessCheck(
                    id: "signing_identity",
                    status: .ready,
                    message: "Developer ID Application signing identity configured (\(trimmed))."
                ))
            } else {
                checks.append(BrainReadinessCheck(
                    id: "signing_identity",
                    status: .warning,
                    message: "Non-Developer-ID signing identity (\(trimmed)); clean-Mac Gatekeeper and upgrade persistence may be restricted.",
                    remediation: "Use a 'Developer ID Application: <Team>' identity for clean-Mac distribution."
                ))
            }
        }

        return BrainReadinessReport(
            checks: checks,
            pythonPath: resolvedPythonPath,
            pythonVersion: resolvedPythonVersion,
            brainSourcePath: brainSrcURL.path
        )
    }

    /// Returns the bundled executable `Contents/MacOS/whisper-cli` URL if present.
    /// Evaluated dynamically so post-install changes are visible without caching.
    public static func whisperHelper(in bundle: URL = Bundle.main.bundleURL) -> URL? {
        let helperURL = bundle.appendingPathComponent("Contents/MacOS/whisper-cli")
        return FileManager.default.isExecutableFile(atPath: helperURL.path) ? helperURL : nil
    }

    /// Returns the bundled non-personal `Contents/Resources/whisper-self-test.wav` fixture URL if present.
    public static func whisperSelfTestFixture(in bundle: URL = Bundle.main.bundleURL) -> URL? {
        let fixtureURL = bundle.appendingPathComponent("Contents/Resources/whisper-self-test.wav")
        return FileManager.default.isReadableFile(atPath: fixtureURL.path) ? fixtureURL : nil
    }

    /// Inspects a Canopy app bundle's local Whisper helper layout without modifying state
    /// or touching unverified external paths. Supports no-voice, helper-only (V04), and
    /// legacy helper+model pair configurations.
    public static func discoverBundledSpeech(in bundle: URL) -> BundledSpeechDiscovery {
        let fm = FileManager.default
        let binary = bundle.appendingPathComponent("Contents/MacOS/whisper-cli").path
        let model = bundle.appendingPathComponent("Contents/Resources/ggml-base.bin").path
        let license = bundle.appendingPathComponent("Contents/Resources/whisper-license.txt").path
        let manifest = bundle.appendingPathComponent("Contents/Resources/whisper-helper-manifest.json").path
        let fixture = bundle.appendingPathComponent("Contents/Resources/whisper-self-test.wav").path

        let hasBinary = fm.isExecutableFile(atPath: binary)
        let hasModel = fm.isReadableFile(atPath: model)
        let hasLicense = fm.isReadableFile(atPath: license)
        let hasManifest = fm.isReadableFile(atPath: manifest)
        let hasFixture = fm.isReadableFile(atPath: fixture)

        if hasBinary && hasModel {
            return BundledSpeechDiscovery(
                mode: .legacyPair,
                helperBinaryPath: binary,
                bundledModelPath: model,
                hasLicense: hasLicense,
                hasHelperManifest: hasManifest,
                hasSelfTestFixture: hasFixture
            )
        }
        if hasBinary {
            return BundledSpeechDiscovery(
                mode: .helperOnly,
                helperBinaryPath: binary,
                bundledModelPath: nil,
                hasLicense: hasLicense,
                hasHelperManifest: hasManifest,
                hasSelfTestFixture: hasFixture
            )
        }
        return BundledSpeechDiscovery(
            mode: .none,
            helperBinaryPath: nil,
            bundledModelPath: nil,
            hasLicense: hasLicense,
            hasHelperManifest: hasManifest,
            hasSelfTestFixture: hasFixture
        )
    }

    /// Validates that a caller-supplied external model path is absolute, readable,
    /// non-empty, and points to a regular file (never a symlink or directory).
    public static func isValidExternalModelPath(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == path,
              path.hasPrefix("/"),
              !path.contains("\0"),
              path.rangeOfCharacter(from: .newlines) == nil else {
            return false
        }
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let fileType = attrs[.type] as? FileAttributeType,
              fileType == .typeRegular,
              let size = attrs[.size] as? NSNumber,
              size.int64Value > 0 else {
            return false
        }
        return fm.isReadableFile(atPath: path)
    }

    /// scripts/bundle.sh supports no-voice, helper-only (V04), and legacy helper+model
    /// configurations. Explicit CANOPY_STT, CANOPY_WHISPER_BIN, and CANOPY_WHISPER_MODEL
    /// environment variables always take precedence and are never silently overridden.
    static func configureBundledSpeech(
        in env: inout [String: String],
        bundle: URL,
        verifiedExternalModelPath: String? = nil,
        managedVoiceRoutes: Bool = false
    ) {
        guard env["CANOPY_STT"]?.lowercased() ?? "local" == "local",
              env["CANOPY_WHISPER_MODEL"] == nil,
              env["CANOPY_WHISPER_BIN"] == nil else { return }

        let discovery = discoverBundledSpeech(in: bundle)
        guard let binary = discovery.helperBinaryPath else { return }

        if let external = verifiedExternalModelPath {
            guard isValidExternalModelPath(external) else { return }
            env["CANOPY_WHISPER_BIN"] = binary
            env["CANOPY_WHISPER_MODEL"] = external
            return
        }

        if discovery.mode == .helperOnly || managedVoiceRoutes {
            env["CANOPY_WHISPER_BIN"] = binary
            return
        }

        if discovery.mode == .legacyPair, let model = discovery.bundledModelPath {
            env["CANOPY_WHISPER_BIN"] = binary
            env["CANOPY_WHISPER_MODEL"] = model
        }
    }

    static func inheritedEnvironment(
        usesPlan: Bool, from source: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        guard usesPlan else { return source }
        let names = PlannerProviderUtility.inheritedNames + [
            "CANOPY_STT", "CANOPY_WHISPER_BIN", "CANOPY_WHISPER_MODEL", "CANOPY_WHISPER_SERVER_URL",
        ]
        var environment = source.filter { names.contains($0.key) }
        environment["PATH"] = PlannerProviderUtility.searchPath(source["PATH"] ?? "")
        return environment
    }

    public func start(
        plan: BrainLaunchPlan,
        secrets: any SecretStoring,
        verifiedExternalModelPath: String? = nil,
        claudeSDK: Bool = false,
        approvedHostedModel: HostedModel? = nil
    ) async throws {
        launchNumber += 1
        let launch = launchNumber
        await stopChild()
        // A newer start or stop arrived while the old brain was closing.
        guard launch == launchNumber else { throw CancellationError() }
        let requested = plan
        let plan = try Self.planOnFreePort(requested)
        let token = Self.generateOwnerToken()
        let readiness = Self.validateLaunchPlanReadiness(plan, ownerToken: token)
        guard readiness.isReady else {
            throw BrainProcessError.readinessFailed(readiness)
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: plan.executablePath)
        proc.arguments = plan.arguments
        proc.currentDirectoryURL = URL(fileURLWithPath: plan.workingDirectory)

        // A plan runs a company's own tool below this process. It gets no key and nothing unlisted.
        let usesPlan = ModelAccountCheck.usesPlan(plan.providerChain)
        var env = Self.inheritedEnvironment(usesPlan: usesPlan || claudeSDK)
        env["CANOPY_CLAUDE_SDK_KEY"] = nil
        if claudeSDK {
            #if DEBUG
            guard plan.providerChain == "anthropic:claude-sonnet-5-6", !plan.localOnly,
                  approvedHostedModel == nil, plan.maxSpendUSD > 0 else { throw HostedModelError.consentRequired }
            guard let key = try secrets.getSecret(for: "ANTHROPIC_API_KEY"),
                  !key.isEmpty, !key.contains(where: { $0.isWhitespace }) else { throw HostedModelError.keyRequired }
            env["CANOPY_CLAUDE_SDK_KEY"] = key
            #else
            throw HostedModelError.consentRequired
            #endif
        }
        env["CANOPY_MCP_TOKEN"] = nil
        env["CANOPY_MCP_PAIRS"] = nil
        let brainSrc = URL(fileURLWithPath: plan.workingDirectory).appendingPathComponent("brain/src").path
        env["PYTHONPATH"] = brainSrc
        if Self.isSealedBundleRuntime(executablePath: plan.executablePath)
            || brainSrc.contains("/Contents/Resources/") {
            env["PYTHONNOUSERSITE"] = "1"
            env["PYTHONDONTWRITEBYTECODE"] = "1"
        }
        env["CANOPY_OWNER_TOKEN"] = token
        Self.configureBundledSpeech(
            in: &env,
            bundle: Bundle.main.bundleURL,
            verifiedExternalModelPath: verifiedExternalModelPath,
            managedVoiceRoutes: true
        )
        try Self.configureHostedAccount(in: &env, plan: plan, approved: approvedHostedModel, secrets: secrets)
        for keyName in Self.knownKeyEnvVars where approvedHostedModel == nil && !usesPlan && !claudeSDK {
            if let value = try? secrets.getSecret(for: keyName), !value.isEmpty {
                env[keyName] = value
            }
        }
        self.ownerToken = token
        proc.environment = env

        let logURL = URL(fileURLWithPath: plan.logFilePath)
        try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        if let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile()
            if plan.port != requested.port {
                // Never stop whatever holds the port: it is not a child of this launch.
                handle.write(Data("""
                Port \(requested.port) is already in use, possibly by a brain left over from an earlier Canopy. \
                Leaving it alone and using port \(plan.port).

                """.utf8))
            }
            proc.standardOutput = handle
            proc.standardError = handle
        }

        try child.launch(proc)
        activePlan = plan
        requestedPlan = requested
    }

    public var isRunning: Bool { child.isRunning }

    public func stop() async {
        launchNumber += 1
        await stopChild()
    }

    /// Stops this app's brain before returning, and refuses later launches. For app quit, where
    /// nothing asynchronous gets to run. Returns false if the child is somehow still alive.
    @discardableResult
    public nonisolated func stopForQuit() -> Bool {
        child.stop(permanently: true)
    }

    private func stopChild() async {
        activePlan = nil
        requestedPlan = nil
        let child = child
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                child.stop()
                done.resume()
            }
        }
    }

    static func planOnFreePort(_ plan: BrainLaunchPlan) throws -> BrainLaunchPlan {
        if LoopbackPort.isFree(plan.port, host: plan.host) { return plan }
        for _ in 0..<5 {
            guard let port = LoopbackPort.unused(), LoopbackPort.isFree(port, host: plan.host) else { continue }
            if let moved = plan.moved(to: port) { return moved }
        }
        throw BrainProcessError.portUnavailable(plan.port)
    }
}
