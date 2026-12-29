import CanopyBrainClient
import CanopyCore
import SwiftUI

/// Step 3. macOS alone decides. The page names come from `CanopyPermission`,
/// which knows how each macOS version calls them.
struct OnboardingPermissionPage: View {
    let permissions: OnboardingPermissions
    let send: (OnboardingAction) -> Void

    var body: some View {
        OnboardingPage(look: look, title: OnboardingStep.permissions.title,
                       text: "macOS controls access to your apps. Sharing a window with a provider is a separate choice in Settings.") {
            let nextPermission = permissions.all.allSatisfy { $0.1 == .missing || $0.1 == .allowed }
                ? permissions.all.first { $0.1 == .missing }?.0 : nil
            CardSection {
                OnboardingPermissionRow(permission: .screenRecording, state: permissions.screenRecording,
                                        why: "See the window you choose", symbol: "macwindow",
                                        prominent: nextPermission == .screenRecording, send: send)
                RowDivider(inset: 60)
                OnboardingPermissionRow(permission: .accessibility, state: permissions.accessibility,
                                        why: "Find controls, click and type when you ask", symbol: "accessibility",
                                        prominent: nextPermission == .accessibility, send: send)
                RowDivider(inset: 60)
                OnboardingPermissionRow(permission: .microphone, state: permissions.microphone,
                                        why: "Optional. Speak when you choose, or type with the mic off.",
                                        symbol: "mic", send: send)
            }
            if permissions.all.contains(where: { $0.1 == .needsReopen }) { OnboardingReopenCard(send: send) }
            ForEach(permissions.all, id: \.0) { permission, state in
                OnboardingPermissionHelp(permission: permission, state: state, send: send)
            }
            Text("Input Monitoring lets Canopy detect when you take over and press Esc twice during pointer tasks. You can allow it in Settings → Permissions when pointer control is on.")
                .font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Recheck access") { send(.recheckAccess) }.buttonStyle(.canopySecondary)
            if !permissions.accessibility.isAllowed {
                Text("Guide, Act and Watch need Accessibility. You can allow it later.")
                    .font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }
        }
        .announces(permissions.all.map { "\($0.0.rawValue): \($0.1.words)" }.joined(separator: ". "))
    }

    private var look: MascotExpression {
        let states = permissions.all.map(\.1)
        if states.allSatisfy({ $0 == .allowed }) { return .done }
        return states.contains(.waiting) || states.contains(.needsReopen) ? .waitingApproval : .idle
    }
}

extension OnboardingPermission {
    var words: String {
        switch self {
        case .missing, .olderCopy, .denied: "Not allowed"
        case .revoked: "Access lost"
        case .waiting: "Check access"
        case .allowed: "Allowed"
        case .chosenAppsOnly: "Only some apps"
        case .needsReopen: "Reopen needed"
        }
    }

    fileprivate var tone: Tone {
        switch self {
        case .missing: .neutral
        case .waiting: .accent
        case .allowed: .success
        case .chosenAppsOnly, .needsReopen, .olderCopy, .denied, .revoked: .caution
        }
    }
}

struct OnboardingPermissionRow: View {
    let permission: CanopyPermission
    let state: OnboardingPermission
    let why: String
    let symbol: String
    var prominent = false
    let send: (OnboardingAction) -> Void

    var body: some View {
        SettingRow(permission.rawValue, detail: why, symbol: symbol) {
            HStack(spacing: Theme.Space.s) {
                if state != .missing { Tag(state.words, tone: state.tone) }
                if state == .missing || state == .olderCopy {
                    Button("Allow") { send(.allow(permission)) }
                        .buttonStyle(CanopyButtonStyle(kind: prominent ? .primary : .secondary))
                        .accessibilityLabel("Allow \(permission.rawValue)")
                }
            }
            .fixedSize()
        }
        .accessibilityElement(children: .contain)
    }
}

/// The exact next step for a permission that is not simply on or off.
struct OnboardingPermissionHelp: View {
    let permission: CanopyPermission
    let state: OnboardingPermission
    let send: (OnboardingAction) -> Void

    var body: some View {
        switch state {
        case .waiting:
            card("Check access in System Settings", permission.allowStep, .accent)
        case .denied, .revoked:
            card("Review " + permission.rawValue, permission.allowStep, .caution)
        case .chosenAppsOnly:
            card("Allowed for some apps", "Canopy can only use the apps you picked. Allow all apps, or add more in System Settings.", .caution)
        case .olderCopy:
            card("macOS needs you to allow Canopy again", "In Privacy & Security > \(permission.settingsName), remove the old Canopy entry. Then press Allow here.", .caution)
        case .missing, .allowed, .needsReopen:
            EmptyView()
        }
    }

    private func card(_ title: String, _ text: String, _ tone: Tone) -> some View {
        MessageCard(title, message: text, tone: tone) {
            Button("Open System Settings") { send(.openSystemSettings(permission)) }.buttonStyle(.canopyPrimary)
                .accessibilityLabel("Open System Settings for \(permission.rawValue)")
        }
    }
}

struct OnboardingReopenCard: View {
    let send: (OnboardingAction) -> Void

    var body: some View {
        MessageCard("Almost there", message: "macOS needs Canopy to reopen before this takes effect. We’ll come back to this step.",
                    tone: .caution, symbol: "arrow.clockwise") {
            Button("Reopen Canopy") { send(.reopenCanopy) }.buttonStyle(.canopyPrimary)
        }
    }
}
