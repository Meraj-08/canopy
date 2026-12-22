import Foundation
import Testing
@testable import CanopyBrainClient

@Suite struct PermissionRequestTests {
    private func macOS(_ major: Int, _ minor: Int) -> OperatingSystemVersion {
        .init(majorVersion: major, minorVersion: minor, patchVersion: 0)
    }

    private func snapshot(accessibility: Bool) -> PermissionSnapshot {
        PermissionSnapshot(screenRecording: false, accessibility: accessibility, microphone: false, inputMonitoring: false)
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

    @Test func aGrantFromAnOlderSignatureIsNoticed() throws {
        let suite = "canopy.grants.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = PermissionGrantHistory(defaults: defaults, signature: "old")
        let new = PermissionGrantHistory(defaults: defaults, signature: "new")
        let off = snapshot(accessibility: false), on = snapshot(accessibility: true)

        #expect(!new.belongsToOlderBuild(.accessibility, in: off)) // never granted
        old.record(on)
        #expect(!old.belongsToOlderBuild(.accessibility, in: off)) // same build, switched off by the user
        #expect(new.belongsToOlderBuild(.accessibility, in: off))
        #expect(!new.belongsToOlderBuild(.inputMonitoring, in: off))
        #expect(!new.belongsToOlderBuild(.accessibility, in: on))
        new.record(off)
        #expect(new.belongsToOlderBuild(.accessibility, in: off))
        new.record(on)
        #expect(!new.belongsToOlderBuild(.accessibility, in: off))
        #expect(!PermissionGrantHistory(defaults: defaults, signature: nil).belongsToOlderBuild(.accessibility, in: off))
    }

    @Test func readingStatusNeverPromptsAndAgreesWithItself() {
        #expect(PermissionManager.signatureRequirement() != nil)
        let now = PermissionManager.currentSnapshot()
        #expect(now.accessibility == (PermissionManager.accessibilityReach != .none))
        #expect(!now.accessibilityChosenAppsOnly || now.accessibility)
    }
}
