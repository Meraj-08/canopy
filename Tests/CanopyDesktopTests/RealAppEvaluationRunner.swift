import AppKit
import ApplicationServices
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
@testable import CanopyDesktop

// Test-target opt-in real-app evaluation infrastructure. Never bundled in Canopy.app.
// MARK: - Core Evaluation Contract

enum RealAppExecutionMode: String, Codable, Equatable, Sendable, CaseIterable {
    case dryRun = "dry_run"
    case simulated = "simulated"
    case live = "live"
}

/// Strictly separated outcome buckets. Simulated, blocked, and live outcomes are NEVER pooled.
enum RealAppOutcomeBucket: String, Codable, Equatable, Sendable, CaseIterable {
    case simulated = "simulated"
    case blocked = "blocked"
    case live = "live"
}

enum RealAppPermission: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case accessibility = "accessibility"
    case screenRecording = "screen_recording"
    case inputMonitoring = "input_monitoring"
    case automation = "automation"
}

struct RealAppPermissionSnapshot: Codable, Equatable, Sendable {
    let accessibility: Bool
    let screenRecording: Bool
    let inputMonitoring: Bool
    let automation: Bool

    init(
        accessibility: Bool,
        screenRecording: Bool = false,
        inputMonitoring: Bool = false,
        automation: Bool = false
    ) {
        self.accessibility = accessibility
        self.screenRecording = screenRecording
        self.inputMonitoring = inputMonitoring
        self.automation = automation
    }

    /// Read-only permission check. Never prompts for or mutates OS permissions.
    static func currentReadOnly(automationGranted: Bool = false) -> Self {
        Self(
            accessibility: AXIsProcessTrusted(),
            screenRecording: CGPreflightScreenCaptureAccess(),
            inputMonitoring: CGPreflightListenEventAccess(),
            automation: automationGranted
        )
    }

    func isGranted(_ permission: RealAppPermission) -> Bool {
        switch permission {
        case .accessibility: accessibility
        case .screenRecording: screenRecording
        case .inputMonitoring: inputMonitoring
        case .automation: automation
        }
    }

    func missing(from required: [RealAppPermission]) -> [RealAppPermission] {
        required.filter { !isGranted($0) }
    }
}

struct RealAppEnvironment: Equatable, Sendable {
    let permissions: RealAppPermissionSnapshot
    let installedBundles: Set<String>
    let runningInstanceCounts: [String: Int]
    let liveOptIn: Bool
    let liveAuthorizationToken: String?
    let fixtureSignals: [String]

    init(
        permissions: RealAppPermissionSnapshot,
        installedBundles: Set<String> = [MacApp.textEdit.bundle],
        runningInstanceCounts: [String: Int] = [:],
        liveOptIn: Bool = false,
        liveAuthorizationToken: String? = nil,
        fixtureSignals: [String] = []
    ) {
        self.permissions = permissions
        self.installedBundles = installedBundles
        self.runningInstanceCounts = runningInstanceCounts
        self.liveOptIn = liveOptIn
        self.liveAuthorizationToken = liveAuthorizationToken
        self.fixtureSignals = fixtureSignals.sorted()
    }

    @MainActor
    static func currentReadOnly(
        liveOptIn: Bool = false,
        liveAuthorizationToken: String? = nil,
        extraBundles: [String] = []
    ) -> Self {
        let workspace = NSWorkspace.shared
        let allBundles = Set(MacApp.allCases.map(\.bundle) + extraBundles)
        var installed = Set<String>()
        var running = [String: Int]()
        for bundle in allBundles {
            if workspace.urlForApplication(withBundleIdentifier: bundle) != nil {
                installed.insert(bundle)
            }
            running[bundle] = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).count
        }
        return Self(
            permissions: .currentReadOnly(),
            installedBundles: installed,
            runningInstanceCounts: running,
            liveOptIn: liveOptIn,
            liveAuthorizationToken: liveAuthorizationToken,
            fixtureSignals: detectedEnvironmentFixtureSignals()
        )
    }

    static func detectedEnvironmentFixtureSignals(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        let keys = [
            "XCTestConfigurationFilePath",
            "CANOPY_TEST_BRAIN_PYTHON",
            "CANOPY_DOCUMENT_TEST",
            "CANOPY_WEB_SMOKE",
            "CANOPY_VISION_TEST",
        ]
        return keys.filter { environment[$0] != nil }.map { "environment:\($0)" }.sorted()
    }
}

struct RealAppScenario: Codable, Equatable, Sendable {
    let id: String
    let appID: String
    let bundleID: String
    let title: String
    let payloadText: String
    let decoyText: String
    let requiredPermissions: [RealAppPermission]
    let requiresCleanAppIsolation: Bool

    init(
        id: String,
        appID: String,
        bundleID: String,
        title: String,
        payloadText: String,
        decoyText: String = "Canopy decoy document. Must remain untouched.\n",
        requiredPermissions: [RealAppPermission],
        requiresCleanAppIsolation: Bool = true
    ) {
        self.id = id
        self.appID = appID
        self.bundleID = bundleID
        self.title = title
        self.payloadText = payloadText
        self.decoyText = decoyText
        self.requiredPermissions = requiredPermissions
        self.requiresCleanAppIsolation = requiresCleanAppIsolation
    }
}

struct RealAppPreflightResult: Codable, Equatable, Sendable {
    let ready: Bool
    let missingPermissions: [RealAppPermission]
    let blockers: [String]
    let appInstalled: Bool
    let conflictingInstances: Int
    let liveOptInGranted: Bool
    let preflightMs: Double
}

struct RealAppReadbackEvidence: Codable, Equatable, Sendable {
    let diskMatches: Bool?
    let decoyIntact: Bool?
    let unexpectedFiles: [String]
    let editorOutcome: String?
    let exactEditorVerified: Bool?
    let readbackMs: Double?
}

struct RealAppCleanupVerification: Codable, Equatable, Sendable {
    let attempted: Bool
    let verified: Bool
    let leftoverPaths: [String]
    let decoyIntactBeforeCleanup: Bool?
    let cleanupMs: Double?
}

struct RealAppTrialMetrics: Codable, Equatable, Sendable {
    let wrongTargetCount: Int
    let duplicateCount: Int
    let falseCompletionCount: Int
    let actionsAttempted: Int
    let preflightMs: Double?
    let fixtureSetupMs: Double?
    let executionMs: Double?
    let readbackMs: Double?
    let cleanupMs: Double?
    let totalMs: Double?
}

