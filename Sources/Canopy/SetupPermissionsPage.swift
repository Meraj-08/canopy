import AppKit
import AVFoundation
import CanopyBrainClient
import SwiftUI

/// Concise permission rows. Allowed ones fold to a line. The first missing
/// row carries the button. Nothing is requested until that button is pressed,
/// and returning from System Settings only rereads status.
@MainActor
public struct SetupPermissionsPage: View {
    @ObservedObject public var model: FirstRunSetupModel
    private let openSettings: (URL) -> Void
    private let microphoneAccessOverride: SetupMicrophoneAccess?
    private let ask: (CanopyPermission) async -> Void
    @SetupState private var asked: Set<CanopyPermission> = []
    private let history = PermissionGrantHistory()

    public init(model: FirstRunSetupModel) {
        self.init(
            model: model,
            openSettings: { url in
                _ = NSWorkspace.shared.open(url)
            },
            microphoneAccess: nil,
            ask: { await PermissionManager.ask(for: $0) }
        )
    }

    init(
        model: FirstRunSetupModel,
        openSettings: @escaping (URL) -> Void,
        microphoneAccess: SetupMicrophoneAccess?,
        ask: @escaping (CanopyPermission) async -> Void
    ) {
        self.model = model
        self.openSettings = openSettings
        self.microphoneAccessOverride = microphoneAccess
        self.ask = ask
    }

    public var body: some View {
        let grants = SetupPermissionActions.primaryOrder.map { model.permissions.isGranted($0) }
        let focus = SetupPermissionFocus.rows(grants)
        let access = microphoneAccess
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(SetupPermissionActions.allowedCount(model.permissions)) of 3 allowed")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("\(SetupPermissionActions.allowedCount(model.permissions)) of 3 system permissions allowed")
                Spacer()
                Button("Recheck") { model.refreshPermissions() }
                    .accessibilityHint("Refreshes permission status without requesting access.")
            }

            ForEach(Array(SetupPermissionActions.primaryOrder.enumerated()), id: \.element.id) { index, permission in
                if focus[index] == .done {
                    foldedRow(permission)
                } else {
                    openRow(permission, access: access)
                }
            }

