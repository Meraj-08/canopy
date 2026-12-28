import ApplicationServices
import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct CanopyDiagnosticsTests {
    private func permissions(
        accessibility: Bool = true,
        screen: Bool = true,
        microphone: Bool = true,
        input: Bool = true,
        camera: Bool = false
    ) -> PermissionSnapshot {
        PermissionSnapshot(
            screenRecording: screen,
            accessibility: accessibility,
            microphone: microphone,
            inputMonitoring: input,
            camera: camera
        )
    }

    @Test func healthyConnectedAndUserStoppedSharingStatesDoNotCreateFailures() {
        var connectedInput = CanopyDiagnosticInput()
        connectedInput.connectionState = .connected
        connectedInput.statusText = "Connected (1234abcd)"
        connectedInput.permissions = permissions()
        #expect(CanopyDiagnosticsModel.snapshot(input: connectedInput).issues.isEmpty)

        var stoppedSharingInput = CanopyDiagnosticInput()
        stoppedSharingInput.statusText = "Screen sharing revoked"
        stoppedSharingInput.permissions = permissions()
        let stopped = CanopyDiagnosticsModel.snapshot(input: stoppedSharingInput)
        #expect(stopped.windowCapture == .off)
        #expect(stopped.issues.isEmpty)
    }

    @Test func missingAccessibilityHasItsOwnRemedy() {
        var input = CanopyDiagnosticInput()
        input.activeMode = .background
        input.permissions = permissions(accessibility: false)

        let snapshot = CanopyDiagnosticsModel.snapshot(input: input)

        #expect(snapshot.issues == [.accessibility])
        #expect(snapshot.issues[0].remedy.contains(CanopyPermission.accessibility.settingsName))
        #expect(!snapshot.issues.contains(.ambiguousTarget))
    }

    @Test func captureAndDrivePermissionsHaveDistinctRemedies() {
        var screenInput = CanopyDiagnosticInput()
        screenInput.permissions = permissions(screen: false)
        screenInput.windowSharingEnabled = true
        let screen = CanopyDiagnosticsModel.snapshot(input: screenInput)
        #expect(screen.issues == [.screenRecording])
        #expect(screen.issues[0].remedy.contains(CanopyPermission.screenRecording.settingsName))

        var microphoneInput = CanopyDiagnosticInput()
        microphoneInput.permissions = permissions(microphone: false)
        microphoneInput.microphoneEnabled = true
        let microphone = CanopyDiagnosticsModel.snapshot(input: microphoneInput)
        #expect(microphone.issues == [.microphone])
        #expect(microphone.issues[0].remedy.contains("Microphone"))

        var driveInput = CanopyDiagnosticInput()
        driveInput.activeMode = .drive
        driveInput.permissions = permissions(input: false)
        driveInput.driveConsent = false
        let drive = CanopyDiagnosticsModel.snapshot(input: driveInput)
        #expect(Set(drive.issues) == [.inputMonitoring, .driveConsent])
        #expect(drive.issues[0].remedy.contains("Input Monitoring"))
        #expect(drive.issues[1].remedy.contains("press Allow"))
    }

    @Test func absentKeyChangedRouteAndFailedConnectionAreNotConflated() {
        var keyInput = CanopyDiagnosticInput()
        keyInput.plannerStatusText = "Authentication failed: required API key is absent"
        let key = CanopyDiagnosticsModel.snapshot(input: keyInput)
        #expect(key.issues == [.plannerKey])

        var speechKeyInput = CanopyDiagnosticInput()
        speechKeyInput.statusText = "Voice unavailable: transcription authentication failed"
        let speechKey = CanopyDiagnosticsModel.snapshot(input: speechKeyInput)
        #expect(speechKey.issues == [.speechKey])

        var routeInput = CanopyDiagnosticInput()
        routeInput.plannerStatusText = "Selected route changed; a new route digest is required"
        let route = CanopyDiagnosticsModel.snapshot(input: routeInput)
        #expect(route.issues == [.plannerRoute])
        #expect(route.issues[0].remedy.contains("fresh route handshake"))

        var connectionInput = CanopyDiagnosticInput()
        connectionInput.statusText = "Local brain stopped before it was ready"
        let connection = CanopyDiagnosticsModel.snapshot(input: connectionInput)
        #expect(connection.issues == [.connection])
        #expect(connection.issues[0].remedy.contains("no connection test"))
    }

    @Test func ambiguousTargetDoesNotSuggestAnotherCaptureScope() {
        var input = CanopyDiagnosticInput()
        input.permissions = permissions()
        input.windowSharingEnabled = true
        input.statusText = "Target changed or unavailable. Focus the intended window and try again."

        let snapshot = CanopyDiagnosticsModel.snapshot(input: input)

        #expect(snapshot.windowCapture == .held)
        #expect(snapshot.issues == [.ambiguousTarget])
        #expect(snapshot.issues[0].remedy.contains("one intended, non-secure window"))
        #expect(snapshot.issues[0].remedy.contains("not substitute another app"))
    }

    @Test func unresolvedEffectsTakePriorityAndWarnAgainstAutomaticRetry() {
        var input = CanopyDiagnosticInput()
        input.unresolvedEffectCount = 2
        input.target = .bound("com.example.TextEdit")
        input.statusText = "Stopped. A desktop change may have occurred. Check the target."

        let snapshot = CanopyDiagnosticsModel.snapshot(input: input)

        #expect(snapshot.issues.first == .unresolvedEffects)
        #expect(snapshot.issues[0].remedy.contains("Do not retry automatically"))
        #expect(snapshot.unresolvedEffectCount == 2)
        #expect(snapshot.supportReport.contains("unresolved_effects=2"))
        #expect(snapshot.supportReport.contains("app_target=known"))
        #expect(!snapshot.supportReport.contains("com.example.TextEdit"))
    }

    @Test func microphoneStateDistinguishesEnabledFromActuallyStreaming() {
        var input = CanopyDiagnosticInput()
        input.permissions = permissions()
        input.microphoneEnabled = true
        #expect(CanopyDiagnosticsModel.snapshot(input: input).microphoneCapture == .enabled)

        input.microphoneStreaming = true
        #expect(CanopyDiagnosticsModel.snapshot(input: input).microphoneCapture == .active)

        input.microphoneEnabled = false
        #expect(CanopyDiagnosticsModel.snapshot(input: input).microphoneCapture == .unknown)

        input.microphoneStreaming = false
        #expect(CanopyDiagnosticsModel.snapshot(input: input).microphoneCapture == .off)
    }

    @Test func externalAndUnknownRoutesRemainExplicitlyUnknown() {
        var externalInput = CanopyDiagnosticInput()
        externalInput.integrationMode = .externalAgentUsesCanopy
        externalInput.plannerRecipient = .external
        externalInput.target = .bound("com.example.ShouldNotBeClaimed")
        let external = CanopyDiagnosticsModel.snapshot(input: externalInput)
        #expect(external.targetApp == nil)
        #expect(external.targetTitle.contains("external-agent"))
        #expect(external.supportReport.contains("app_target=external"))
        #expect(external.supportReport.contains("planner_recipient=external"))
        #expect(!external.supportReport.contains("ShouldNotBeClaimed"))

        var unknownInput = CanopyDiagnosticInput()
        unknownInput.isRunning = true
        unknownInput.plannerRecipient = .unknown
        let unknown = CanopyDiagnosticsModel.snapshot(input: unknownInput)
        #expect(unknown.issues == [.plannerRoute])
        #expect(unknown.plannerRecipient.title.contains("not verified"))
    }

    @Test func localOnlyRejectsRemotePlannerWithoutInventingARecipient() {
        var input = CanopyDiagnosticInput()
        input.localOnly = true
        input.plannerRecipient = .openAI

        let snapshot = CanopyDiagnosticsModel.snapshot(input: input)

        #expect(snapshot.issues == [.plannerRoute])
        #expect(snapshot.supportReport.contains("planner_recipient=openai"))
        #expect(snapshot.supportReport.contains("local_only=true"))
    }

    @Test func supportReportIsAllowlistOnlyAndDropsAdversarialContent() {
        let secret = "sk-live-do-not-copy-7f42"
        let goal = "Delete the production folder named Meraj Private"
        let privatePath = "/Users/meraj/Library/Private/goal.txt"
        var input = CanopyDiagnosticInput()
        input.target = .bound("com.example.SecretEditor")
        input.plannerRecipient = .unknown
        input.speechRecipient = .unknown
        input.statusText = "Brain error: \(goal) at \(privatePath) with \(secret)"
        input.plannerStatusText = "Untrusted custom endpoint https://user:password@example.invalid/private"
        input.unresolvedEffectCount = 1

        let report = CanopyDiagnosticsModel.snapshot(input: input).supportReport

        for excluded in [secret, goal, privatePath, "SecretEditor", "password", "example.invalid", "Untrusted custom"] {
            #expect(!report.contains(excluded))
        }
        let allowedKeys: Set<String> = [
            "schema_version", "privacy", "integration", "mode", "task_state", "connection",
            "planner_recipient", "planner_fallback_recipient", "stt_recipient",
            "microphone_capture", "window_capture", "app_target", "accessibility",
            "screen_recording", "microphone_permission", "input_monitoring", "camera_permission",
            "local_only", "drive_consent", "unresolved_effects", "issues", "excluded"
        ]
        #expect(report.hasPrefix("Canopy Support Report\nschema_version=1\nprivacy=allowlist_only\n"))
        for line in report.split(separator: "\n").dropFirst() {
            let key = String(line.split(separator: "=", maxSplits: 1).first ?? "")
            #expect(allowedKeys.contains(key), "Unexpected support report field: \(key)")
        }
    }

    @Test func unsafeAppTargetTextIsTreatedAsUnknownAndExcluded() {
        var input = CanopyDiagnosticInput()
        input.target = .bound("/Users/meraj/Private Goal — delete production")

        let snapshot = CanopyDiagnosticsModel.snapshot(input: input)

        #expect(snapshot.targetApp == nil)
        #expect(snapshot.supportReport.contains("app_target=unknown"))
        #expect(!snapshot.supportReport.contains("meraj"))
        #expect(!snapshot.supportReport.contains("production"))
    }

    @Test func submissionIsUnconfirmedAndOldTargetsDisappearOnStopOrRefusal() throws {
        let domain = "CanopyDiagnosticsTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let app = try #require(DesktopTarget(pid: 999999, bundle: "com.example.Draft", window: nil))
        var samples = 0
        let session = LiveSessionController(defaults: defaults, foreground: { samples += 1; return app })
        session.setHUDVisible(true)
        func read() -> CanopyDiagnosticSnapshot {
            CanopyDiagnosticsModel.snapshot(liveSession: session, defaults: defaults, permissions: permissions())
        }
        // Synchronous on the main actor. Stop retires the queued task before any connection.
        #expect(session.sendCommand("Sensitive draft", mode: .dryRun))
        let pending = read()
        #expect(pending.target == .submitted(app.bundle))
        #expect(pending.targetTitle.contains("unconfirmed"))
        #expect(pending.targetApp == nil)
        #expect(pending.supportReport.contains("app_target=unknown"))
        #expect(!pending.supportReport.contains(app.bundle))
        #expect(!pending.supportReport.contains("Sensitive draft"))
        #expect(samples == 1)
        session.emergencyStop(reason: "Stopped")
        #expect(session.targetBundle == app.bundle)
        #expect(read().target == .unknown)
        #expect(!session.sendCommand("No consent", mode: .drive))
        #expect(read().target == .unknown)
        session.conversations.setPrivate(true)
        #expect(read().target == .unknown)
        #expect(session.targetBundle == nil)
    }

    @Test func currentBindingBeforeFirstActionAndAfterSwitchRequiresExactWindow() throws {
        // Opaque identity handles only. No AX reads, real apps or actions.
        let a = AXUIElementCreateApplication(999998)
        let b = AXUIElementCreateApplication(999999)
        let first = try #require(DesktopTarget(pid: 999998, bundle: "com.example.Editor", window: a))
        let second = try #require(DesktopTarget(pid: 999999, bundle: "com.example.Notes", window: b))
        var input = CanopyDiagnosticInput()
        input.isRunning = true
        input.connectionState = .connected
        func read(_ bound: DesktopTarget?, _ observed: DesktopTarget?) -> CanopyDiagnosticSnapshot {
            input.target = .current(bound: bound, observed: observed)
            return CanopyDiagnosticsModel.snapshot(input: input)
        }
        let before = read(first, first)
        #expect(before.targetApp == first.bundle)
        #expect(before.targetTitle == "Bound · " + first.bundle)
        #expect(read(first, second).target == .unknown)
        #expect(read(first, DesktopTarget(pid: first.pid, bundle: first.bundle, window: b)).target == .unknown)
        #expect(read(first, DesktopTarget(pid: second.pid, bundle: first.bundle, window: a)).target == .unknown)
        let after = read(second, second)
        #expect(after.targetApp == second.bundle)
        #expect(!after.targetTitle.contains(first.bundle))
        #expect(before.supportReport == after.supportReport)
        #expect(after.supportReport.contains("app_target=known"))
        #expect(!after.supportReport.contains(second.bundle))
        #expect(read(second, nil).target == .unknown)
        #expect(read(nil, second).target == .unknown)
        let noWindow = DesktopTarget(pid: first.pid, bundle: first.bundle, window: nil)
        #expect(read(noWindow, noWindow).target == .unknown)
    }

    @Test func submittedTargetsAreSanitizedAndSuppressedForExternalSessions() {
        var input = CanopyDiagnosticInput()
        input.target = .submitted("/Users/private/draft.txt")
        #expect(CanopyDiagnosticsModel.snapshot(input: input).target == .unknown)
        input.target = .submitted("com.example.Private")
        input.integrationMode = .externalAgentUsesCanopy
        let snapshot = CanopyDiagnosticsModel.snapshot(input: input)
        #expect(snapshot.target == .external)
        #expect(!snapshot.targetTitle.contains("Private"))
        #expect(snapshot.supportReport.contains("app_target=external"))
        #expect(!snapshot.supportReport.contains("Private"))
    }

    @Test func liveSessionRouteMappingNamesRecipientsWithoutLeakingModelOrKeyMaterial() {
        let domain = "CanopyDiagnosticsTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set("fake:demo", forKey: "canopy.providerChain")
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.selectPlannerModel(PlannerModelSelection(providerSpec: "openai:private-model-name"))
        var routes = RouteCatalog.defaultRoutes()
        routes[.transcription] = RouteCatalog.openAIWhisper()
        defaults.set(try? JSONEncoder().encode(routes), forKey: FirstRunSetupModel.roleRoutesDefaultsKey)

        let snapshot = CanopyDiagnosticsModel.snapshot(
            liveSession: session,
            defaults: defaults,
            permissions: permissions()
        )

        #expect(snapshot.plannerRecipient == .openAI)
        // Legacy setup metadata cannot activate an audio recipient.
        #expect(snapshot.speechRecipient == .unavailable)
        #expect(snapshot.windowCapture == .off)
        #expect(snapshot.windowRecipientTitle.contains("sharing is off"))
        #expect(!snapshot.supportReport.contains("private-model-name"))
        #expect(!snapshot.supportReport.contains("OPENAI_API_KEY"))

        defaults.set(BrainIntegrationMode.externalAgentUsesCanopy.rawValue, forKey: "canopy.integrationMode")
        let external = CanopyDiagnosticsModel.snapshot(
            liveSession: session,
            defaults: defaults,
            permissions: permissions()
        )
        #expect(external.plannerRecipient == .external)
    }

    @Test func unavailableShortcutProducesDedicatedRemedy() {
        var input = CanopyDiagnosticInput()
        input.permissions = permissions()
        input.shortcut = CanopyShortcutReadiness(
            preferred: AssistantShortcut.controlSpace.rawValue,
            active: nil,
            status: "unavailable"
        )

        let snapshot = CanopyDiagnosticsModel.snapshot(input: input)

        #expect(snapshot.issues == [.shortcutUnavailable])
        #expect(snapshot.issues[0].remedy.contains("Input Sources"))
        #expect(snapshot.shortcut?.title.contains("Unavailable") == true)

        input.shortcut = CanopyShortcutReadiness(
            preferred: AssistantShortcut.controlSpace.rawValue,
            active: AssistantShortcut.controlShiftSpace.rawValue,
            status: "fallback"
        )
        let fallback = CanopyDiagnosticsModel.snapshot(input: input)
        #expect(fallback.issues.isEmpty)
        #expect(fallback.shortcut?.title.contains("Fallback") == true)
    }

    @Test func appReadinessStoreWritesAllowlistedJSONAndExcludesSecrets() throws {
        let secret = "sk-live-secret-never-persist-9911"
        let goal = "Email confidential payroll report"
        let privatePath = "/Users/meraj/Private/payroll.csv"
        var input = CanopyDiagnosticInput()
        input.activeMode = .background
        input.connectionState = .connected
        input.permissions = permissions(accessibility: false, screen: false, microphone: true, input: false)
        input.plannerRecipient = .openAI
        input.speechRecipient = .localWhisper
        input.target = .bound("com.example.SecretPayroll")
        input.shortcut = CanopyShortcutReadiness(
            preferred: AssistantShortcut.controlSpace.rawValue,
            active: nil,
            status: "unavailable"
        )
        input.statusText = "Brain error: \(goal) at \(privatePath) with \(secret)"

        let snapshot = CanopyDiagnosticsModel.snapshot(input: input)
        let fixedNow = Date(timeIntervalSince1970: 1_766_200_000)
        let readiness = CanopyAppReadiness(
            snapshot: snapshot,
            now: fixedNow,
            pid: 4242,
            bundleIdentifier: "dev.canopy.Canopy",
            appVersion: "0.2.0"
        )

        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "CanopyReadinessTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        // Simulate an existing permissive directory (0755) to verify write tightens it to 0700.
        try FileManager.default.createDirectory(
            at: tempDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        let fileURL = tempDir.appending(path: "readiness.json")

        try CanopyReadinessStore.write(readiness, to: fileURL)
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: tempDir.path)
        let dirMode = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(dirMode == 0o700)
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)

        let raw = try String(contentsOf: fileURL, encoding: .utf8)
        for excluded in [secret, goal, privatePath, "SecretPayroll", "payroll"] {
            #expect(!raw.contains(excluded))
        }

        let decoded = try #require(CanopyReadinessStore.read(from: fileURL))
        #expect(decoded.schemaVersion == CanopyAppReadiness.currentSchemaVersion)
        #expect(decoded.privacy == "allowlist_only")
        #expect(decoded.source == "app")
        #expect(decoded.pid == 4242)
        #expect(decoded.appTarget == "known")
        #expect(decoded.permissions.accessibility == false)
        #expect(decoded.permissions.microphone == true)
        #expect(decoded.shortcut.status == "unavailable")
        #expect(decoded.issues.contains("accessibility"))
        #expect(decoded.issues.contains("shortcut_unavailable"))

        let untrustedMeta = CanopyAppReadiness(
            snapshot: snapshot,
            now: fixedNow,
            pid: 4242,
            bundleIdentifier: "evil.example.com",
            appVersion: secret
        )
        #expect(untrustedMeta.bundleIdentifier == "unknown")
        #expect(untrustedMeta.appVersion == "unknown")
    }

    @Test func diagnosticsSurfaceConnectsBoundedProductionTimingAndKeepsSupportReportClean() throws {
        let domain = "CanopyDiagnosticsTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.setHUDVisible(true)

        // Before any run, core Stop and First Visual Feedback rows are exposed as explicit missing/empty data.
        let initial = CanopyDiagnosticsModel.snapshot(
            liveSession: session, defaults: defaults, permissions: permissions()
        )
        #expect(initial.timingMetrics.count == 4)
        #expect(initial.timingClockOrigin == ProductionTimingLedger.macUptimeClockOrigin)
        #expect(initial.timingCapacity == ResponseTiming.limit)
        #expect(initial.timingMetrics.allSatisfy { !$0.hasMeasurements && $0.sampleCount == 0 && $0.summary == "No measurements · n=0" })

        // Run a real submission + explicit user Stop with a monotonic input timestamp and private content in the goal.
        let sensitive = "Review confidential merger memo for Meraj"
        #expect(session.sendCommand(sensitive, mode: .dryRun))
        session.emergencyStop(
            reason: "Stopped",
            stopTiming: .init(inputMs: ResponseTiming.uptimeMs(), surface: .assistantPanel)
        )

        let after = CanopyDiagnosticsModel.snapshot(
            liveSession: session, defaults: defaults, permissions: permissions()
        )
        let stopAck = try #require(after.timingMetrics.first { $0.id == ResponseTiming.Metric.stopAcknowledgement.key })
        let stopPres = try #require(after.timingMetrics.first { $0.id == ResponseTiming.Metric.stopPresentation.key })
        let fbAck = try #require(after.timingMetrics.first { $0.id == ResponseTiming.Metric.firstFeedbackAcknowledgement.key })
        let fbPres = try #require(after.timingMetrics.first { $0.id == ResponseTiming.Metric.firstFeedback.key })

        #expect(stopAck.sampleCount == 1 && stopAck.p95Ms != nil && stopAck.withinBudget == true)
        #expect(stopAck.stage == .inputToAcknowledgement)
        #expect(stopAck.summary.contains("p95 "))
        #expect(stopAck.summary.contains("target <150 ms (met)"))
        #expect(stopAck.summary.contains("n=1"))

        #expect(stopPres.sampleCount == 0 && stopPres.missingCount == 1 && stopPres.p95Ms == nil)
        #expect(stopPres.stage == .inputToPresentation)
        #expect(stopPres.summary == "No measurements · n=0 · missing=1")

        #expect(fbAck.sampleCount == 1 && fbAck.p95Ms != nil)
        #expect(fbPres.sampleCount == 0 && fbPres.missingCount == 1 && fbPres.p95Ms == nil)

        // Privacy: neither timing metrics nor supportReport ever leak goal text.
        let allTimingText = after.timingMetrics.map { "\($0.label) \($0.summary)" }.joined(separator: "\n")
        for forbidden in ["confidential", "merger", "Meraj", "memo"] {
            #expect(!allTimingText.lowercased().contains(forbidden.lowercased()))
            #expect(!after.supportReport.lowercased().contains(forbidden.lowercased()))
        }
    }
}
