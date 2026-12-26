import CanopyBrainClient
import Foundation
import Testing

struct PreliminarySpeechTests {
    @Test func partialStabilizationAndPreliminaryDispatch() {
        var now = 1000.0
        let coordinator = PreliminarySpeechCoordinator(clock: { now }, stabilizeCount: 2, stabilizeMs: 180.0)
        coordinator.markSpeechStart(at: 1000.0)

        // Un-delimited single partial waits to stabilize.
        now = 1050.0
        let first = coordinator.onPartial("Canopy, open Safari", mode: .drive, activeApp: "com.apple.TextEdit")
        #expect(first.status == .incomplete)

        // Second partial with same candidate stabilizes and dispatches once.
        now = 1100.0
        let second = coordinator.onPartial("Canopy, open Safari", mode: .drive, activeApp: "com.apple.TextEdit")
        #expect(second.status == .ready)
        #expect(second.action?.kind == .openApp)
        #expect(second.action?.commandLine == #"open "Safari""#)

        // Subsequent partial for same utterance does not dispatch a second preliminary action.
        now = 1200.0
        coordinator.markReversibleActionVerified(at: 1210.0)
        let third = coordinator.onPartial("Canopy, open Safari and scroll down", mode: .drive, activeApp: "com.apple.Safari")
        #expect(third.status == .incomplete)
        #expect(coordinator.timeToFirstReversibleActionMs == 210.0)
    }

    @Test func deduplicatesOnFinalTranscriptExactAndMultiStep() {
        var now = 500.0
        let coordinator = PreliminarySpeechCoordinator(clock: { now }, stabilizeCount: 1)
        let ready = coordinator.onPartial("Canopy, open Safari and search for Mysuru", mode: .drive, activeApp: "com.apple.TextEdit")
        #expect(ready.status == .ready)
        now = 680.0
        coordinator.markReversibleActionVerified(at: 680.0)

        let multiHandoff = coordinator.reconcileFinal("Canopy, open Safari and search for Mysuru", mode: .drive)
        #expect(multiHandoff == .deduplicatePrefix(satisfied: ready.action!, remaining: "search for Mysuru"))

        let exactHandoff = coordinator.reconcileFinal("Canopy, open Safari", mode: .drive)
        #expect(exactHandoff == .alreadySatisfied(ready.action!))
    }

    @Test func midUtteranceCorrectionAndStopCancelPreliminaryWork() {
        // Correction (English & Hindi/Hinglish) retracts reversible scroll and blocks re-dispatch.
        for correction in ["Canopy, scroll down, actually scroll up", "Canopy, scroll down, दरअसल ऊपर स्क्रॉल करो", "Canopy, scroll down nahi scroll up"] {
            let coordinator = PreliminarySpeechCoordinator(clock: { 100.0 }, stabilizeCount: 1)
            let start = coordinator.onPartial("Canopy, scroll down and", mode: .drive, activeApp: "com.apple.Safari")
            #expect(start.status == .ready)
            coordinator.markReversibleActionVerified(at: 140.0)

            let corr = coordinator.onPartial(correction, mode: .drive, activeApp: "com.apple.Safari")
            #expect(corr.status == .correction)
            #expect(coordinator.cancelled)

            let handoff = coordinator.reconcileFinal(correction, mode: .drive)
            #expect(handoff == .retractAndRun(opposite: "scroll up", finalText: correction))
        }

        // Urgent Stop cancels immediately without retracting or executing further.
        let stopCoordinator = PreliminarySpeechCoordinator(clock: { 200.0 }, stabilizeCount: 1)
        let pre = stopCoordinator.onPartial("Canopy, open Safari and", mode: .drive)
        #expect(pre.status == .ready)
        let stop = stopCoordinator.onPartial("Canopy, बंद करो", mode: .drive)
        #expect(stop.status == .stop)
        #expect(stopCoordinator.cancelled)
        #expect(stopCoordinator.reconcileFinal("Canopy, stop") == .stop(opposite: nil))

        // Live-correction pause cancel blocks subsequent partial dispatch until reset().
        let pauseCoordinator = PreliminarySpeechCoordinator(clock: { 300.0 }, stabilizeCount: 1)
        pauseCoordinator.cancel(reason: "task_pausing")
        let suppressed = pauseCoordinator.onPartial("Canopy, open Safari and", mode: .drive, activeApp: "com.apple.TextEdit")
        #expect(suppressed.status == .refused)
        #expect(suppressed.action == nil)
        pauseCoordinator.reset()
        let afterReset = pauseCoordinator.onPartial("Canopy, open Safari and", mode: .drive, activeApp: "com.apple.TextEdit")
        #expect(afterReset.status == .ready)
    }

