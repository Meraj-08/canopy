import AppKit
import CanopyBrainClient
import Foundation

struct ProductionE2EConfiguration: Codable, Equatable {
    static let schema = 1

    let schemaVersion: Int
    let runID: UUID
    let workspace: String
    let evidencePath: String
    let expectedTargetBundle: String
    let disposableToken: String
    let operatorPresent: Bool
    let preflightOnly: Bool
    let timeoutSeconds: Int

    var workspaceURL: URL { URL(fileURLWithPath: workspace, isDirectory: true).standardizedFileURL }
    var evidenceURL: URL { URL(fileURLWithPath: evidencePath).standardizedFileURL }
    var targetURL: URL { workspaceURL.appending(path: "target.txt").standardizedFileURL }

    func validate(fileManager: FileManager = .default) throws {
        guard schemaVersion == Self.schema else { throw ProductionE2EError.invalidConfiguration("unsupported schema") }
        guard (8...64).contains(disposableToken.count),
              disposableToken.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else {
            throw ProductionE2EError.invalidConfiguration("disposable token must be 8-64 ASCII letters or digits")
        }
        guard (15...300).contains(timeoutSeconds) else {
            throw ProductionE2EError.invalidConfiguration("timeout must be between 15 and 300 seconds")
        }
        let root = workspaceURL.resolvingSymlinksInPath()
        let evidenceParent = evidenceURL.deletingLastPathComponent().resolvingSymlinksInPath()
        guard evidenceParent == root else {
            throw ProductionE2EError.invalidConfiguration("evidence must be directly inside the isolated workspace")
        }
        let marker = root.appending(path: ".canopy-production-e2e")
        let markerValue = try? String(contentsOf: marker, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard fileManager.isReadableFile(atPath: marker.path),
              markerValue.flatMap(UUID.init(uuidString:)) == runID else {
            throw ProductionE2EError.invalidConfiguration("isolated workspace marker is missing or mismatched")
        }
        guard fileManager.isReadableFile(atPath: targetURL.path) else {
            throw ProductionE2EError.invalidConfiguration("isolated target document is missing or unreadable")
        }
        if !preflightOnly && !operatorPresent {
            throw ProductionE2EError.invalidConfiguration("a real microphone run requires an operator-present assertion")
        }
    }
}

enum ProductionE2EError: Error, LocalizedError, Equatable {
    case invalidConfiguration(String)

    var errorDescription: String? {
        switch self { case .invalidConfiguration(let detail): "Production E2E refused: \(detail)" }
    }
}

struct ProductionE2EEvidence: Codable, Equatable {
    static let schema = 1

    enum Outcome: String, Codable { case preflightPassed, passed, blocked, failed }

    var schemaVersion = Self.schema
    var runID: UUID
    var outcome: Outcome
    var provenance: String
    var blocker: String?
    var appBundleID: String?
    var appExecutable: String
    var targetBundle: String?
    var plannerRoute: String?
    var plannerModel: String?
    var plannerIsLocalNoCost: Bool
    var microphonePermission: Bool
    var screenPermission: Bool
    var accessibilityPermission: Bool
    var inputMonitoringPermission: Bool
    var operatorPresent: Bool
    var microphoneDriver: String
    var screenDriver: String
    var realMicrophoneStarted: Bool
    var realScreenFrameCaptured: Bool
    var disposableTokenObserved: Bool
    var configuredPlannerObserved: Bool
    var modelTurnObserved: Bool
    var fixtureSignals: [String]
    var startedAt: Date
    var finishedAt: Date

    var provesRealEndToEnd: Bool {
        outcome == .passed && provenance == "production-real" && blocker == nil &&
            appBundleID == "dev.canopy.Canopy" && appExecutable == "Canopy" && plannerIsLocalNoCost && microphonePermission && screenPermission &&
            accessibilityPermission && inputMonitoringPermission && operatorPresent &&
            microphoneDriver == AudioCaptureStreamer.DriverProvenance.avAudioEngine.rawValue &&
            screenDriver == "screen-capture-kit" && realMicrophoneStarted && realScreenFrameCaptured &&
            disposableTokenObserved && configuredPlannerObserved && plannerModel?.isEmpty == false &&
            modelTurnObserved && fixtureSignals.isEmpty
    }

