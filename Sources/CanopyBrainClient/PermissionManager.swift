import AVFoundation
import ApplicationServices
import CoreGraphics
import Foundation

public enum CanopyPermission: String, CaseIterable, Identifiable, Sendable {
    case screenRecording = "Screen Recording"
    case accessibility = "Accessibility"
    case microphone = "Microphone"
    case inputMonitoring = "Input Monitoring"

    public var id: String { rawValue }

    public var isRequiredForCore: Bool {
        switch self {
        case .screenRecording, .accessibility: true
        case .microphone, .inputMonitoring: false
        }
    }

    public var rationale: String {
        switch self {
        case .screenRecording:
            "Streams change-gated frames to your chosen model. Password managers are excluded."
        case .accessibility:
            "Reads UI controls and clicks/types inside apps in Background mode without moving your pointer."
        case .microphone:
            "Push-to-talk (⌃Space) and Live voice sessions. Closed whenever you aren't talking."
        case .inputMonitoring:
            "Optional fallback for global Esc×2 kill-switch and human-input takeover detection."
        }
    }

    public var systemSettingsURL: URL {
        let anchor: String
        switch self {
        case .screenRecording: anchor = "Privacy_ScreenCapture"
        case .accessibility: anchor = "Privacy_Accessibility"
        case .microphone: anchor = "Privacy_Microphone"
        case .inputMonitoring: anchor = "Privacy_ListenEvent"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
    }
}

public struct PermissionSnapshot: Sendable, Equatable {
    public let screenRecording: Bool
    public let accessibility: Bool
    public let microphone: Bool
    public let inputMonitoring: Bool

    public init(screenRecording: Bool, accessibility: Bool, microphone: Bool, inputMonitoring: Bool) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.microphone = microphone
        self.inputMonitoring = inputMonitoring
    }

    public func isGranted(_ permission: CanopyPermission) -> Bool {
        switch permission {
        case .screenRecording: screenRecording
        case .accessibility: accessibility
        case .microphone: microphone
        case .inputMonitoring: inputMonitoring
        }
    }

    public var coreReady: Bool {
        screenRecording && accessibility
    }

    public var missingRequired: [CanopyPermission] {
        CanopyPermission.allCases.filter { $0.isRequiredForCore && !isGranted($0) }
    }
}

public enum PermissionManager {
    public static func currentSnapshot() -> PermissionSnapshot {
        let screen = CGPreflightScreenCaptureAccess()
        let ax = AXIsProcessTrusted()
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let listen = CGPreflightListenEventAccess()
        return PermissionSnapshot(
            screenRecording: screen,
            accessibility: ax,
            microphone: mic,
            inputMonitoring: listen
        )
    }
}
