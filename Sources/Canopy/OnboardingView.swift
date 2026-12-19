import AppKit
import CanopyBrainClient
import CanopyDesktop
import SwiftUI

public typealias OnboardingStep = FirstRunStep

/// Four-step first-run consent, per-role readiness, nonmutating preflight, and disposable-target practice UI.
public struct OnboardingView: View {
    @StateObject private var model: FirstRunSetupModel
    public let onFinish: () -> Void

    public init(onFinish: @escaping () -> Void) {
        self.onFinish = onFinish
        let deps = FirstRunDependencies(
            desktopPreflightProvider: {
                let probeSteps: [Intent] = [
                    .open(.textEdit, .left),
                    .inspect(.textEdit),
                    .read(.textEdit),
                    .open(.calculator, nil),
                ]
                return Preflight.check(probeSteps).map { finding in
                    let targetName: String
                    if finding.index >= 1, finding.index <= probeSteps.count {
                        targetName = probeSteps[finding.index - 1].summary
                    } else {
                        targetName = "Target \(finding.index)"
                    }
                    return NonmutatingDesktopProbeFinding(
                        targetName: targetName,
                        message: finding.message,
                        blocked: finding.blocked
                    )
                }
            },
            brokerCheckProvider: {
                if ExecutionBroker.shared != nil {
                    return (
                        true,
                        "Single-writer execution broker initialized (no write grant admitted during preflight).",
                        nil
                    )
                }
                return (
                    false,
                    "Single-writer execution broker unavailable (read-only mode active).",
                    "Check permissions on ~/Library/Application Support/Canopy/Writer and recheck."
                )
            }
        )
        _model = StateObject(wrappedValue: FirstRunSetupModel(dependencies: deps))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            ProgressView(
                value: Double(model.step.rawValue),
                total: Double(FirstRunStep.allCases.count)
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(model.step.title).font(.headline)
                Text(model.step.subtitle).font(.caption).foregroundStyle(.secondary)
            }

            ScrollView {
                stepContent
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(.trailing, 8)
            }
            .frame(maxWidth: .infinity, minHeight: 340, maxHeight: 380)

            Divider()
            footer
        }
        .padding(20)
        .frame(width: 660)
        .onChange(of: model.step) { _, newStep in
            if newStep == .preflightChecks {
                model.runPreflightChecks()
            }
        }
    }

    private var header: some View {
        HStack {
            Label("Canopy Setup", systemImage: "leaf.fill")
                .font(.title3.bold())
                .foregroundStyle(.green)
            Spacer()
            Text("Step \(model.step.rawValue) of \(FirstRunStep.allCases.count)")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
        }
    }

    private var footer: some View {
        HStack {
            if model.step.rawValue > 1 {
                Button("Back") {
                    if let prev = FirstRunStep(rawValue: model.step.rawValue - 1) {
                        model.step = prev
                    }
                }
            }
            Spacer()
            if model.step == .guidedPractice {
                Button("Finish Setup") {
                    if model.practiceState.writtenReadinessSummary == nil {
                        model.generateWrittenReadinessSummary()
                    }
                    model.persist()
                    onFinish()
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button("Continue") {
                    if let next = FirstRunStep(rawValue: model.step.rawValue + 1) {
                        model.step = next
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    @ViewBuilder
    private var stepContent: some View {
        switch model.step {
        case .inputAndConsent:
            step1InputAndConsent
        case .routeSelection:
            step2RouteSelection
        case .preflightChecks:
            step3PreflightChecks
        case .guidedPractice:
            step4GuidedPractice
        }
    }

    // MARK: - Step 1: Typed Input, Independent Media Opt-Ins, AX vs Input Authority, Local Dry Run

    private var step1InputAndConsent: some View {
        VStack(alignment: .leading, spacing: 12) {
            GroupBox("1. Input & Independent Media Opt-Ins (No Media by Default)") {
                VStack(alignment: .leading, spacing: 8) {
                    Label(
                        "Typed input is enabled by default with microphone, screen images, and camera off.",
                        systemImage: "keyboard"
                    )
                    .font(.callout)

                    mediaOptInRow(
                        title: "Microphone (Audio input only)",
                        subtitle: "Independent of screen images and camera. Stops when Mic toggles off.",
                        isOn: $model.inputPreferences.microphoneOptIn,
                        granted: model.permissions.microphone,
                        permission: .microphone
                    )
                    mediaOptInRow(
                        title: "Screen Images (Approved window only)",
                        subtitle: "Independent of microphone and camera. Password managers are excluded.",
                        isOn: $model.inputPreferences.screenImagesOptIn,
                        granted: model.permissions.screenRecording,
                        permission: .screenRecording
                    )
                    mediaOptInRow(
                        title: "Camera (Participant-consented tasks)",
                        subtitle: "Independent of microphone and screen images.",
                        isOn: $model.inputPreferences.cameraOptIn,
                        granted: model.permissions.camera,
                        permission: .camera
                    )
                }
                .padding(6)
            }

            GroupBox("2. AX Read Access vs Input Authority (Separate Grants)") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Accessibility (AX read access) only reads UI structure and controls. It never grants mouse or keyboard takeover (Drive input authority).")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    mediaOptInRow(
                        title: "AX Read Access (Accessibility)",
                        subtitle: "Reads UI controls and window bounds without taking over your pointer.",
                        isOn: $model.inputPreferences.axReadOptIn,
                        granted: model.permissions.accessibility,
                        permission: .accessibility
                    )
                    mediaOptInRow(
                        title: "Drive Input Authority (Input Monitoring)",
                        subtitle: "Required only when you explicitly grant real pointer/keyboard Drive mode.",
                        isOn: $model.inputPreferences.inputAuthorityOptIn,
                        granted: model.permissions.inputMonitoring,
                        permission: .inputMonitoring
                    )

                    HStack {
                        Button("Refresh Permission Status") {
                            model.refreshPermissions()
                        }
                        .controlSize(.small)
                        Spacer()
                        Text("Usable now: \(model.modeUsability.usableModeLabels.joined(separator: ", "))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(6)
            }

            GroupBox("3. Try a Local Dry Run Before Granting Permissions") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        TextField("Dry Run prompt", text: $model.dryRunPrompt)
                            .textFieldStyle(.roundedBorder)
                        Button("Run Local Dry Run") {
                            model.runLocalDryRun()
                        }
                        .controlSize(.small)
                    }
                    if let dryRun = model.lastDryRunResult {
                        Label(dryRun.connectionBadgeText, systemImage: "waveform.path.ecg")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                        Text(dryRun.simulatedPlanSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("A denied capability leaves Dry Run and unrelated modes usable.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(6)
            }
        }
    }

    private func mediaOptInRow(
        title: String,
        subtitle: String,
        isOn: Binding<Bool>,
        granted: Bool,
        permission: CanopyPermission
    ) -> some View {
        HStack(alignment: .top) {
            Toggle(isOn: isOn) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.callout.weight(.medium))
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.checkbox)
            Spacer()
            Text(granted ? "OS: Granted" : "OS: Not granted")
                .font(.caption2.monospaced())
                .foregroundStyle(granted ? .green : .secondary)
            Button("Settings") {
                NSWorkspace.shared.open(permission.systemSettingsURL)
            }
            .controlSize(.mini)
        }
    }

    // MARK: - Step 2: Per-Role Route Selection & Readiness Badges

    private var step2RouteSelection: some View {
        VStack(alignment: .leading, spacing: 12) {
            GroupBox("Routing Policy, Spend Cap & Integration Direction") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Integration", selection: $model.integrationMode) {
                        ForEach(BrainIntegrationMode.allCases, id: \.rawValue) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text(model.integrationMode.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle("Default: No remote sharing (block cloud routes & cloud fallbacks)", isOn: $model.noRemoteSharing)
                        .font(.callout)

                    HStack {
                        ForEach(RoutePreset.allCases) { preset in
                            Button(preset.rawValue) {
                                model.applyPreset(preset)
                            }
                            .controlSize(.small)
                        }
                    }

                    HStack {
                        Text("Session BudgetGuard Cap:")
                        Slider(value: $model.maxSpendUSD, in: 0.25...20.0, step: 0.25)
                        Text(String(format: "$%.2f", model.maxSpendUSD))
                            .font(.body.monospacedDigit().bold())
                    }

                    HStack {
                        Picker("Keychain Key", selection: $model.keyEnvName) {
                            ForEach(BrainProcessManager.knownKeyEnvVars, id: \.self) { Text($0).tag($0) }
                        }
                        .frame(maxWidth: 220)
                        SecureField("API key (stored in Keychain only)", text: $model.apiKeyInput)
                            .textFieldStyle(.roundedBorder)
                        Button("Save Key") { model.saveAPIKey() }
                            .disabled(model.apiKeyInput.isEmpty)
                            .controlSize(.small)
                    }
                    if !model.keySavedNotice.isEmpty {
                        Text(model.keySavedNotice).font(.caption).foregroundStyle(.green)
                    }

                    Label(model.handshakeState.summary, systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption.monospaced())
                        .foregroundStyle(model.handshakeState.isVerified ? .green : .orange)
                }
                .padding(6)
            }

            ForEach(RouteRole.allCases) { role in
                if let route = model.roleRoutes[role] {
                    roleRouteCard(role: role, route: route)
                }
            }
        }
    }

    private func roleRouteCard(role: RouteRole, route: RoleRouteConfiguration) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(role.title).font(.callout.bold())
                    readinessBadge(route.readiness.status)
                    Spacer()
                    Menu(route.displayName) {
                        ForEach(RouteCatalog.options(for: role), id: \.providerSpec) { option in
                            Button(option.displayName) {
                                model.selectRoute(option, for: role)
                            }
                        }
                    }
                    .controlSize(.small)
                }

                Group {
                    Text("Endpoint: \(route.endpoint) · Model: \(route.modelID.isEmpty ? "unconfigured" : route.modelID) (v: \(route.readiness.disclosedVersion))")
                    Text("Ownership: \(route.ownership.rawValue) · Cost: \(route.costBasis.summary)")
                    Text("Expected data: \(route.expectedData.joined(separator: ", "))")
                    let fallbacks = route.effectiveFallbacks(noRemoteSharing: model.noRemoteSharing)
                    let fallbackLabel = fallbacks.isEmpty
                        ? (route.hasBlockedRemoteFallback(noRemoteSharing: model.noRemoteSharing)
                            ? "None (remote fallback blocked by no-remote-sharing)"
                            : "None")
                        : fallbacks.map { "\($0.providerSpec) (\($0.endpoint))" }.joined(separator: ", ")
                    Text("Fallbacks: \(fallbackLabel)")
                    if let note = route.aggregatorRoutingNote {
                        Text("Aggregator note: \(note)").foregroundStyle(.orange)
                    }
                    Text("Last check: \(route.readiness.formattedLastCheck) — \(route.readiness.reason)")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(4)
        }
    }

    private func readinessBadge(_ status: ReadinessStatus) -> some View {
        let color: Color = switch status {
        case .unconfigured: .secondary
        case .blocked: .red
        case .availableForText: .blue
        case .availableForVision: .indigo
        case .qualifiedForThisTask: .green
        case .degraded: .orange
        }
        return Text(status.displayLabel)
            .font(.caption2.monospaced().bold())
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }

    // MARK: - Step 3: Nonmutating Preflight Capability Checks

    private var step3PreflightChecks: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Nonmutating checks (reuses Preflight.check without a reviewed step list).")
                        .font(.callout)
                    if let report = model.preflightReport {
                        Text(report.summaryLine)
                            .font(.caption.monospaced())
                            .foregroundStyle(report.hasBlockers ? .orange : .green)
                    }
                }
                Spacer()
                Button("Recheck All") {
                    model.runPreflightChecks()
                }
                .controlSize(.small)
            }

            Toggle("Consent to network cost for harmless remote test payloads", isOn: $model.consentedToTestPayloadNetworkCost)
                .font(.caption)
                .onChange(of: model.consentedToTestPayloadNetworkCost) { _, _ in
                    model.runPreflightChecks()
                }

            if let report = model.preflightReport {
                ForEach(report.items) { item in
                    GroupBox {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: preflightIcon(item.status))
                                .foregroundStyle(preflightColor(item.status))
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(item.category.rawValue)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                    Text("·").foregroundStyle(.secondary)
                                    Text(item.title).font(.callout.weight(.medium))
                                }
                                Text(item.detail).font(.caption).foregroundStyle(.secondary)
                                if let fix = item.actionableFix {
                                    Text("Fix: \(fix)").font(.caption).foregroundStyle(.orange)
                                }
                            }
                            Spacer()
                            if let perm = item.systemSettingsPermission {
                                Button("Open Settings") {
                                    NSWorkspace.shared.open(perm.systemSettingsURL)
                                }
                                .controlSize(.mini)
                            }
                        }
                        .padding(2)
                    }
                }
            }
        }
        .onAppear {
            if model.preflightReport == nil {
                model.runPreflightChecks()
            }
        }
    }

    private func preflightIcon(_ status: PreflightItemStatus) -> String {
        switch status {
        case .passed: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .blocked: "xmark.octagon.fill"
        }
    }

    private func preflightColor(_ status: PreflightItemStatus) -> Color {
        switch status {
        case .passed: .green
        case .warning: .orange
        case .blocked: .red
        }
    }

    // MARK: - Step 4: Disposable-Target Guided Practice

    private var step4GuidedPractice: some View {
        let practice = model.practiceState
        return VStack(alignment: .leading, spacing: 10) {
            GroupBox("Connection & Target Status") {
                VStack(alignment: .leading, spacing: 6) {
                    Label(
                        practice.connectionKind.badgeLabel,
                        systemImage: practice.connectionKind.isLiveConnection ? "checkmark.shield.fill" : "theatermasks.fill"
                    )
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(practice.connectionKind.isLiveConnection ? .green : .orange)

                    Text("Disposable Target: \(practice.targetName)")
                        .font(.caption.monospaced())
                    Text("Current Content: \(practice.currentContent)")
                        .font(.caption)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                }
                .padding(4)
            }

            GroupBox("Guided Practice Milestones") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        milestoneButton(
                            "1. Practice Guide",
                            done: practice.practicedGuide
                        ) { model.practiceGuideOnDisposableTarget() }

                        milestoneButton(
                            "2. Grant Drive Separately",
                            done: practice.driveGrantedSeparately
                        ) { model.grantDriveSeparatelyForPractice() }

                        milestoneButton(
                            "3. Apply Edit",
                            done: practice.appliedChange
                        ) { model.beginAndApplyDisposableChange() }
                        .disabled(!practice.driveGrantedSeparately)
                    }

                    HStack(spacing: 8) {
                        Button("4. Trigger Stop / Esc×2") {
                            model.triggerStopInterruptDuringPractice()
                        }
                        .tint(.red)
                        .controlSize(.small)

                        milestoneButton(
                            "5. Verify Change",
                            done: practice.verifiedChange
                        ) { model.verifyDisposableChange() }

                        milestoneButton(
                            "6. Try Supported Undo",
                            done: practice.triedSupportedUndo
                        ) { model.trySupportedUndoOnDisposableTarget() }
                        .disabled(!practice.canTrySupportedUndo)

                        Button("7. Write Summary") {
                            model.generateWrittenReadinessSummary()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .padding(4)
            }

            if let summary = practice.writtenReadinessSummary {
                GroupBox("Written Readiness Summary") {
                    Text(summary)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(4)
                }
            }

            if !practice.eventLog.isEmpty {
                GroupBox("Practice Log") {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(practice.eventLog.enumerated()), id: \.offset) { _, line in
                            Text("• \(line)").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4)
                }
            }
        }
    }

    private func milestoneButton(_ title: String, done: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: done ? "checkmark.circle.fill" : "circle")
        }
        .controlSize(.small)
    }
}
