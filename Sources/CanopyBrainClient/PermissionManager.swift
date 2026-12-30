import AVFoundation
import ApplicationServices
import CoreGraphics
import Foundation

public enum CanopyPermission: String, CaseIterable, Identifiable, Sendable {
    case screenRecording = "Screen Recording"
    case accessibility = "Accessibility"
    case microphone = "Microphone"
    case camera = "Camera"
    case inputMonitoring = "Input Monitoring"

    public var id: String { rawValue }

    public var isRequiredForCore: Bool {
        switch self {
        case .screenRecording, .accessibility: true
        case .microphone, .camera, .inputMonitoring: false
        }
    }

    public var rationale: String {
        switch self {
        case .screenRecording:
            "Captures only the approved window when screen images are opted in. Password managers are excluded."
        case .accessibility:
            "AX read access: reads UI controls and window structure. This does not move the pointer."
        case .microphone:
            "Audio input only (push-to-talk or live voice). Opted in independently of screen images and camera."
        case .camera:
            "Optional camera input for participant-consented tasks. Opted in independently of microphone and screen images."
        case .inputMonitoring:
            "Lets Pip notice when you take over, and stop when you press Esc twice."
        }
    }

    public var systemSettingsURL: URL {
        let anchor: String
        switch self {
        case .screenRecording: anchor = "Privacy_ScreenCapture"
        case .accessibility: anchor = "Privacy_Accessibility"
        case .microphone: anchor = "Privacy_Microphone"
        case .camera: anchor = "Privacy_Camera"
        case .inputMonitoring: anchor = "Privacy_ListenEvent"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
    }
}

public struct MediaAuthorization: Codable, Sendable, Equatable {
    public var accessibility: Bool
    public var screenCapture: Bool
    public var microphone: Bool
    public var camera: Bool

    public init(accessibility: Bool, screenCapture: Bool = false, microphone: Bool = false, camera: Bool = false) {
        self.accessibility = accessibility
        self.screenCapture = screenCapture
        self.microphone = microphone
        self.camera = camera
    }

    public var axOnlyAuthorized: Bool { accessibility }
    public var visualAuthorized: Bool { accessibility && screenCapture }
    public var microphoneAuthorized: Bool { microphone }
    public var cameraAuthorized: Bool { camera }

    public func authorizes(mediaRequirement: MediaRequirement, requiresMicrophone: Bool = false) -> Bool {
        if requiresMicrophone && !microphone {
            return false
        }
        switch mediaRequirement {
        case .axSufficient:
            return accessibility
        case .imageRequired:
            return accessibility && screenCapture
        case .unavailable:
            return false
        }
    }
}

public struct PermissionSnapshot: Sendable, Equatable {
    public let screenRecording: Bool
    public let accessibility: Bool
    /// Allowed, but only for the apps the user picked in System Settings (macOS 27.3 and later).
    public let accessibilityChosenAppsOnly: Bool
    public let microphone: Bool
    public let camera: Bool
    public let inputMonitoring: Bool
    public let microphoneDenied: Bool

    public init(
        screenRecording: Bool,
        accessibility: Bool,
        microphone: Bool,
        inputMonitoring: Bool,
        camera: Bool = false,
        accessibilityChosenAppsOnly: Bool = false,
        microphoneDenied: Bool = false
    ) {
        self.accessibilityChosenAppsOnly = accessibilityChosenAppsOnly
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.microphone = microphone
        self.camera = camera
        self.inputMonitoring = inputMonitoring
        self.microphoneDenied = microphoneDenied
    }

    public func isGranted(_ permission: CanopyPermission) -> Bool {
        switch permission {
        case .screenRecording: screenRecording
        case .accessibility: accessibility
        case .microphone: microphone
        case .camera: camera
        case .inputMonitoring: inputMonitoring
        }
    }

    public var coreReady: Bool {
        screenRecording && accessibility
    }

    /// Authorized AX-only turns require neither screen recording nor microphone access.
    public var axOnlyReady: Bool {
        accessibility
    }

    public var visualReady: Bool {
        accessibility && screenRecording
    }

    public var voiceReady: Bool {
        microphone
    }

    public var mediaAuthorization: MediaAuthorization {
        MediaAuthorization(
            accessibility: accessibility,
            screenCapture: screenRecording,
            microphone: microphone,
            camera: camera
        )
    }

    public var missingRequired: [CanopyPermission] {
        CanopyPermission.allCases.filter { $0.isRequiredForCore && !isGranted($0) }
    }
}

public enum PermissionManager {
    public static func currentSnapshot() -> PermissionSnapshot {
        let screen = CGPreflightScreenCaptureAccess()
        let reach = accessibilityReach
        let mic = AVCaptureDevice.authorizationStatus(for: .audio)
        let cam = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        let listen = CGPreflightListenEventAccess()
        return PermissionSnapshot(
            screenRecording: screen,
            accessibility: reach != .none,
            microphone: mic == .authorized,
            inputMonitoring: listen,
            camera: cam,
            accessibilityChosenAppsOnly: reach == .chosenApps,
            microphoneDenied: mic == .denied || mic == .restricted
        )
    }
}