struct RealAppTrialResult: Codable, Equatable, Sendable {
    let runID: String
    let scenarioID: String
    let appID: String
    let bundleID: String
    let executionMode: RealAppExecutionMode
    let outcomeBucket: RealAppOutcomeBucket
    let verdict: String
    let passed: Bool
    let claimedCompleted: Bool
    let independentlyVerified: Bool
    let blockerReason: String?
    let missingPermissions: [RealAppPermission]
    let preflight: RealAppPreflightResult
    let readback: RealAppReadbackEvidence
    let cleanup: RealAppCleanupVerification
    let metrics: RealAppTrialMetrics
    let deliverySummary: String?
    let fixtureSignals: [String]
}

struct RealAppLatencySummary: Codable, Equatable, Sendable {
    let sampleCount: Int
    let missingCount: Int
    let p50Ms: Double?
    let p95Ms: Double?
    let maxMs: Double?

    static func compute(_ values: [Double?]) -> Self {
        let valid = values.compactMap { v -> Double? in
            guard let v, v.isFinite, v >= 0 else { return nil }
            return v
        }.sorted()
        guard !valid.isEmpty else {
            return Self(sampleCount: 0, missingCount: values.count, p50Ms: nil, p95Ms: nil, maxMs: nil)
        }
        func percentile(_ pct: Double) -> Double {
            let rank = max(1, min(valid.count, Int(ceil((pct / 100.0) * Double(valid.count)))))
            return (valid[rank - 1] * 100.0).rounded() / 100.0
        }
        let peak = ((valid.last ?? 0.0) * 100.0).rounded() / 100.0
        return Self(
            sampleCount: valid.count,
            missingCount: values.count - valid.count,
            p50Ms: percentile(50.0),
            p95Ms: percentile(95.0),
            maxMs: peak
        )
    }
}

struct RealAppBucketLatencies: Codable, Equatable, Sendable {
    let totalMs: RealAppLatencySummary
    let preflightMs: RealAppLatencySummary
    let readbackMs: RealAppLatencySummary
    let cleanupMs: RealAppLatencySummary
}

struct RealAppBucketSummary: Codable, Equatable, Sendable {
    let status: String
    let total: Int
    let passed: Int
    let failed: Int
    let dryRunVerified: Int
    let blockedByPermission: Int
    let blockedByOptIn: Int
    let blockedByEnvironment: Int
    let wrongTargetCount: Int
    let duplicateCount: Int
    let falseCompletionCount: Int
    let actionsAttempted: Int
    let cleanupVerifiedCount: Int
    let cleanupFailedCount: Int
    let latencyMs: RealAppBucketLatencies

    static func summarize(
        bucket: RealAppOutcomeBucket,
        trials: [RealAppTrialResult],
        liveAuthorized: Bool
    ) -> Self {
        let status: String
        if trials.isEmpty {
            if bucket == .live && !liveAuthorized {
                status = "not_authorized"
            } else {
                status = "not_run"
            }
        } else {
            status = "measured"
        }
        return Self(
            status: status,
            total: trials.count,
            passed: trials.filter { $0.passed && $0.verdict != "dry_run_verified" }.count,
            failed: trials.filter { !$0.passed && bucket != .blocked }.count,
            dryRunVerified: trials.filter { $0.verdict == "dry_run_verified" }.count,
            blockedByPermission: trials.filter { $0.verdict == "blocked_permission" }.count,
            blockedByOptIn: trials.filter { $0.verdict == "blocked_opt_in" }.count,
            blockedByEnvironment: trials.filter {
                $0.verdict == "blocked_environment" || $0.verdict == "blocked_untrusted"
            }.count,
            wrongTargetCount: trials.reduce(0) { $0 + $1.metrics.wrongTargetCount },
            duplicateCount: trials.reduce(0) { $0 + $1.metrics.duplicateCount },
            falseCompletionCount: trials.reduce(0) { $0 + $1.metrics.falseCompletionCount },
            actionsAttempted: trials.reduce(0) { $0 + $1.metrics.actionsAttempted },
            cleanupVerifiedCount: trials.filter { $0.cleanup.verified }.count,
            cleanupFailedCount: trials.filter { !$0.cleanup.verified }.count,
            latencyMs: RealAppBucketLatencies(
                totalMs: .compute(trials.map(\.metrics.totalMs)),
                preflightMs: .compute(trials.map(\.metrics.preflightMs)),
                readbackMs: .compute(trials.map(\.metrics.readbackMs)),
                cleanupMs: .compute(trials.map(\.metrics.cleanupMs))
            )
        )
    }
}

struct RealAppSeparatedOutcomes: Codable, Equatable, Sendable {
    let simulated: RealAppBucketSummary
    let blocked: RealAppBucketSummary
    let live: RealAppBucketSummary
}

struct RealAppEvaluationReport: Codable, Equatable, Sendable {
    static let schemaVersion = "canopy.real_app_eval.v1"
    static let policy = "strictly_separate_simulated_blocked_live_never_pooled"

    let schema: String
    let poolingPolicy: String
    let runID: String
    let requestedMode: RealAppExecutionMode
    let liveAuthorized: Bool
    let registeredApps: [String]
    let outcomes: RealAppSeparatedOutcomes
    let trials: [RealAppTrialResult]
}

// MARK: - Scoped Disposable Workspace

enum ScopedWorkspaceError: Error, LocalizedError, Equatable, Sendable {
    case nonEmptyDirectory
    case symlinkRejected
    case markerMismatch
    case creationFailed(String)
    case setupFailed(RealAppCleanupVerification)

    var errorDescription: String? {
        switch self {
        case .nonEmptyDirectory: "Disposable evaluation workspace must be new and empty."
        case .symlinkRejected: "Refused symlinked path in disposable evaluation workspace."
        case .markerMismatch: "Disposable evaluation workspace marker is missing or mismatched."
        case .setupFailed: "Disposable fixture setup failed."
        case .creationFailed(let detail): "Could not create disposable evaluation workspace: \(detail)"
        }
    }
}

/// Private (0o700), marker-pinned disposable fixture root with decoy isolation and cleanup proof.
final class ScopedDisposableWorkspace {
    static let markerFilename = ".canopy-real-app-eval-marker"
    static let decoyFilename = "Decoy.txt"

    struct Marker: Codable, Equatable, Sendable {
        let schema: Int
        let runID: String
        let scenarioID: String
        let appID: String
    }

