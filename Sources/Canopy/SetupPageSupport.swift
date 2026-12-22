import CanopyBrainClient
import Foundation
import SwiftUI

// Row decisions follow Freefall's onboarding flow (MIT). Canopy keeps its own
// permissions, voice choices, and practice actions. Astra carries the license notice.

enum SetupPermissionFocus: Equatable, Sendable {
    case done, current, waiting

    /// Allowed rows fold away. The first missing row is the current action.
    static func rows(_ granted: [Bool]) -> [SetupPermissionFocus] {
        let first = granted.firstIndex(of: false)
        return granted.indices.map { index in
            granted[index] ? .done : (index == first ? .current : .waiting)
        }
    }
}

enum SetupMicrophoneAccess: Equatable, Sendable {
    case authorized, denied, restricted, notDetermined
}

enum SetupPermissionButton: Equatable, Sendable {
    /// macOS shows its own dialog and lists Canopy, so the user never has to add it by hand.
    case ask
    case allowMicrophone
    case recheck
    case openSettings
}

enum SetupPermissionActions {
    /// Only what the chosen features use. Guide, Background, Drive and Watch all need Accessibility.
    static func needed(_ inputs: InputModalityPreferences) -> [CanopyPermission] {
        var needed: [CanopyPermission] = [.accessibility]
        if inputs.inputAuthorityOptIn { needed.append(.inputMonitoring) }
        if inputs.screenImagesOptIn { needed.append(.screenRecording) }
        if inputs.microphoneOptIn { needed.append(.microphone) }
        if inputs.cameraOptIn { needed.append(.camera) }
        return needed
    }

    static func allowedCount(_ needed: [CanopyPermission], _ permissions: PermissionSnapshot) -> Int {
        needed.filter { permissions.isGranted($0) }.count
    }

    /// What to do in System Settings once macOS has been asked.
    static func nextStep(_ permission: CanopyPermission) -> String {
        let step = "In Privacy & Security > \(permission.settingsName), switch on Canopy. This page updates by itself."
        return permission.mayNeedReopen
            ? step + " If it still says Not allowed, quit and reopen Canopy." : step
    }

    static func olderBuildNote(_ permission: CanopyPermission) -> String {
        "macOS still lists an older Canopy build. In \(permission.settingsName), remove that Canopy entry, then press Ask again."
    }

    static func button(
        permission: CanopyPermission,
        granted: Bool,
        asked: Bool = false,
        microphone: SetupMicrophoneAccess,
        canPromptMicrophone: Bool
    ) -> SetupPermissionButton? {
        guard !granted else { return nil }
        guard permission == .microphone else { return asked ? .openSettings : .ask }
        switch microphone {
        case .notDetermined: return canPromptMicrophone ? .allowMicrophone : .openSettings
        case .authorized: return .recheck
        case .denied, .restricted: return .openSettings
        }
    }

    static func microphoneNote(granted: Bool, access: SetupMicrophoneAccess) -> String? {
        guard !granted else { return nil }
        switch access {
        case .denied:
            return "Turn on Canopy in Privacy & Security > Microphone."
        case .restricted:
            return "This Mac restricts microphone access. Typed input still works."
        case .authorized:
            return "The system already allows the microphone. Recheck to refresh this row."
        case .notDetermined:
            return nil
        }
    }

    static func title(for button: SetupPermissionButton) -> String {
        switch button {
        case .ask, .allowMicrophone: "Allow"
        case .recheck: "Recheck"
        case .openSettings: "Open Settings"
        }
    }

    static func hint(for button: SetupPermissionButton, permission: CanopyPermission) -> String {
        switch button {
        case .ask:
            "macOS asks, and lists Canopy under \(permission.settingsName). Only you can switch it on."
        case .allowMicrophone:
            "macOS asks once. Canopy does not turn microphone input on from this button."
        case .recheck:
            "Reads the current permission again. Does not prompt or send anything."
        case .openSettings:
            "Opens Privacy & Security for \(permission.settingsName). Turn on Canopy there, then return."
        }
    }
}

