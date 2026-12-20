import Testing
@testable import Canopy

struct AssistantShortcutTests {
    @Test func inputSourceBindingsReserveOnlyTheEnabledCombination() {
        let preferences: [String: Any] = [
            "60": ["enabled": true, "value": ["parameters": [32, 49, 262144]]],
            "61": ["enabled": false, "value": ["parameters": [32, 49, 786432]]]
        ]
        #expect(AssistantShortcut.controlSpace.conflicts(with: preferences))
        #expect(!AssistantShortcut.controlOptionSpace.conflicts(with: preferences))
        #expect(!AssistantShortcut.controlShiftSpace.conflicts(with: preferences))
    }

    @Test func respectsSystemDefaultsAndExplicitDisable() {
        #expect(AssistantShortcut.controlSpace.conflicts(with: [:], multipleInputSources: true))
        #expect(AssistantShortcut.controlOptionSpace.conflicts(with: [:], multipleInputSources: true))
        #expect(!AssistantShortcut.controlSpace.conflicts(with: ["60": ["enabled": false]], multipleInputSources: true))
        #expect(!AssistantShortcut.controlSpace.conflicts(with: [:], multipleInputSources: false))
    }

    @Test func fallbackOrderPreservesPreferenceAndOffNeverRegisters() {
        #expect(AssistantShortcut.controlSpace.candidates == [.controlSpace, .controlOptionSpace, .controlShiftSpace])
        #expect(AssistantShortcut.controlShiftSpace.candidates.first == .controlShiftSpace)
        #expect(AssistantShortcut.disabled.candidates.isEmpty)
    }
}