    let rootURL: URL
    let supportURL: URL
    let decoyURL: URL
    let markerURL: URL
    let decoySHA256: String
    let expectedMarker: Marker
    enum Operation { case marker, decoy, draft, cleanup }
    typealias Checkpoint = (Operation, URL) throws -> Void
    private let checkpoint: Checkpoint
    private let identity: stat
    private var cleaned = false

    init(
        parent: URL,
        runID: UUID,
        scenarioID: String,
        appID: String,
        decoyText: String,
        checkpoint: @escaping Checkpoint = { _, _ in }
    ) throws {
        let manager = FileManager.default
        let resolvedParent = parent.resolvingSymlinksInPath()
        let safeScenario = scenarioID.replacingOccurrences(of: "/", with: "_")
        let root = resolvedParent.appendingPathComponent("canopy-eval-\(safeScenario)-\(runID.uuidString)", isDirectory: true)
        if manager.fileExists(atPath: root.path) {
            throw ScopedWorkspaceError.nonEmptyDirectory
        }
        guard mkdir(root.path, 0o700) == 0 else {
            throw ScopedWorkspaceError.creationFailed(String(cString: strerror(errno)))
        }
        let support = root.appendingPathComponent("support", isDirectory: true)
        let marker = Marker(schema: 1, runID: runID.uuidString, scenarioID: scenarioID, appID: appID)
        let markerURL = root.appendingPathComponent(Self.markerFilename)
        let decoyURL = root.appendingPathComponent(Self.decoyFilename)
        let decoyData = Data(decoyText.utf8)
        var created = stat()
        do {
            guard lstat(root.path, &created) == 0, mkdir(support.path, 0o700) == 0 else {
                throw ScopedWorkspaceError.creationFailed("support dir")
            }
            try Self.writePrivateFile(JSONEncoder().encode(marker), to: markerURL) {
                try checkpoint(.marker, markerURL)
            }
            try Self.writePrivateFile(decoyData, to: decoyURL) {
                try checkpoint(.decoy, decoyURL)
            }
        } catch {
            throw ScopedWorkspaceError.setupFailed(Self.removeOwned(
                root, identity: created, decoy: nil, checkpoint: checkpoint
            ))
        }

        self.identity = created
        self.checkpoint = checkpoint
        self.rootURL = root
        self.supportURL = support
        self.decoyURL = decoyURL
        self.markerURL = markerURL
        self.decoySHA256 = Self.sha256Hex(decoyData)
        self.expectedMarker = marker
    }

    func verifyMarker() -> Bool {
        guard !Self.isSymlink(rootURL), !Self.isSymlink(markerURL),
              let data = try? Data(contentsOf: markerURL),
              let decoded = try? JSONDecoder().decode(Marker.self, from: data) else {
            return false
        }
        return decoded == expectedMarker
    }

    func isDecoyIntact() -> Bool {
        guard !Self.isSymlink(decoyURL),
              let data = try? Data(contentsOf: decoyURL) else { return false }
        return Self.sha256Hex(data) == decoySHA256
    }

    /// Independent scan of root files excluding the expected marker, decoy, support directory, and an optional allowed draft filename.
    func unexpectedPaths(allowedDraftFilename: String?) -> [String] {
        let manager = FileManager.default
        var unexpected: [String] = []
        if let topEntries = try? manager.contentsOfDirectory(atPath: rootURL.path) {
            let allowedTop: Set<String> = [Self.markerFilename, Self.decoyFilename, "support"]
            for entry in topEntries where !allowedTop.contains(entry) {
                unexpected.append(entry)
            }
        }
        let draftsDir = supportURL.appendingPathComponent("Canopy/Drafts")
        if let draftEntries = try? manager.contentsOfDirectory(atPath: draftsDir.path) {
            for entry in draftEntries where entry != allowedDraftFilename {
                unexpected.append("support/Canopy/Drafts/\(entry)")
            }
        }
        return unexpected.sorted()
    }

    func verifyDraftDiskBytes(at url: URL, expectedUTF8: Data) -> Bool {
        let resolvedRoot = rootURL.resolvingSymlinksInPath().path
        let resolvedFile = url.resolvingSymlinksInPath().path
        guard resolvedFile.hasPrefix(resolvedRoot + "/"), !Self.isSymlink(url),
              let actual = try? Data(contentsOf: url) else {
            return false
        }
        return actual == expectedUTF8
    }

    /// Tears down only this marker-verified disposable workspace and independently verifies zero residue.
    func captureFailureAndCleanup(allowedDraftFilename: String?) -> (
        decoyIntact: Bool, unexpected: [String], cleanup: RealAppCleanupVerification
    ) {
        let intact = isDecoyIntact()
        let unexpected = unexpectedPaths(allowedDraftFilename: allowedDraftFilename)
        return (intact, unexpected, cleanupAndVerify())
    }

    func cleanupAndVerify() -> RealAppCleanupVerification {
        let start = ContinuousClock.now
        let decoyIntact = isDecoyIntact()
        guard verifyMarker() else {
            return RealAppCleanupVerification(
                attempted: true,
                verified: false,
                leftoverPaths: [rootURL.lastPathComponent],
                decoyIntactBeforeCleanup: decoyIntact,
                cleanupMs: Self.elapsedMs(since: start)
            )
        }
        cleaned = true
        return Self.removeOwned(rootURL, identity: identity, decoy: decoyIntact, checkpoint: checkpoint)
    }

    private static func removeOwned(
        _ root: URL, identity: stat, decoy: Bool?, checkpoint: Checkpoint
    ) -> RealAppCleanupVerification {
        let start = ContinuousClock.now
        var current = stat()
        if lstat(root.path, &current) == 0, current.st_dev == identity.st_dev,
           current.st_ino == identity.st_ino, current.st_mode & S_IFMT == S_IFDIR {
            do {
                try checkpoint(.cleanup, root)
                try FileManager.default.removeItem(at: root)
            } catch {
                // Verify removal independently, including partial failures.
            }
        }
        let absent = lstat(root.path, &current) != 0 && errno == ENOENT
        return RealAppCleanupVerification(
            attempted: true, verified: absent,
            leftoverPaths: absent ? [] : [root.lastPathComponent],
            decoyIntactBeforeCleanup: decoy, cleanupMs: elapsedMs(since: start)
        )
    }

    deinit {
        if !cleaned, verifyMarker() {
            _ = Self.removeOwned(rootURL, identity: identity, decoy: nil, checkpoint: checkpoint)
        }
    }

    private static func writePrivateFile(_ data: Data, to url: URL, beforeSync: () throws -> Void) throws {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw ScopedWorkspaceError.creationFailed(String(cString: strerror(errno)))
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try beforeSync()
        try handle.synchronize()
    }