    @Test func refusesIrreversibleDestructiveTextModifyingAndApprovalIntents() {
        let blocked = [
            "Canopy, delete my notes",
            "Canopy, send an email to Bob",
            "Canopy, pay 500 on UPI",
            "Canopy, type hello world",
            "Canopy, create a new blank document",
            "Canopy, save this file",
            "Canopy, click Send",
            "Canopy, press cmd+q",
            "Canopy, open 1Password and",
            "Canopy, open Keychain Access and",
            "Canopy, open Terminal and",
            "Canopy, open it and",
            "Canopy, rm -rf /tmp/x",
            "Canopy, draw a circle",
            "Canopy, handwrite hello",
            "Canopy, sketch a diagram",
            "Canopy, right click Submit",
            "Canopy, double click Open",
            "Canopy, triple click paragraph",
            "Canopy, cross_drag row",
            "Canopy, visual_act button",
            "Canopy, mouse_hold thumb",
        ]
        for text in blocked {
            let result = PreliminarySpeechPolicy.evaluate(text, mode: .drive, activeApp: "com.apple.TextEdit")
            #expect(result.status == .refused || result.status == .incomplete)
            #expect(result.action == nil)
        }

        // Dry-run and guide modes never dispatch mutating preliminary steps.
        #expect(PreliminarySpeechPolicy.evaluate("Canopy, open Safari and", mode: .dryRun).status == .refused)
        #expect(PreliminarySpeechPolicy.evaluate("Canopy, open Safari and", mode: .guide).status == .refused)
        // Background mode refuses foreground app activation.
        #expect(PreliminarySpeechPolicy.evaluate("Canopy, open Safari and", mode: .background).status == .refused)
    }

    @Test func timingTelemetryMeasuresSpeechStartToFirstReversibleAction() {
        let events = [
            TelemetryTimingEvent(goalID: "g1", revision: 1, attemptID: "a1", boundary: .speechStart, monotonicMs: 100),
            TelemetryTimingEvent(goalID: "g1", revision: 1, attemptID: "a1", boundary: .admission, monotonicMs: 180),
            TelemetryTimingEvent(goalID: "g1", revision: 1, attemptID: "a1", boundary: .snapshotReadiness, monotonicMs: 180),
            TelemetryTimingEvent(goalID: "g1", revision: 1, attemptID: "a1", boundary: .localAuthorization, monotonicMs: 180),
            TelemetryTimingEvent(goalID: "g1", revision: 1, attemptID: "a1", boundary: .nativeCommit, monotonicMs: 180),
            TelemetryTimingEvent(goalID: "g1", revision: 1, attemptID: "a1", boundary: .observedEffect, monotonicMs: 340),
            TelemetryTimingEvent(goalID: "g1", revision: 1, attemptID: "a1", boundary: .firstReversibleAction, monotonicMs: 340),
            TelemetryTimingEvent(goalID: "g1", revision: 1, attemptID: "a1", boundary: .visibleResponse, monotonicMs: 360),
        ]
        let record = TelemetryAttemptRecord(goalID: "g1", revision: 1, attemptID: "a1", route: "preliminary", events: events)
        #expect(record.speechToFirstReversibleActionMs == 240.0)
        // End-to-end continues to measure from admission (360 - 180 = 180ms).
        #expect(record.endToEndMs == 180.0)
    }
}
