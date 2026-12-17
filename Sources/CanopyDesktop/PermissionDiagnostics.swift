import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation

/// A snapshot for display, never a grant or a replacement for checks at use time.
public struct PermissionDiagnostics: Equatable, Sendable {
    public enum Capability: String, CaseIterable, Identifiable, Sendable {
        case accessibility = "Accessibility"
        case screenRecording = "Screen Recording"
        case microphone = "Microphone"

        public var id: Self { self }
    }

    public enum Status: String, Sendable {
        case allowed = "Allowed"
        case notAllowed = "Not allowed"
        case notRequested = "Not requested"
        case denied = "Denied"
        case restricted = "Restricted"
        case unavailable = "Unavailable for this build"
        case unknown = "Unknown"
    }

    public let accessibility: Status
    public let screenRecording: Status
    public let microphone: Status

    init(accessibilityGranted: Bool, screenRecordingGranted: Bool,
         microphoneAuthorization: AVAuthorizationStatus, microphoneUsageConfigured: Bool) {
        accessibility = accessibilityGranted ? .allowed : .notAllowed
        screenRecording = screenRecordingGranted ? .allowed : .notAllowed
        if !microphoneUsageConfigured {
            microphone = .unavailable
        } else {
            switch microphoneAuthorization {
            case .authorized: microphone = .allowed
            case .notDetermined: microphone = .notRequested
            case .denied: microphone = .denied
            case .restricted: microphone = .restricted
            @unknown default: microphone = .unknown
            }
        }
    }

    public subscript(_ capability: Capability) -> Status {
        switch capability {
        case .accessibility: accessibility
        case .screenRecording: screenRecording
        case .microphone: microphone
        }
    }

    /// Observe only. These calls don't request access, open settings or start capture.
    public static func current() -> Self {
        let usage = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String
        let configured = !(usage ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return Self(accessibilityGranted: AXIsProcessTrusted(),
                    screenRecordingGranted: CGPreflightScreenCaptureAccess(),
                    microphoneAuthorization: configured ? AVCaptureDevice.authorizationStatus(for: .audio) : .notDetermined,
                    microphoneUsageConfigured: configured)
    }
}