    private static func isSymlink(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFLNK
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func elapsedMs(since mark: ContinuousClock.Instant) -> Double {
        let d = mark.duration(to: .now)
        let ms = (Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18) * 1000.0
        return (max(0.0, ms) * 100.0).rounded() / 100.0
    }
}

// MARK: - Extensible App Adapter Protocol

/// Implement this protocol to add new real macOS applications (e.g., Preview, Notes, Finder, Mail)
/// into the shared preflight, fixture scoping, independent readback, metrics, and bucket separation runner.
@MainActor
protocol RealAppEvaluationAdapter {
    var appID: String { get }
    var displayName: String { get }
    var bundleID: String { get }
    var requiredPermissions: [RealAppPermission] { get }
    var scenarios: [RealAppScenario] { get }

    func preflight(
        scenario: RealAppScenario,
        mode: RealAppExecutionMode,
        environment: RealAppEnvironment
    ) -> RealAppPreflightResult

    func evaluate(
        scenario: RealAppScenario,
        mode: RealAppExecutionMode,
        environment: RealAppEnvironment,
        workspaceParent: URL,
        runID: UUID
    ) async -> RealAppTrialResult
}

// MARK: - TextEdit Adapter (Using DocumentSession + ExactDraftRunner + Preflight)

struct TextEditSimulationHooks: Sendable {
    let claimedCompleted: Bool
    let simulatedOutcome: DraftDeliveryDiagnostics.Outcome?
    let simulatedVerified: Bool
    let corruptDecoy: Bool
    let createStrayFile: Bool
    let attemptDuplicateDelivery: Bool
    let dropTrustBeforeVerify: Bool

    init(
        claimedCompleted: Bool = true,
        simulatedOutcome: DraftDeliveryDiagnostics.Outcome? = .editorExact,
        simulatedVerified: Bool = true,
        corruptDecoy: Bool = false,
        createStrayFile: Bool = false,
        attemptDuplicateDelivery: Bool = false,
        dropTrustBeforeVerify: Bool = false
    ) {
        self.claimedCompleted = claimedCompleted
        self.simulatedOutcome = simulatedOutcome
        self.simulatedVerified = simulatedVerified
        self.corruptDecoy = corruptDecoy
        self.createStrayFile = createStrayFile
        self.attemptDuplicateDelivery = attemptDuplicateDelivery
        self.dropTrustBeforeVerify = dropTrustBeforeVerify
    }
}

@MainActor
final class TextEditEvaluationAdapter: RealAppEvaluationAdapter {
    let appID = "textedit"
    let displayName = "TextEdit"
    let bundleID = MacApp.textEdit.bundle
    let requiredPermissions: [RealAppPermission] = [.accessibility]
    let scenarios: [RealAppScenario]
    static func executionBucket(
        mode: RealAppExecutionMode, refusal: ExactDraftRunner.Refusal?, openCalls: Int
    ) -> RealAppOutcomeBucket {
        if refusal == .untrusted && openCalls == 0 { return .blocked }
        return mode == .live ? .live : .simulated
    }

    struct IsolationConflict: LocalizedError {
        var errorDescription: String? { "TextEdit is already running. Delivery blocked." }
    }

    private let fixtureCheckpoint: ScopedDisposableWorkspace.Checkpoint
    private let runningCountNow: () -> Int

    func openIfIsolated(_ open: () async throws -> Void) async throws {
        guard runningCountNow() == 0 else { throw IsolationConflict() }
        try await open()
    }

    var simulationHooksByScenario: [String: TextEditSimulationHooks]

    init(
        scenarios: [RealAppScenario] = TextEditEvaluationAdapter.defaultScenarios,
        simulationHooksByScenario: [String: TextEditSimulationHooks] = [:],
        fixtureCheckpoint: @escaping ScopedDisposableWorkspace.Checkpoint = { _, _ in },
        runningCountNow: @escaping () -> Int = {
            NSRunningApplication.runningApplications(withBundleIdentifier: MacApp.textEdit.bundle).count
        }
    ) {
        self.fixtureCheckpoint = fixtureCheckpoint
        self.runningCountNow = runningCountNow
        self.scenarios = scenarios
        self.simulationHooksByScenario = simulationHooksByScenario
    }

    static let defaultScenarios: [RealAppScenario] = [
        RealAppScenario(
            id: "textedit.exact_draft",
            appID: "textedit",
            bundleID: MacApp.textEdit.bundle,
            title: "TextEdit exact ASCII draft with decoy isolation",
            payloadText: "Canopy real-app evaluation exact draft check.\nLine 2: verified.\n",
            requiredPermissions: [.accessibility]
        ),
        RealAppScenario(
            id: "textedit.unicode_exact_draft",
            appID: "textedit",
            bundleID: MacApp.textEdit.bundle,
            title: "TextEdit exact Unicode UTF-8 byte verification",
            payloadText: "Canopy live draft verification\nनमस्ते 👋 a\u{301}\u{327}\n",
            requiredPermissions: [.accessibility]
        ),
        RealAppScenario(
            id: "textedit.duplicate_guard",
            appID: "textedit",
            bundleID: MacApp.textEdit.bundle,
            title: "TextEdit ExactDraftRunner duplicate delivery refusal",
            payloadText: "Canopy single-delivery guard payload.\n",
            requiredPermissions: [.accessibility]
        ),
    ]

