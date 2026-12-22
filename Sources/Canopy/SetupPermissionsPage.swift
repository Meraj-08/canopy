import AppKit
import AVFoundation
import CanopyBrainClient
import SwiftUI

/// Concise permission rows. Allowed ones fold to a line. The first missing
/// row carries the button. Nothing is requested until that button is pressed.
/// While the page is open it only rereads status.
@MainActor
public struct SetupPermissionsPage: View {
    @ObservedObject public var model: FirstRunSetupModel
    @SetupState private var asked: Set<CanopyPermission> = []
    private let openSettings: (URL) -> Void
    private let microphoneAccessOverride: SetupMicrophoneAccess?
    private let ask: (CanopyPermission) async -> Void
    private let history: PermissionGrantHistory

    public init(model: FirstRunSetupModel) {
        self.init(
            model: model,
            openSettings: { url in
                _ = NSWorkspace.shared.open(url)
            },
            microphoneAccess: nil,
            ask: { await PermissionManager.ask(for: $0) },
            history: PermissionGrantHistory()
        )
    }

    init(
        model: FirstRunSetupModel,
        openSettings: @escaping (URL) -> Void,
        microphoneAccess: SetupMicrophoneAccess?,
        ask: @escaping (CanopyPermission) async -> Void,
        history: PermissionGrantHistory
    ) {
        self.model = model
        self.openSettings = openSettings
        self.microphoneAccessOverride = microphoneAccess
        self.ask = ask
        self.history = history
    }

    public var body: some View {
        let needed = SetupPermissionActions.needed(model.inputPreferences)
        let grants = needed.map { model.permissions.isGranted($0) }
        let focus = SetupPermissionFocus.rows(grants)
        let access = microphoneAccess
        let count = "\(SetupPermissionActions.allowedCount(needed, model.permissions)) of \(needed.count)"
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(count) allowed")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("\(count) needed permissions allowed")
                Spacer()
                Button("Recheck") { model.refreshPermissions() }
                    .accessibilityHint("Refreshes permission status without requesting access.")
            }

            ForEach(Array(needed.enumerated()), id: \.element.id) { index, permission in
                if focus[index] == .done {
                    foldedRow(permission)
                } else {
                    openRow(permission, access: access, isCurrent: focus[index] == .current)
                }
            }

            Text(limitNote(granted: grants.allSatisfy { $0 }))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            DisclosureGroup {
                advancedSettings
            } label: {
                Text("Optional features and their permissions")
                    .font(.callout.weight(.semibold))
            }
            .accessibilityHint("Shows Drive, screen images, microphone and camera. Opening it changes nothing.")
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshPermissions()
        }
        .onChange(of: model.permissions, initial: true) { _, now in history.record(now) }
        .task {
            // The switch is flipped in System Settings, while Canopy is in the background.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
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
            return "Everything your chosen features need is allowed."
        }
        return "Canopy asks for one permission at a time, and only when you press Allow. Canopy is the only app that needs them."
    }

    private func foldedRow(_ permission: CanopyPermission) -> some View {
        SetupRowCard(granted: true) {
            HStack(spacing: 10) {
                Image(systemName: icon(permission))
                    .frame(width: 22)
                    .accessibilityHidden(true)
                Text(permission.settingsName)
                    .font(.body.weight(.semibold))
                Spacer()
                Text(limitedToChosenApps(permission) ? "Only apps you chose" : "Allowed")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.green)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(permission.settingsName): \(limitedToChosenApps(permission) ? "allowed only for apps you chose" : "allowed")")
    }

    private func limitedToChosenApps(_ permission: CanopyPermission) -> Bool {
        permission == .accessibility && model.permissions.accessibilityChosenAppsOnly
    }

    private func openRow(_ permission: CanopyPermission, access: SetupMicrophoneAccess, isCurrent: Bool) -> some View {
        let action = SetupPermissionActions.button(
            permission: permission,
            granted: false,
            asked: asked.contains(permission),
            microphone: access,
            canPromptMicrophone: Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil
        )
        return SetupRowCard(emphasized: isCurrent) {
            HStack(alignment: .center, spacing: 9) {
                Image(systemName: icon(permission))
                    .font(.body.weight(.semibold))
                    .frame(width: 32, height: 32)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(permission.settingsName)
                        .font(.body.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(why(permission))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if permission == .microphone, let note = SetupPermissionActions.microphoneNote(granted: false, access: access) {
                        Text(note)
                            .font(.callout.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if history.belongsToOlderBuild(permission, in: model.permissions) {
                        Text(SetupPermissionActions.olderBuildNote(permission))
                            .font(.callout.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                    } else if asked.contains(permission) {
                        Text(SetupPermissionActions.nextStep(permission))
                            .font(.callout.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if asked.contains(permission) {
                        Button("Ask again") { perform(.ask, permission: permission) }
                            .buttonStyle(.link)
                            .accessibilityHint(SetupPermissionActions.hint(for: .ask, permission: permission))
                    }
                }
                Spacer(minLength: 0)
                Text(isCurrent ? "Not allowed" : "Next")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("\(permission.settingsName): not allowed yet")
                if isCurrent, let action {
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
            Text("Turning one on adds the permission it needs to the list above. A toggle does not prompt macOS or move the pointer.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            optInToggle("Screen images", detail: "Approved windows only. Password managers stay excluded.", key: \.screenImagesOptIn)
            optInToggle("Camera", detail: "Participant-consented tasks only.", key: \.cameraOptIn)
            optInToggle("Drive input authority", detail: "Saved preference for real pointer and keyboard control. Practice does not change this switch.", key: \.inputAuthorityOptIn)
            if !model.inputPreferences.microphoneOptIn { microphoneRow }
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

    /// Voice is chosen on the next page, so this row never blocks setup.
    private var microphoneRow: some View {
        let granted = model.permissions.microphone
        let action = SetupPermissionActions.button(
            permission: .microphone, granted: granted, microphone: microphoneAccess,
            canPromptMicrophone: Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil
        )
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Microphone").font(.callout.weight(.semibold))
                Text("Only for voice, which you choose on the next page.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if granted {
                Text("Allowed").font(.caption.weight(.semibold)).foregroundStyle(.green)
            } else if let action {
                Button(SetupPermissionActions.title(for: action)) { perform(action, permission: .microphone) }
                    .accessibilityHint(SetupPermissionActions.hint(for: action, permission: .microphone))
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
            "Lets Pip read and use controls in the app in front. Guide, Background, Drive and Watch need it. macOS will warn that this is broad access. You can limit it to chosen apps there."
        case .screenRecording:
            "Lets Pip see a window you share. Only for screen images."
        case .microphone:
            "Hears you only after the Voice page opts in. Replies stay written."
        case .camera:
            "Optional camera for a task you consent to."
        case .inputMonitoring:
            "Lets Drive stop when you take over the mouse or press Esc twice. Only for Drive."
        }
    }
}