enum SetupVoiceLanguages {
    static let catalog: [(name: String, identifier: String)] = [
        ("English (India)", "en-IN"),
        ("English (US)", "en-US"),
        ("हिन्दी", "hi-IN"),
    ]

    static func normalized(_ identifier: String) -> String {
        identifier.replacingOccurrences(of: "_", with: "-")
    }

    static func listed(_ identifier: String, in supported: some Sequence<String>) -> Bool {
        let wanted = normalized(identifier)
        return supported.contains { normalized($0) == wanted }
    }
}

enum SetupVoiceChoice {
    @MainActor
    static func useTextOnly(_ model: FirstRunSetupModel) {
        var preferences = model.inputPreferences
        preferences.typedInputEnabled = true
        preferences.microphoneOptIn = false
        model.inputPreferences = preferences
    }

    @MainActor
    static func optInToMicrophone(_ model: FirstRunSetupModel) {
        var preferences = model.inputPreferences
        preferences.typedInputEnabled = true
        preferences.microphoneOptIn = true
        model.inputPreferences = preferences
    }

    static func hindiNote(appleListed: Bool, whisperTool: Bool, whisperModel: Bool) -> String {
        if appleListed {
            return "Apple Speech lists Hindi on this Mac. Input stays off until you opt in."
        }
        if whisperTool && whisperModel {
            return "Apple Speech does not list Hindi. whisper-cli and ggml-base.bin are present. This page does not start them."
        }
        if whisperTool {
            return "Apple Speech does not list Hindi. whisper-cli is installed, and no bundled ggml-base.bin was found. Nothing is downloaded automatically."
        }
        return "Apple Speech does not list Hindi (hi-IN) on this Mac. Typed Hindi still works. Nothing is downloaded automatically."
    }
}

enum SetupLocalSpeechFiles {
    static var whisperToolInstalled: Bool {
        BrainProcessManager.whisperHelper() != nil
    }

    static var bundledWhisperModelPresent: Bool {
        Bundle.main.url(forResource: "ggml-base", withExtension: "bin") != nil
    }
}

enum SetupPracticeFeedback {
    static func lines(_ state: DisposablePracticeState, driveOptIn: Bool) -> [String] {
        var lines = [state.connectionKind.badgeLabel]
        if state.practicedGuide {
            lines.append("Guide highlighted \(state.targetName). Guide did not change the note.")
        }
        if state.driveGrantedSeparately {
            let authority = state.liveAuthorityActive
                ? "Live authority is active."
                : "Live authority is inactive."
            let optIn = driveOptIn ? "on" : "off"
            lines.append("Practice control was allowed for this note. \(authority) Drive opt-in is \(optIn) and is a separate setting.")
        }
        if state.triggeredStopInterrupt {
            lines.append(state.liveAuthorityActive
                ? "Stop ran, and live authority is still active."
                : "Stop ran. Execution authority is revoked.")
        }
        if state.appliedChange {
            let updated = state.currentContent == state.proposedContent
            lines.append(updated
                ? "The practice note shows the updated text."
                : "An edit was applied. The practice note is not showing the updated text.")
        }
        if state.triedSupportedUndo {
            lines.append(state.currentContent == state.initialContent
                ? "Undo restored the original practice note."
                : "Undo ran, and the practice note is not back to the original text.")
        }
        if state.verifiedChange {
            lines.append("Verification compared the practice note. This is not an approval to act in other apps.")
        }
        return lines
    }

    static func mentionsApproval(_ lines: [String]) -> Bool {
        lines.contains { $0.localizedCaseInsensitiveContains("approved") }
    }
}

@MainActor
struct SetupRowCard<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    var emphasized = false
    var granted = false
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.white.opacity(scheme == .dark ? 0.055 : 0.94))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(granted ? Color.green : Color.canopySetupBlue(scheme).opacity(emphasized ? 0.7 : 0.19),
                            lineWidth: granted || emphasized ? 1.5 : 1)
            )
    }
}