            Text(limitNote(granted: grants.allSatisfy { $0 }))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            DisclosureGroup {
                advancedSettings
            } label: {
                Text("Advanced permission settings")
                    .font(.callout.weight(.semibold))
            }
            .accessibilityHint("Shows camera, Drive, and the separate opt-ins. Opening it changes nothing.")
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshPermissions()
        }
        .onChange(of: model.permissions, initial: true) { _, now in history.record(now) }
        .task {
            // The user can change access while System Settings is in front.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                model.updatePermissionsIfChanged()
            }
        }
    }

    private var microphoneAccess: SetupMicrophoneAccess {
        if let microphoneAccessOverride { return microphoneAccessOverride }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .authorized
        case .denied: return .denied
        case .restricted: return .restricted
        default: return .notDetermined
        }
    }

    private func limitNote(granted: Bool) -> String {
        if granted {
            return "Microphone use still requires a separate choice on the Voice page."
        }
        return "If macOS asks you to restart Canopy, setup resumes here."
    }

    private func foldedRow(_ permission: CanopyPermission) -> some View {
        let limited = permission == .accessibility && model.permissions.accessibilityChosenAppsOnly
        return SetupRowCard(granted: true) {
            HStack(spacing: 10) {
                Image(systemName: icon(permission))
                    .frame(width: 22)
                    .accessibilityHidden(true)
                Text(permission.settingsName)
                    .font(.body.weight(.semibold))
                Spacer()
                Text(limited ? "Only apps you chose" : "Allowed")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.green)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(permission.settingsName): \(limited ? "allowed only for apps you chose" : "allowed")")
    }

    private func openRow(_ permission: CanopyPermission, access: SetupMicrophoneAccess) -> some View {
        let action = SetupPermissionActions.button(
            permission: permission,
            granted: false,
            asked: asked.contains(permission),
            microphone: access,
            canPromptMicrophone: Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil
        )
        return SetupRowCard() {
            HStack(alignment: .center, spacing: 9) {
                Image(systemName: icon(permission))
                    .font(.body.weight(.semibold))
                    .frame(width: 32, height: 32)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(permission.settingsName)
                        .font(.body.weight(.semibold))
                    Text(why(permission))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if history.belongsToOlderBuild(permission, in: model.permissions) {
                        Text("An older Canopy build had access. Check this build in \(permission.settingsName).")
                            .font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    if asked.contains(permission), permission != .microphone {
                        Text(permission.allowStep).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    if permission == .microphone, let note = SetupPermissionActions.microphoneNote(granted: false, access: access) {
                        Text(note)
                            .font(.callout.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                Text("Not allowed")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("\(permission.rawValue): not allowed yet")
                if let action {
                    Button(SetupPermissionActions.title(for: action)) {
                        perform(action, permission: permission)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityHint(SetupPermissionActions.hint(for: action, permission: permission))
                }
            }
        }
    }

    @ViewBuilder
    private var advancedSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Opt-ins stay off until you turn them on. A toggle does not prompt macOS or move the pointer.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            optInToggle("AX read access", detail: "Reads controls only. Separate from Drive.", key: \.axReadOptIn)
            optInToggle("Screen images", detail: "Approved windows only. Password managers stay excluded.", key: \.screenImagesOptIn)
            optInToggle("Camera", detail: "Participant-consented tasks only.", key: \.cameraOptIn)
            optInToggle("Drive input authority", detail: "Saved preference for real pointer and keyboard control. Practice does not change this switch.", key: \.inputAuthorityOptIn)
            extraRow(.camera)
            extraRow(.inputMonitoring)
        }
        .padding(.top, 6)
    }

    private func optInToggle(
        _ title: String,
        detail: String,
        key: WritableKeyPath<InputModalityPreferences, Bool>
    ) -> some View {
        Toggle(isOn: Binding(get: {
            model.inputPreferences[keyPath: key]
        }, set: { value in
            var preferences = model.inputPreferences
            preferences[keyPath: key] = value
            model.inputPreferences = preferences
        })) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .toggleStyle(.switch)
        .accessibilityHint("Saves this opt-in on the setup model. Does not request a system permission.")
    }

    private func extraRow(_ permission: CanopyPermission) -> some View {
        let granted = model.permissions.isGranted(permission)
        return HStack(spacing: 8) {
            Text(permission.rawValue)
                .font(.callout.weight(.semibold))
            Text(granted ? "Allowed" : "Not yet")
                .font(.caption.weight(.semibold))
                .foregroundStyle(granted ? .green : .secondary)
            Spacer()
            if let action = SetupPermissionActions.button(
                permission: permission, granted: granted, asked: asked.contains(permission),
                microphone: microphoneAccess, canPromptMicrophone: false
            ) {
                Button(SetupPermissionActions.title(for: action)) {
                    perform(action, permission: permission)
                }
                .accessibilityHint(SetupPermissionActions.hint(for: action, permission: permission))
            }
        }
    }

    private func perform(_ action: SetupPermissionButton, permission: CanopyPermission) {
        switch action {
        case .ask, .allowMicrophone:
            Task { @MainActor in
                await ask(permission)
                asked.insert(permission)
                model.refreshPermissions()
            }
        case .recheck:
            model.refreshPermissions()
        case .openSettings:
            openSettings(permission.systemSettingsURL)
        }
    }

    private func icon(_ permission: CanopyPermission) -> String {
        switch permission {
        case .accessibility: "hand.tap.fill"
        case .screenRecording: "rectangle.dashed.badge.record"
        case .microphone: "mic.fill"
        case .camera: "camera.fill"
        case .inputMonitoring: "keyboard"
        }
    }

    private func why(_ permission: CanopyPermission) -> String {
        switch permission {
        case .accessibility:
            "Reads buttons and window structure. It does not move the pointer."
        case .screenRecording:
            "Sees an approved window after screen images are opted in."
        case .microphone:
            "Hears you only after the Voice page opts in. Replies stay written."
        case .camera:
            "Optional camera for a task you consent to."
        case .inputMonitoring:
            "Watches for the Stop keys when Drive is on."
        }
    }
}
