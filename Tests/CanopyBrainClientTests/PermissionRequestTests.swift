import Foundation
import Testing
@testable import CanopyBrainClient

@Suite struct PermissionRequestTests {
    private func macOS(_ major: Int, _ minor: Int) -> OperatingSystemVersion {
        .init(majorVersion: major, minorVersion: minor, patchVersion: 0)
    }

    @Test func pageNamesFollowTheMacOSVersion() {
        let accessibility = CanopyPermission.accessibility
        #expect(accessibility.settingsName(on: macOS(27, 3)) == "System & App Protection Override")
        #expect(accessibility.settingsName(on: macOS(28, 0)) == "System & App Protection Override")
        #expect(accessibility.settingsName(on: macOS(27, 2)) == "Accessibility")
        #expect(accessibility.settingsName(on: macOS(14, 5)) == "Accessibility")
        #expect(CanopyPermission.screenRecording.settingsName(on: macOS(14, 5)) == "Screen Recording")
        #expect(CanopyPermission.screenRecording.settingsName(on: macOS(15, 0)) == "Screen & System Audio Recording")
        #expect(CanopyPermission.inputMonitoring.settingsName(on: macOS(27, 3)) == "Input Monitoring")
        // The 27.3 page has a + menu and no switches.
        #expect(accessibility.allowStep(on: macOS(27, 3)).contains("Recently Requested"))
        #expect(accessibility.allowStep(on: macOS(26, 0)) == "In Privacy & Security > Accessibility, switch on Canopy.")
        #expect(CanopyPermission.inputMonitoring.allowStep(on: macOS(27, 3)).contains("switch on Canopy"))
    }
}