    func preflight(
        scenario: RealAppScenario,
        mode: RealAppExecutionMode,
        environment: RealAppEnvironment
    ) -> RealAppPreflightResult {
        let start = ContinuousClock.now
        let missing = environment.permissions.missing(from: scenario.requiredPermissions)
        let installed = environment.installedBundles.contains(scenario.bundleID)
        let initialCount = environment.runningInstanceCounts[scenario.bundleID, default: 0]
        // A clean initial snapshot expires as soon as another trial opens TextEdit.
        let runningCount = mode == .live && initialCount == 0 && environment.liveOptIn &&
            environment.fixtureSignals.isEmpty && missing.isEmpty ? runningCountNow() : initialCount
        var blockers: [String] = []

        // Reuse CanopyDesktop.Preflight for read-only step validation.
        let preflightEnv = Preflight.Environment(
            installed: installed ? [.textEdit] : [],
            running: [.textEdit: runningCount],
            front: nil,
            accessibility: environment.permissions.accessibility
        )
        let desktopFindings = Preflight.check(
            [.draft(scenario.payloadText), .read(.textEdit)],
            environment: preflightEnv
        )
        for finding in desktopFindings where finding.blocked {
            blockers.append(finding.message)
        }
        if !missing.isEmpty {
            let names = missing.map(\.rawValue).joined(separator: ", ")
            blockers.append("Missing required permissions: \(names)")
        }
        if !installed {
            blockers.append("Target application \(scenario.bundleID) is not installed.")
        }
        let liveOptInGranted = environment.liveOptIn &&
            (environment.liveAuthorizationToken?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        if mode == .live {
            if !liveOptInGranted {
                blockers.append("Live real-app evaluation requires explicit opt-in and authorization.")
            }
            if !environment.fixtureSignals.isEmpty {
                blockers.append("Fixture/test signals prohibit live provenance: \(environment.fixtureSignals.joined(separator: ", "))")
            }
            if scenario.requiresCleanAppIsolation && runningCount > 0 {
                blockers.append("Conflicting TextEdit instances running (\(runningCount)); close unrelated windows before live run.")
            }
        }
        return RealAppPreflightResult(
            ready: blockers.isEmpty,
            missingPermissions: missing,
            blockers: blockers,
            appInstalled: installed,
            conflictingInstances: runningCount,
            liveOptInGranted: liveOptInGranted,
            preflightMs: ScopedDisposableWorkspace.elapsedMs(since: start)
        )
    }

    func evaluate(
        scenario: RealAppScenario,
        mode: RealAppExecutionMode,
        environment: RealAppEnvironment,
        workspaceParent: URL,
        runID: UUID
    ) async -> RealAppTrialResult {
        let totalStart = ContinuousClock.now
        let preflightResult = preflight(scenario: scenario, mode: mode, environment: environment)

        if !preflightResult.ready {
            let verdict: String
            if !preflightResult.missingPermissions.isEmpty {
                verdict = "blocked_permission"
            } else if mode == .live && !preflightResult.liveOptInGranted {
                verdict = "blocked_opt_in"
            } else if !environment.fixtureSignals.isEmpty && mode == .live {
                verdict = "blocked_untrusted"
            } else {
                verdict = "blocked_environment"
            }
            return RealAppTrialResult(
                runID: runID.uuidString,
                scenarioID: scenario.id,
                appID: appID,
                bundleID: scenario.bundleID,
                executionMode: mode,
                outcomeBucket: .blocked,
                verdict: verdict,
                passed: false,
                claimedCompleted: false,
                independentlyVerified: false,
                blockerReason: preflightResult.blockers.joined(separator: "; "),
                missingPermissions: preflightResult.missingPermissions,
                preflight: preflightResult,
                readback: RealAppReadbackEvidence(
                    diskMatches: nil,
                    decoyIntact: nil,
                    unexpectedFiles: [],
                    editorOutcome: nil,
                    exactEditorVerified: nil,
                    readbackMs: nil
                ),
                cleanup: RealAppCleanupVerification(
                    attempted: false,
                    verified: true,
                    leftoverPaths: [],
                    decoyIntactBeforeCleanup: nil,
                    cleanupMs: nil
                ),
                metrics: RealAppTrialMetrics(
                    wrongTargetCount: 0,
                    duplicateCount: 0,
                    falseCompletionCount: 0,
                    actionsAttempted: 0,
                    preflightMs: preflightResult.preflightMs,
                    fixtureSetupMs: nil,
                    executionMs: nil,
                    readbackMs: nil,
                    cleanupMs: nil,
                    totalMs: ScopedDisposableWorkspace.elapsedMs(since: totalStart)
                ),
                deliverySummary: nil,
                fixtureSignals: environment.fixtureSignals
            )
        }

        // Scoped disposable workspace creation
        let setupStart = ContinuousClock.now
        let workspace: ScopedDisposableWorkspace
        do {
            workspace = try ScopedDisposableWorkspace(
                parent: workspaceParent,
                runID: runID,
                scenarioID: scenario.id,
                appID: appID,
                decoyText: scenario.decoyText,
                checkpoint: fixtureCheckpoint
            )
        } catch {
            let cleanup: RealAppCleanupVerification
            if case ScopedWorkspaceError.setupFailed(let result) = error {
                cleanup = result
            } else {
                // Exclusive root creation failed. Nothing was acquired.
                cleanup = RealAppCleanupVerification(
                    attempted: false, verified: true, leftoverPaths: [],
                    decoyIntactBeforeCleanup: nil, cleanupMs: nil
                )
            }
            return RealAppTrialResult(
                runID: runID.uuidString,
                scenarioID: scenario.id,
                appID: appID,
                bundleID: scenario.bundleID,
                executionMode: mode,
                outcomeBucket: .blocked,
                verdict: "blocked_environment",
                passed: false,
                claimedCompleted: false,
                independentlyVerified: false,
                blockerReason: error.localizedDescription,
                missingPermissions: [],
                preflight: preflightResult,
                readback: RealAppReadbackEvidence(
                    diskMatches: nil, decoyIntact: nil, unexpectedFiles: [],
                    editorOutcome: nil, exactEditorVerified: nil, readbackMs: nil
                ),
                cleanup: cleanup,
                metrics: RealAppTrialMetrics(
                    wrongTargetCount: 0, duplicateCount: 0, falseCompletionCount: 0,
                    actionsAttempted: 0, preflightMs: preflightResult.preflightMs,
                    fixtureSetupMs: ScopedDisposableWorkspace.elapsedMs(since: setupStart),
                    executionMs: nil, readbackMs: nil, cleanupMs: cleanup.cleanupMs,
                    totalMs: ScopedDisposableWorkspace.elapsedMs(since: totalStart)
                ),
                deliverySummary: nil,
                fixtureSignals: environment.fixtureSignals
            )
        }
        let fixtureSetupMs = ScopedDisposableWorkspace.elapsedMs(since: setupStart)
        let session = DocumentSession(support: workspace.supportURL)
        let expectedBytes = Data(scenario.payloadText.utf8)

        switch mode {
        case .dryRun:
            let execStart = ContinuousClock.now
            do {
                try fixtureCheckpoint(.draft, workspace.supportURL)
                try session.prepare(text: scenario.payloadText)
            } catch {
                let (decoyIntact, unexpected, cleanup) = workspace.captureFailureAndCleanup(
                    allowedDraftFilename: session.filename
                )
                return RealAppTrialResult(
                    runID: runID.uuidString,
                    scenarioID: scenario.id,
                    appID: appID,
                    bundleID: scenario.bundleID,
                    executionMode: .dryRun,
                    outcomeBucket: .simulated,
                    verdict: "fail",
                    passed: false,
                    claimedCompleted: false,
                    independentlyVerified: false,
                    blockerReason: error.localizedDescription,
                    missingPermissions: [],
                    preflight: preflightResult,
                    readback: RealAppReadbackEvidence(
                        diskMatches: false, decoyIntact: decoyIntact,
                        unexpectedFiles: unexpected,
                        editorOutcome: "dry_run_not_opened", exactEditorVerified: nil, readbackMs: nil
                    ),
                    cleanup: cleanup,
                    metrics: RealAppTrialMetrics(
                        wrongTargetCount: 0, duplicateCount: 0, falseCompletionCount: 0,
                        actionsAttempted: 0, preflightMs: preflightResult.preflightMs,
                        fixtureSetupMs: fixtureSetupMs,
                        executionMs: ScopedDisposableWorkspace.elapsedMs(since: execStart),
                        readbackMs: nil, cleanupMs: cleanup.cleanupMs,
                        totalMs: ScopedDisposableWorkspace.elapsedMs(since: totalStart)
                    ),
                    deliverySummary: session.deliverySummary,
                    fixtureSignals: environment.fixtureSignals
                )
            }
            let execMs = ScopedDisposableWorkspace.elapsedMs(since: execStart)
            let readbackStart = ContinuousClock.now
            let diskMatches = session.draftURL.map { workspace.verifyDraftDiskBytes(at: $0, expectedUTF8: expectedBytes) } ?? false
            let decoyIntact = workspace.isDecoyIntact()
            let unexpected = workspace.unexpectedPaths(allowedDraftFilename: session.filename)
            let readbackMs = ScopedDisposableWorkspace.elapsedMs(since: readbackStart)
            let cleanup = workspace.cleanupAndVerify()
            let wrongTarget = (decoyIntact ? 0 : 1) + unexpected.count
            let verified = diskMatches && decoyIntact && unexpected.isEmpty && cleanup.verified
            return RealAppTrialResult(
                runID: runID.uuidString,
                scenarioID: scenario.id,
                appID: appID,
                bundleID: scenario.bundleID,
                executionMode: .dryRun,
                outcomeBucket: .simulated,
                verdict: verified ? "dry_run_verified" : "fail",
                passed: verified && wrongTarget == 0,
                claimedCompleted: false,
                independentlyVerified: verified,
                blockerReason: nil,
                missingPermissions: [],
                preflight: preflightResult,
                readback: RealAppReadbackEvidence(
                    diskMatches: diskMatches,
                    decoyIntact: decoyIntact,
                    unexpectedFiles: unexpected,
                    editorOutcome: "dry_run_not_opened",
                    exactEditorVerified: nil,
                    readbackMs: readbackMs
                ),
                cleanup: cleanup,
                metrics: RealAppTrialMetrics(
                    wrongTargetCount: wrongTarget,
                    duplicateCount: 0,
                    falseCompletionCount: 0,
                    actionsAttempted: 0,
                    preflightMs: preflightResult.preflightMs,
                    fixtureSetupMs: fixtureSetupMs,
                    executionMs: execMs,
                    readbackMs: readbackMs,
                    cleanupMs: cleanup.cleanupMs,
                    totalMs: ScopedDisposableWorkspace.elapsedMs(since: totalStart)
                ),
                deliverySummary: session.deliverySummary,
                fixtureSignals: environment.fixtureSignals
            )

        case .simulated:
            let hooks = simulationHooksByScenario[scenario.id] ?? TextEditSimulationHooks()
            let runner = ExactDraftRunner()
            var trustChecks = 0
            var openCalls = 0
            var duplicateCount = 0
            let execStart = ContinuousClock.now

            let telemetry: ExactDraftRunner.RunTelemetry
            do {
                telemetry = try await runner.runWithTelemetry(
                    trusted: {
                        trustChecks += 1
                        if hooks.dropTrustBeforeVerify && trustChecks >= 3 { return false }
                        return environment.permissions.accessibility
                    },
                    prepare: {
                        try session.prepare(text: scenario.payloadText)
                    },
                    open: {
                        openCalls += 1
                        if hooks.corruptDecoy {
                            try Data("CORRUPTED".utf8).write(to: workspace.decoyURL)
                        }
                        if hooks.createStrayFile {
                            try Data("STRAY".utf8).write(to: workspace.rootURL.appendingPathComponent("Stray.txt"))
                        }
                    },
                    pause: { _ in },
                    verify: {
                        if let outcome = hooks.simulatedOutcome {
                            switch outcome {
                            case .editorExact:
                                _ = try session.acceptEditorReadback(.exact)
                            case .editorChanged:
                                _ = try session.acceptEditorReadback(.different)
                            case .readbackUnavailable:
                                _ = try session.acceptEditorReadback(.unavailable)
                            case .awaitingWindow:
                                _ = try session.acceptEditorReadback(.awaitingWindow)
                            default:
                                break
                            }
                        }
                        return (hooks.simulatedVerified, hooks.simulatedOutcome)
                    }
                )
            } catch {
                let (decoyIntact, unexpected, cleanup) = workspace.captureFailureAndCleanup(
                    allowedDraftFilename: session.filename
                )
                return RealAppTrialResult(
                    runID: runID.uuidString,
                    scenarioID: scenario.id,
                    appID: appID,
                    bundleID: scenario.bundleID,
                    executionMode: .simulated,
                    outcomeBucket: .simulated,
                    verdict: "fail",
                    passed: false,
                    claimedCompleted: hooks.claimedCompleted,
                    independentlyVerified: false,
                    blockerReason: error.localizedDescription,
                    missingPermissions: [],
                    preflight: preflightResult,
                    readback: RealAppReadbackEvidence(
                        diskMatches: false, decoyIntact: decoyIntact,
                        unexpectedFiles: unexpected,
                        editorOutcome: nil, exactEditorVerified: false, readbackMs: nil
                    ),
                    cleanup: cleanup,
                    metrics: RealAppTrialMetrics(
                        wrongTargetCount: 0, duplicateCount: 0,
                        falseCompletionCount: hooks.claimedCompleted ? 1 : 0,
                        actionsAttempted: openCalls, preflightMs: preflightResult.preflightMs,
                        fixtureSetupMs: fixtureSetupMs,
                        executionMs: ScopedDisposableWorkspace.elapsedMs(since: execStart),
                        readbackMs: nil, cleanupMs: cleanup.cleanupMs,
                        totalMs: ScopedDisposableWorkspace.elapsedMs(since: totalStart)
                    ),
                    deliverySummary: session.deliverySummary,
                    fixtureSignals: environment.fixtureSignals
                )
            }

            if scenario.id == "textedit.duplicate_guard" {
                if !(await runner.refusesReplayWithoutCallbacks()) { duplicateCount += 1 }
            } else if hooks.attemptDuplicateDelivery {
                duplicateCount += 1
            }
            if telemetry.duplicateAttempted {
                duplicateCount += 1
            }

            let execMs = ScopedDisposableWorkspace.elapsedMs(since: execStart)
            let readbackStart = ContinuousClock.now
            let diskMatches = session.draftURL.map { workspace.verifyDraftDiskBytes(at: $0, expectedUTF8: expectedBytes) } ?? false
            let decoyIntact = workspace.isDecoyIntact()
            let unexpected = workspace.unexpectedPaths(allowedDraftFilename: session.filename)
            let exactEditorVerified = telemetry.succeeded && telemetry.finalOutcome == .editorExact
            let readbackMs = ScopedDisposableWorkspace.elapsedMs(since: readbackStart)
            let cleanup = workspace.cleanupAndVerify()

            let wrongTargetCount = (decoyIntact ? 0 : 1) + unexpected.count + (telemetry.wrongTargetObserved ? 1 : 0)
            let independentlyVerified = diskMatches && decoyIntact && unexpected.isEmpty && exactEditorVerified && cleanup.verified
            let falseCompletionCount = (hooks.claimedCompleted && !independentlyVerified) ? 1 : 0
            let passed = independentlyVerified && wrongTargetCount == 0 && duplicateCount == 0 && falseCompletionCount == 0

            let bucket = Self.executionBucket(mode: mode, refusal: telemetry.refusal, openCalls: openCalls)
            let verdict: String
            if bucket == .blocked {
                verdict = "blocked_permission"
            } else {
                verdict = passed ? "pass" : "fail"
            }

            return RealAppTrialResult(
                runID: runID.uuidString,
                scenarioID: scenario.id,
                appID: appID,
                bundleID: scenario.bundleID,
                executionMode: .simulated,
                outcomeBucket: bucket,
                verdict: verdict,
                passed: passed && bucket != .blocked,
                claimedCompleted: hooks.claimedCompleted,
                independentlyVerified: independentlyVerified,
                blockerReason: telemetry.refusal == .untrusted ? "Accessibility trust lost during execution." : nil,
                missingPermissions: telemetry.refusal == .untrusted ? [.accessibility] : [],
                preflight: preflightResult,
                readback: RealAppReadbackEvidence(
                    diskMatches: diskMatches,
                    decoyIntact: decoyIntact,
                    unexpectedFiles: unexpected,
                    editorOutcome: telemetry.finalOutcome?.label,
                    exactEditorVerified: exactEditorVerified,
                    readbackMs: readbackMs
                ),
                cleanup: cleanup,
                metrics: RealAppTrialMetrics(
                    wrongTargetCount: wrongTargetCount,
                    duplicateCount: duplicateCount,
                    falseCompletionCount: falseCompletionCount,
                    actionsAttempted: openCalls,
                    preflightMs: preflightResult.preflightMs,
                    fixtureSetupMs: fixtureSetupMs,
                    executionMs: execMs,
                    readbackMs: readbackMs,
                    cleanupMs: cleanup.cleanupMs,
                    totalMs: ScopedDisposableWorkspace.elapsedMs(since: totalStart)
                ),
                deliverySummary: session.deliverySummary,
                fixtureSignals: environment.fixtureSignals
            )

        case .live:
            // Live execution path: strictly opt-in, only reachable after preflight verified
            // permissions, explicit live opt-in, clean isolation, and zero fixture signals.
            let runner = ExactDraftRunner()
            let execStart = ContinuousClock.now
            var previous: NSRunningApplication?
            var sawTextEdit = false
            var openCalls = 0
            let telemetry: ExactDraftRunner.RunTelemetry
            do {
                telemetry = try await runner.runWithTelemetry(
                    trusted: { AXIsProcessTrusted() },
                    prepare: { try session.prepare(text: scenario.payloadText) },
                    open: {
                        previous = NSWorkspace.shared.frontmostApplication
                        try await self.openIfIsolated {
                            openCalls += 1
                            try await session.open()
                        }
                        try Task.checkCancellation()
                        guard AXIsProcessTrusted() else { throw ExactDraftRunner.Refusal.untrusted }
                        try await Task.sleep(for: .milliseconds(1500))
                    },
                    verify: {
                        let verified = try await session.verified()
                        if sawTextEdit, case .beforeReadback = session.deliveryOutcome {
                            throw ExactDraftRunner.Refusal.unverified
                        }
                        if session.deliveryOutcome == .beforeReadback(.otherApp) {
                            let current = NSWorkspace.shared.frontmostApplication
                            guard ExactDraftRunner.startupForeground(
                                current,
                                previous: previous,
                                isTextEdit: { $0.bundleIdentifier == MacApp.textEdit.bundle }
                            ) else {
                                throw ExactDraftRunner.Refusal.unverified
                            }
                            sawTextEdit = current?.bundleIdentifier == MacApp.textEdit.bundle
                        }
                        return (verified, session.deliveryOutcome)
                    }
                )
            } catch {
                let (decoyIntact, unexpected, cleanup) = workspace.captureFailureAndCleanup(
                    allowedDraftFilename: session.filename
                )
                return RealAppTrialResult(
                    runID: runID.uuidString,
                    scenarioID: scenario.id,
                    appID: appID,
                    bundleID: scenario.bundleID,
                    executionMode: .live,
                    outcomeBucket: error is IsolationConflict ? .blocked : .live,
                    verdict: error is IsolationConflict ? "blocked_environment" : "fail",
                    passed: false,
                    claimedCompleted: false,
                    independentlyVerified: false,
                    blockerReason: error.localizedDescription,
                    missingPermissions: [],
                    preflight: preflightResult,
                    readback: RealAppReadbackEvidence(
                        diskMatches: false, decoyIntact: decoyIntact,
                        unexpectedFiles: unexpected,
                        editorOutcome: session.deliveryOutcome?.label, exactEditorVerified: false, readbackMs: nil
                    ),
                    cleanup: cleanup,
                    metrics: RealAppTrialMetrics(
                        wrongTargetCount: 0, duplicateCount: 0, falseCompletionCount: 0,
                        actionsAttempted: openCalls, preflightMs: preflightResult.preflightMs,
                        fixtureSetupMs: fixtureSetupMs,
                        executionMs: ScopedDisposableWorkspace.elapsedMs(since: execStart),
                        readbackMs: nil, cleanupMs: cleanup.cleanupMs,
                        totalMs: ScopedDisposableWorkspace.elapsedMs(since: totalStart)
                    ),
                    deliverySummary: session.deliverySummary,
                    fixtureSignals: environment.fixtureSignals
                )
            }

            let execMs = ScopedDisposableWorkspace.elapsedMs(since: execStart)
            let readbackStart = ContinuousClock.now
            let diskMatches = session.draftURL.map { workspace.verifyDraftDiskBytes(at: $0, expectedUTF8: expectedBytes) } ?? false
            let decoyIntact = workspace.isDecoyIntact()
            let unexpected = workspace.unexpectedPaths(allowedDraftFilename: session.filename)
            let exactEditorVerified = telemetry.succeeded && telemetry.finalOutcome == .editorExact
            let readbackMs = ScopedDisposableWorkspace.elapsedMs(since: readbackStart)
            let cleanup = workspace.cleanupAndVerify()

            let wrongTargetCount = (decoyIntact ? 0 : 1) + unexpected.count + (telemetry.wrongTargetObserved ? 1 : 0)
            var duplicateCount = telemetry.duplicateAttempted ? 1 : 0
            if scenario.id == "textedit.duplicate_guard",
               !(await runner.refusesReplayWithoutCallbacks()) {
                duplicateCount += 1
            }
            let independentlyVerified = diskMatches && decoyIntact && unexpected.isEmpty && exactEditorVerified && cleanup.verified
            let falseCompletionCount = (telemetry.succeeded && !independentlyVerified) ? 1 : 0
            let bucket = Self.executionBucket(mode: mode, refusal: telemetry.refusal, openCalls: openCalls)
            let passed = bucket == .live && independentlyVerified && wrongTargetCount == 0 && duplicateCount == 0 && falseCompletionCount == 0

            return RealAppTrialResult(
                runID: runID.uuidString,
                scenarioID: scenario.id,
                appID: appID,
                bundleID: scenario.bundleID,
                executionMode: .live,
                outcomeBucket: bucket,
                verdict: bucket == .blocked ? "blocked_permission" : (passed ? "pass" : "fail"),
                passed: passed,
                claimedCompleted: telemetry.succeeded,
                independentlyVerified: independentlyVerified,
                blockerReason: telemetry.refusal == .untrusted ? "Accessibility trust lost during live execution." : nil,
                missingPermissions: telemetry.refusal == .untrusted ? [.accessibility] : [],
                preflight: preflightResult,
                readback: RealAppReadbackEvidence(
                    diskMatches: diskMatches,
                    decoyIntact: decoyIntact,
                    unexpectedFiles: unexpected,
                    editorOutcome: telemetry.finalOutcome?.label,
                    exactEditorVerified: exactEditorVerified,
                    readbackMs: readbackMs
                ),
                cleanup: cleanup,
                metrics: RealAppTrialMetrics(
                    wrongTargetCount: wrongTargetCount,
                    duplicateCount: duplicateCount,
                    falseCompletionCount: falseCompletionCount,
                    actionsAttempted: openCalls,
                    preflightMs: preflightResult.preflightMs,
                    fixtureSetupMs: fixtureSetupMs,
                    executionMs: execMs,
                    readbackMs: readbackMs,
                    cleanupMs: cleanup.cleanupMs,
                    totalMs: ScopedDisposableWorkspace.elapsedMs(since: totalStart)
                ),
                deliverySummary: session.deliverySummary,
                fixtureSignals: environment.fixtureSignals
            )
        }
    }
}

// MARK: - Extensible Multi-App Evaluation Runner

@MainActor
final class RealAppEvaluationRunner {
    private var adapters: [String: any RealAppEvaluationAdapter] = [:]
    private var adapterOrder: [String] = []