    static func completedModelTurn(usedModel: Bool, state: TaskState, blocker: Blocker?) -> Bool {
        guard usedModel, blocker == nil, case .ended(let end) = state else { return false }
        switch end {
        case .reply, .checked: return true
        case .sentNotChecked, .partly, .mayHaveChanged, .notPossible, .question,
             .stopped, .takenOver, .paused, .needsWholeRequest: return false
        }
    }

    mutating func observeRuntime(
        microphoneActive: Bool,
        microphoneDriver observedMicrophoneDriver: String,
        screenFrameAvailable: Bool,
        screenDriver observedScreenDriver: String?,
        detectedFixtureSignals: [String]
    ) {
        var signals = Set(fixtureSignals + detectedFixtureSignals)
        if microphoneActive {
            if observedMicrophoneDriver == AudioCaptureStreamer.DriverProvenance.avAudioEngine.rawValue {
                microphoneDriver = observedMicrophoneDriver
                realMicrophoneStarted = true
            } else if !["unknown", "not-started"].contains(observedMicrophoneDriver) {
                if microphoneDriver != AudioCaptureStreamer.DriverProvenance.avAudioEngine.rawValue {
                    microphoneDriver = observedMicrophoneDriver
                }
                signals.insert("microphone-driver:\(observedMicrophoneDriver)")
            }
        }
        if screenFrameAvailable, let observedScreenDriver {
            if observedScreenDriver == "screen-capture-kit" {
                screenDriver = observedScreenDriver
                realScreenFrameCaptured = true
            } else if !["unknown", "not-started"].contains(observedScreenDriver) {
                if screenDriver != "screen-capture-kit" {
                    screenDriver = observedScreenDriver
                }
                signals.insert("screen-driver:\(observedScreenDriver)")
            }
        }
        fixtureSignals = signals.sorted()
        if !fixtureSignals.isEmpty {
            provenance = "fixture"
        } else if realMicrophoneStarted && realScreenFrameCaptured &&
                    microphoneDriver == AudioCaptureStreamer.DriverProvenance.avAudioEngine.rawValue &&
                    screenDriver == "screen-capture-kit" {
            provenance = "production-real"
        } else {
            provenance = "unknown"
        }
    }
}

enum ProductionE2ERuntimeEvent {
    case admittedVoice(turnID: UUID, text: String?)
    case plannerActive(turnID: UUID, model: PlannerModelSelection)
    case taskEnded(turnID: UUID, successfulModelTurn: Bool)
}

struct ProductionE2ETurnTracker {
    let disposableToken: String
    var expectedPlanner: PlannerModelSelection?
    private(set) var pendingTurnID: UUID?
    private(set) var disposableTokenObserved = false
    private(set) var actualPlanner: PlannerModelSelection?
    private(set) var configuredPlannerObserved = false
    private(set) var modelTurnObserved = false

    mutating func observe(_ event: ProductionE2ERuntimeEvent) {
        switch event {
        case .admittedVoice(let turnID, let text):
            pendingTurnID = turnID
            disposableTokenObserved = text?.range(of: disposableToken, options: .caseInsensitive) != nil
            actualPlanner = nil
            configuredPlannerObserved = false
            modelTurnObserved = false
        case .plannerActive(let turnID, let planner):
            guard turnID == pendingTurnID, disposableTokenObserved else { return }
            actualPlanner = planner
            configuredPlannerObserved = planner == expectedPlanner
        case .taskEnded(let turnID, let successfulModelTurn):
            guard turnID == pendingTurnID else { return }
            pendingTurnID = nil
            if disposableTokenObserved, configuredPlannerObserved,
               actualPlanner == expectedPlanner, successfulModelTurn {
                modelTurnObserved = true
            } else {
                disposableTokenObserved = false
                actualPlanner = nil
                configuredPlannerObserved = false
                modelTurnObserved = false
            }
        }
    }
}

@MainActor
final class ProductionE2ERunner {
    private let configuration: ProductionE2EConfiguration
    private unowned let session: LiveSessionController
    private let startedAt = Date()
    private var turnTracker: ProductionE2ETurnTracker

    init(configuration: ProductionE2EConfiguration, session: LiveSessionController) {
        self.configuration = configuration
        self.session = session
        self.turnTracker = ProductionE2ETurnTracker(disposableToken: configuration.disposableToken)
    }

