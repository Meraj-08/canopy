import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient

struct Sprint3ClientTests {
    @Test func inMemorySecretStoreAndMasking() throws {
        let store = InMemorySecretStore()
        try store.setSecret("sk-proj-1234567890abcdef", for: "OPENAI_API_KEY")
        #expect(try store.getSecret(for: "OPENAI_API_KEY") == "sk-proj-1234567890abcdef")
        #expect(store.configuredAccounts(["OPENAI_API_KEY", "GEMINI_API_KEY"]) == ["OPENAI_API_KEY"])
        #expect(KeychainStore.maskedPreview("sk-proj-1234567890abcdef") == "sk-••••••cdef")
        try store.deleteSecret(for: "OPENAI_API_KEY")
        #expect(try store.getSecret(for: "OPENAI_API_KEY") == nil)
    }

    @Test func brainLaunchPlanEnforcesLoopbackAndValidPort() throws {
        let root = URL(fileURLWithPath: "/tmp/canopy-test")
        let plan = try BrainProcessManager.makeLaunchPlan(repoRoot: root, host: "127.0.0.1", port: 8765, providerChain: "fake:demo")
        #expect(plan.websocketURL.absoluteString == "ws://127.0.0.1:8765/v1/session")
        #expect(throws: BrainProcessError.nonLoopbackHost("0.0.0.0")) {
            _ = try BrainProcessManager.makeLaunchPlan(repoRoot: root, host: "0.0.0.0", port: 8765)
        }
        #expect(throws: BrainProcessError.invalidPort(80)) {
            _ = try BrainProcessManager.makeLaunchPlan(repoRoot: root, host: "127.0.0.1", port: 80)
        }
    }

    @Test func permissionSnapshotCoreReadinessAndURLs() {
        let ready = PermissionSnapshot(screenRecording: true, accessibility: true, microphone: false, inputMonitoring: false)
        #expect(ready.coreReady)
        #expect(ready.missingRequired.isEmpty)
        for perm in CanopyPermission.allCases {
            #expect(perm.systemSettingsURL.scheme == "x-apple.systempreferences")
        }
    }

    @Test(arguments: CanopyPermission.allCases)
    func permissionSnapshotReportsEachGrantIndependently(_ granted: CanopyPermission) {
        let snapshot = PermissionSnapshot(
            screenRecording: granted == .screenRecording,
            accessibility: granted == .accessibility,
            microphone: granted == .microphone,
            inputMonitoring: granted == .inputMonitoring,
            camera: granted == .camera
        )
        let required: [CanopyPermission] = [.screenRecording, .accessibility]
        #expect(CanopyPermission.allCases.filter(snapshot.isGranted) == [granted])
        #expect(snapshot.mediaAuthorization.cameraAuthorized == (granted == .camera))
        #expect(!snapshot.coreReady)
        #expect(snapshot.missingRequired == required.filter { $0 != granted })
    }

    @Test func capturePrivacyFilterBlocksPasswordManagersAndEnforcesTargetApp() {
        var filter = CapturePrivacyFilter(targetAppBundleID: nil)
        #expect(!filter.allowsWindow(bundleID: "com.1password.1password"))
        #expect(!filter.allowsWindow(bundleID: "com.apple.Passwords"))
        #expect(filter.allowsWindow(bundleID: "com.apple.Safari"))

        filter.targetAppBundleID = "com.apple.Notes"
        #expect(filter.allowsWindow(bundleID: "com.apple.Notes"))
        #expect(!filter.allowsWindow(bundleID: "com.apple.Safari"))
    }

    @Test func macKeyMapperAndHeldInputEmergencyRelease() {
        let cmdK = MacKeyMapper.parseChord("cmd+shift+k")
        #expect(cmdK?.keyCode == 40)
        #expect(cmdK?.flags.contains(.maskCommand) == true)
        #expect(cmdK?.flags.contains(.maskShift) == true)
        #expect(MacKeyMapper.parseChord("invalid+xyz") == nil)

        var tracker = HeldInputTracker()
        tracker.keyDown(55)
        tracker.keyDown(56)
        tracker.mouseDown("left")
        let drained = tracker.drainAll()
        #expect(drained.keys == [55, 56])
        #expect(drained.buttons == ["left"])
        #expect(tracker.heldKeyCodes.isEmpty)
        #expect(tracker.heldMouseButtons.isEmpty)
    }
}