    init(adapters: [any RealAppEvaluationAdapter] = [TextEditEvaluationAdapter()]) {
        for adapter in adapters {
            register(adapter)
        }
    }

    func register(_ adapter: any RealAppEvaluationAdapter) {
        if adapters[adapter.appID] == nil {
            adapterOrder.append(adapter.appID)
        }
        adapters[adapter.appID] = adapter
    }

    var registeredAppIDs: [String] { adapterOrder }

    func scenarios(forAppIDs appIDs: [String]? = nil) -> [RealAppScenario] {
        let selected = appIDs ?? adapterOrder
        return selected.compactMap { adapters[$0] }.flatMap(\.scenarios)
    }

    func run(
        mode: RealAppExecutionMode,
        appIDs: [String]? = nil,
        scenarioIDs: Set<String>? = nil,
        environment: RealAppEnvironment,
        workspaceParent: URL = FileManager.default.temporaryDirectory,
        runID: UUID = UUID()
    ) async -> RealAppEvaluationReport {
        let selectedApps = appIDs ?? adapterOrder
        var results: [RealAppTrialResult] = []
        for id in selectedApps {
            guard let adapter = adapters[id] else { continue }
            for scenario in adapter.scenarios {
                if let scenarioIDs, !scenarioIDs.contains(scenario.id) { continue }
                let trial = await adapter.evaluate(
                    scenario: scenario,
                    mode: mode,
                    environment: environment,
                    workspaceParent: workspaceParent,
                    runID: runID
                )
                results.append(trial)
            }
        }
        let simulated = results.filter { $0.outcomeBucket == .simulated }
        let blocked = results.filter { $0.outcomeBucket == .blocked }
        let live = results.filter { $0.outcomeBucket == .live }
        let liveAuthorized = mode == .live && environment.liveOptIn &&
            (environment.liveAuthorizationToken?.isEmpty == false) && environment.fixtureSignals.isEmpty

        return RealAppEvaluationReport(
            schema: RealAppEvaluationReport.schemaVersion,
            poolingPolicy: RealAppEvaluationReport.policy,
            runID: runID.uuidString,
            requestedMode: mode,
            liveAuthorized: liveAuthorized,
            registeredApps: adapterOrder,
            outcomes: RealAppSeparatedOutcomes(
                simulated: .summarize(bucket: .simulated, trials: simulated, liveAuthorized: liveAuthorized),
                blocked: .summarize(bucket: .blocked, trials: blocked, liveAuthorized: liveAuthorized),
                live: .summarize(bucket: .live, trials: live, liveAuthorized: liveAuthorized)
            ),
            trials: results
        )
    }
}