    static func configuration(arguments: [String] = CommandLine.arguments) throws -> ProductionE2EConfiguration? {
        guard let flag = arguments.firstIndex(of: "--canopy-production-e2e") else { return nil }
        guard arguments.indices.contains(flag + 1), arguments.count == flag + 2 else {
            throw ProductionE2EError.invalidConfiguration("expected one configuration path")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: arguments[flag + 1]))
        return try JSONDecoder().decode(ProductionE2EConfiguration.self, from: data)
    }

    func run() async {
        let validatedEvidenceURL: URL
        do {
            try configuration.validate()
            validatedEvidenceURL = configuration.evidenceURL
        } catch {
            session.emergencyStop(reason: "Production E2E configuration rejected")
            NSApp.terminate(nil)
            return
        }
        do {
            var evidence = try preflight()
            if configuration.preflightOnly {
                evidence.outcome = .preflightPassed
                try write(evidence, to: validatedEvidenceURL)
                NSApp.terminate(nil)
                return
            }
            try write(evidence, to: validatedEvidenceURL)
            session.productionE2EObserver = { [weak self] event in
                self?.turnTracker.observe(event)
            }
            session.productionE2ETargetDocument = configuration.targetURL.resolvingSymlinksInPath()
            defer {
                session.productionE2EObserver = nil
                session.productionE2ETargetDocument = nil
            }
            guard session.foreground()?.matchesDocument(configuration.targetURL) == true else {
                throw ProductionE2EError.invalidConfiguration("the isolated target document changed before capture")
            }
            session.setLiveVoiceAndScreen(true)
            let deadline = ContinuousClock.now.advanced(by: .seconds(configuration.timeoutSeconds))
            while ContinuousClock.now < deadline {
                updateRuntimeProvenance(&evidence)
                evidence.disposableTokenObserved = turnTracker.disposableTokenObserved
                evidence.configuredPlannerObserved = turnTracker.configuredPlannerObserved
                evidence.plannerModel = turnTracker.actualPlanner?.providerSpec
                evidence.modelTurnObserved = turnTracker.modelTurnObserved
                if evidence.realMicrophoneStarted && evidence.realScreenFrameCaptured && evidence.disposableTokenObserved &&
                    evidence.configuredPlannerObserved && evidence.modelTurnObserved {
                    evidence.outcome = .passed
                    guard evidence.provesRealEndToEnd else {
                        evidence.outcome = .failed
                        evidence.blocker = "runtime driver provenance did not prove a production-real run"
                        evidence.finishedAt = Date()
                        try write(evidence, to: validatedEvidenceURL)
                        session.emergencyStop(reason: "Production E2E provenance rejected")
                        NSApp.terminate(nil)
                        return
                    }
                    evidence.finishedAt = Date()
                    try write(evidence, to: validatedEvidenceURL)
                    session.emergencyStop(reason: "Production E2E complete")
                    NSApp.terminate(nil)
                    return
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            evidence.outcome = .failed
            evidence.blocker = "timed out waiting for real microphone, screen frame, disposable token, and configured planner evidence"
            evidence.finishedAt = Date()
            try write(evidence, to: validatedEvidenceURL)
        } catch {
            var evidence = blockedEvidence(String(describing: error))
            evidence.finishedAt = Date()
            try? write(evidence, to: validatedEvidenceURL)
        }
        session.emergencyStop(reason: "Production E2E stopped")
        NSApp.terminate(nil)
    }

    private func preflight() throws -> ProductionE2EEvidence {
        let permission = PermissionManager.currentSnapshot()
        let executable = Bundle.main.executableURL?.lastPathComponent ?? ""
        let target = session.foreground()
        let planner = session.preferredPlannerModel
        turnTracker.expectedPlanner = planner
        let local = planner.map(ModelIdentity.isLocal) == true && session.preferences.effective.localOnly
        let fixtureSignals = detectedFixtureSignals(planner: planner)
        var blockers: [String] = []
        if executable != "Canopy" { blockers.append("not the production Canopy executable") }
        if Bundle.main.bundleIdentifier != "dev.canopy.Canopy" || Bundle.main.bundleURL.pathExtension != "app" {
            blockers.append("not the production Canopy application bundle")
        }
        if !fixtureSignals.isEmpty { blockers.append("fixture/test signals present: \(fixtureSignals.joined(separator: ", "))") }
        if !permission.microphone { blockers.append("Canopy.app microphone permission is not already granted") }
        if !permission.screenRecording { blockers.append("Canopy.app screen-recording permission is not already granted") }
        if !permission.accessibility { blockers.append("Canopy.app accessibility permission is not already granted") }
        if !permission.inputMonitoring { blockers.append("Canopy.app input-monitoring permission is not already granted") }
        if session.voiceChoice.liveRoute() == nil { blockers.append("no verified local speech model is configured") }
        if target?.bundle != configuration.expectedTargetBundle || target?.window == nil ||
            target?.matchesDocument(configuration.targetURL) != true {
            blockers.append("the isolated target document is not foreground and accessible")
        }
        if !local { blockers.append("configured planner is not a locally provable no-cost route") }
        if !blockers.isEmpty { throw ProductionE2EError.invalidConfiguration(blockers.joined(separator: "; ")) }
        return ProductionE2EEvidence(
            runID: configuration.runID, outcome: .blocked,
            provenance: fixtureSignals.isEmpty ? "preflight-no-capture" : "fixture", blocker: nil,
            appBundleID: Bundle.main.bundleIdentifier, appExecutable: executable, targetBundle: target?.bundle,
            plannerRoute: planner?.routeID, plannerModel: nil, plannerIsLocalNoCost: local,
            microphonePermission: permission.microphone, screenPermission: permission.screenRecording,
            accessibilityPermission: permission.accessibility, inputMonitoringPermission: permission.inputMonitoring,
            operatorPresent: configuration.operatorPresent, microphoneDriver: "not-started", screenDriver: "not-started",
            realMicrophoneStarted: false,
            realScreenFrameCaptured: false, disposableTokenObserved: false, configuredPlannerObserved: false,
            modelTurnObserved: false, fixtureSignals: fixtureSignals, startedAt: startedAt, finishedAt: Date()
        )
    }

    private func blockedEvidence(_ blocker: String) -> ProductionE2EEvidence {
        let permission = PermissionManager.currentSnapshot()
        return ProductionE2EEvidence(
            runID: configuration.runID, outcome: .blocked, provenance: "preflight-no-capture", blocker: blocker,
            appBundleID: Bundle.main.bundleIdentifier,
            appExecutable: Bundle.main.executableURL?.lastPathComponent ?? "", targetBundle: session.foreground()?.bundle,
            plannerRoute: session.preferredPlannerModel?.routeID, plannerModel: nil, plannerIsLocalNoCost: false,
            microphonePermission: permission.microphone, screenPermission: permission.screenRecording,
            accessibilityPermission: permission.accessibility, inputMonitoringPermission: permission.inputMonitoring,
            operatorPresent: configuration.operatorPresent, microphoneDriver: "not-started", screenDriver: "not-started",
            realMicrophoneStarted: false,
            realScreenFrameCaptured: false, disposableTokenObserved: false, configuredPlannerObserved: false,
            modelTurnObserved: false, fixtureSignals: detectedFixtureSignals(planner: session.preferredPlannerModel),
            startedAt: startedAt, finishedAt: Date()
        )
    }

    private func detectedFixtureSignals(planner: PlannerModelSelection?) -> [String] {
        let environment = ProcessInfo.processInfo.environment
        let known = [
            "XCTestConfigurationFilePath", "CANOPY_TEST_BRAIN_PYTHON", "CANOPY_DOCUMENT_TEST",
            "CANOPY_WEB_SMOKE", "CANOPY_VISION_TEST",
        ]
        var signals = known.filter { environment[$0] != nil }.map { "environment:\($0)" }
        if CommandLine.arguments.contains("--mascot-render-test") { signals.append("argument:mascot-render-test") }
        if let route = planner?.routeID.lowercased(), ["fake", "fixture", "demo", "mock"].contains(route) {
            signals.append("planner:\(route)")
        }
        return signals.sorted()
    }

    private func updateRuntimeProvenance(_ evidence: inout ProductionE2EEvidence) {
        evidence.observeRuntime(
            microphoneActive: session.isLiveStreaming,
            microphoneDriver: session.audio.driverProvenance.rawValue,
            screenFrameAvailable: session.frameProbe != nil,
            screenDriver: session.windowStream?.driverProvenance,
            detectedFixtureSignals: detectedFixtureSignals(planner: session.preferredPlannerModel)
        )
    }

    private func write(_ evidence: ProductionE2EEvidence, to validatedEvidenceURL: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(evidence)
        try data.write(to: validatedEvidenceURL, options: .atomic)
    }
}
