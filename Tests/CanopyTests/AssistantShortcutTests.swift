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

struct HoldToTalkTests {
    @MainActor @Test func activationPreservesPendingTranscriptionOnlyForSameBinding() {
        var pending = true
        AssistantShortcutController.refreshBinding(previous: .controlSpace, register: { .controlSpace },
                                                   revoke: { pending = false })
        #expect(pending)
        for replacement: AssistantShortcut? in [.controlShiftSpace, nil] {
            pending = true
            AssistantShortcutController.refreshBinding(previous: .controlSpace, register: { replacement },
                                                       revoke: { pending = false })
            #expect(!pending)
        }
    }

    @Test func watchdogRecoversMissingReleaseAfterTimeout() {
        let start = ContinuousClock.now
        var gesture = ShortcutGesture()
        _ = gesture.down(enabled: true, available: true, now: start)
        _ = gesture.begin(available: true)
        let stop = gesture.poll(chordDown: true, busy: false, now: start + .seconds(30))
        #expect(stop)
        #expect(gesture.phase == .consumed)
        let repeated = gesture.down(enabled: true, available: true)
        #expect(!repeated)
        let duplicateStop = gesture.poll(chordDown: true, busy: false, now: start + .seconds(31))
        #expect(!duplicateStop)
        #expect(gesture.phase == .consumed)
        _ = gesture.poll(chordDown: false, busy: false, now: start + .seconds(32))
        #expect(gesture.phase == .idle)
        let retry = gesture.down(enabled: true, available: true)
        #expect(retry)
        let began = gesture.begin(available: true)
        #expect(began)
    }

    @Test func tapAndOptOutKeepToggleBehavior() {
        for enabled in [false, true] {
            var gesture = ShortcutGesture()
            let accepted = gesture.down(enabled: enabled, available: false)
            #expect(accepted)
            let phase = gesture.release()
            #expect(phase == (enabled ? .waiting : .tap))
            let late = gesture.begin(available: true)
            #expect(!late)
            let duplicate = gesture.release()
            #expect(duplicate == .idle)
        }
    }

    @Test func repeatCannotExtendDeadlineOrRestartCancelledHold() {
        let start = ContinuousClock.now
        var gesture = ShortcutGesture()
        _ = gesture.down(enabled: true, available: true, now: start)
        let began = gesture.begin(available: true)
        #expect(began)
        let repeated = gesture.down(enabled: true, available: true, now: start + .seconds(29))
        #expect(!repeated)
        #expect(!gesture.expired(now: start + .seconds(29)))
        #expect(gesture.expired(now: start + .seconds(30)))
        gesture.cancel()
        let restarted = gesture.down(enabled: true, available: true)
        #expect(!restarted)
        let cancelled = gesture.release()
        #expect(cancelled == .consumed)
    }

    @Test func busyAtEitherBoundaryConsumesLongPress() {
        for busy in [true, false] {
            var gesture = ShortcutGesture()
            _ = gesture.down(enabled: true, available: !busy)
            let began = gesture.begin(available: busy)
            #expect(!began)
            let phase = gesture.release()
            #expect(phase == .consumed)
        }
    }

    @Test func lostReleaseClearsOwnershipBeforeRetry() {
        var gesture = ShortcutGesture()
        _ = gesture.down(enabled: true, available: false)
        _ = gesture.begin(available: false)
        let lost = gesture.release()
        #expect(lost != .holding)
        let retry = gesture.down(enabled: true, available: true)
        #expect(retry)
        _ = gesture.begin(available: true)
        let owned = gesture.release()
        #expect(owned == .holding)
        let stale = gesture.release()
        #expect(stale == .idle)
    }

    @MainActor @Test func releaseOnlyStagesForReview() {
        var gesture = ShortcutGesture()
        _ = gesture.down(enabled: true, available: true)
        _ = gesture.begin(available: true)
        let phase = gesture.release()
        #expect(phase == .holding)
        let draft = GoalDraft()
        draft.reviewShortcut("First")
        #expect(draft.text == "First")
        #expect(draft.reviewingVoice)
        draft.text = "Edited"
        draft.reviewShortcut("Second")
        #expect(draft.text == "Edited")
        #expect(draft.pendingTranscript == "Second")
    }
}
