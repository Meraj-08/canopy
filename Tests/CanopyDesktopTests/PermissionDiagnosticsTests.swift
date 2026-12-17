import AVFoundation
import Testing
@testable import CanopyDesktop

struct PermissionDiagnosticsTests {
    @Test(arguments: [false, true], [false, true])
    func desktopGrantsAreIndependent(accessibility: Bool, screenRecording: Bool) {
        let state = PermissionDiagnostics(accessibilityGranted: accessibility, screenRecordingGranted: screenRecording,
                                          microphoneAuthorization: .authorized, microphoneUsageConfigured: true)
        #expect(state[.accessibility] == (accessibility ? .allowed : .notAllowed))
        #expect(state[.screenRecording] == (screenRecording ? .allowed : .notAllowed))
        #expect(state[.microphone] == .allowed)
    }

    @Test(arguments: [AVAuthorizationStatus.authorized, .notDetermined, .denied, .restricted])
    func microphonePreservesSystemState(_ authorization: AVAuthorizationStatus) {
        let state = PermissionDiagnostics(accessibilityGranted: false, screenRecordingGranted: false,
                                          microphoneAuthorization: authorization, microphoneUsageConfigured: true)
        let expected: PermissionDiagnostics.Status = switch authorization {
        case .authorized: .allowed
        case .notDetermined: .notRequested
        case .denied: .denied
        case .restricted: .restricted
        @unknown default: .unknown
        }
        #expect(state[.microphone] == expected)
    }

    @Test func missingUsageDescriptionIsNotReportedAsAUserDenial() {
        let state = PermissionDiagnostics(accessibilityGranted: true, screenRecordingGranted: true,
                                          microphoneAuthorization: .denied, microphoneUsageConfigured: false)
        #expect(state[.microphone] == .unavailable)
    }
}
