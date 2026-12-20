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
        #expect(snapshot.issues[0].remedy.contains("Accessibility"))
        #expect(!snapshot.issues.contains(.ambiguousTarget))
    }

    @Test func captureAndDrivePermissionsHaveDistinctRemedies() {
        var screenInput = CanopyDiagnosticInput()
        screenInput.permissions = permissions(screen: false)
        screenInput.windowSharingEnabled = true
        let screen = CanopyDiagnosticsModel.snapshot(input: screenInput)
        #expect(screen.issues == [.screenRecording])
        #expect(screen.issues[0].remedy.contains("Screen Recording"))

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
        #expect(drive.issues[1].remedy.contains("Drive mode"))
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
        input.targetApp = "com.example.TextEdit"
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
        externalInput.targetApp = "com.example.ShouldNotBeClaimed"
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
        input.targetApp = "com.example.SecretEditor"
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
        input.targetApp = "/Users/meraj/Private Goal — delete production"

        let snapshot = CanopyDiagnosticsModel.snapshot(input: input)

        #expect(snapshot.targetApp == nil)
        #expect(snapshot.supportReport.contains("app_target=unknown"))
        #expect(!snapshot.supportReport.contains("meraj"))
        #expect(!snapshot.supportReport.contains("production"))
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
        #expect(snapshot.speechRecipient == .openAI)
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
}
