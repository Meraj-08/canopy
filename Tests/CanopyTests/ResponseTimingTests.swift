import AppKit
import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
private final class MockVisibleWindow: NSWindow {
    var mockVisible = true
    var mockOccluded = false

    override var isVisible: Bool { mockVisible }
    override var occlusionState: NSWindow.OcclusionState { mockOccluded ? [] : [.visible] }
}

@MainActor
struct ResponseTimingTests {
    @MainActor private final class Bench {
        var now = 1000.0
        var presentations: [@MainActor (Double?, String) -> Void] = []
        lazy var timing = ResponseTiming(
            clock: { [unowned self] in now },
            afterPresentationSimple: { [unowned self] in presentations.append($0) }
        )

        func present(at timestamp: Double? = nil, clockOrigin: String = ResponseTiming.clockOrigin) {
            let waiting = presentations
            presentations = []
            let stamp = timestamp ?? now
            waiting.forEach { $0(stamp, clockOrigin) }
        }

        func unpresented() {
            let waiting = presentations
            presentations = []
            waiting.forEach { $0(nil, ResponseTiming.clockOrigin) }
        }

        func sample(_ metric: ResponseTiming.Metric, includeEmpty: Bool = false) -> TelemetryClockSample? {
            timing.sample(for: metric, includeEmpty: includeEmpty)
        }
    }

    @Test func measuresInputAckAndTruePresentationSeparately() throws {
        let bench = Bench()
        bench.timing.begin(at: 990, acknowledged: false)
        bench.now = 1005
        bench.timing.acknowledgeFeedback()
        // Acknowledgement is available immediately; presentation is not claimed before display sync.
        let ack = try #require(bench.sample(.firstFeedbackAcknowledgement))
        #expect(ack.p50Ms == 15 && ack.p95Ms == 15)
        #expect(ack.stage == .inputToAcknowledgement)
        #expect(ack.withinBudget == nil) // Acknowledgement never claims the visible presentation target.
        #expect(bench.sample(.firstFeedback) == nil)

        bench.now = 1100
        bench.present()
        // Presentation is published immediately without waiting for task finish.
        let presented = try #require(bench.sample(.firstFeedback))
        #expect(presented.p50Ms == 110 && presented.p95Ms == 110)
        #expect(presented.stage == .inputToPresentation)
        #expect(presented.budgetMs == 300 && presented.strictBudget == true)
        #expect(presented.withinBudget == true)

        bench.now = 1500
        bench.timing.acted(kind: "scroll", verified: false) // Sent, but nothing proved it.
        bench.timing.acted(kind: "type", verified: true)    // Not reversible.
        bench.now = 2000
        bench.timing.acted(kind: "scroll", verified: true)
        bench.now = 2600
        bench.timing.acted(kind: "open", verified: true)    // Only the first counts.
        bench.now = 3990
        bench.timing.finish(answered: true)
        #expect(bench.sample(.firstAction)?.p50Ms == 1010)
        #expect(bench.sample(.firstAction)?.withinBudget == true)
        #expect(bench.sample(.response)?.p50Ms == 3000)
        #expect(bench.sample(.response)?.withinBudget == nil)
        #expect(bench.sample(.stopAcknowledgement) == nil)
        #expect(bench.sample(.stopPresentation) == nil)
    }

    @Test func missingIsNeverZeroAndAStoppedTaskHasNoResponse() throws {
        let bench = Bench()
        bench.timing.begin(at: 1000, acknowledged: false)
        bench.timing.finish(answered: false)
        bench.present() // Too late: that task is over.
        for metric in [
            ResponseTiming.Metric.firstFeedbackAcknowledgement,
            .firstFeedback,
            .firstAction,
            .response
        ] {
            let sample = try #require(bench.sample(metric))
            #expect(sample.p50Ms == nil && sample.p95Ms == nil)
            #expect(sample.sampleCount == 0 && sample.missingCount == 1)
            #expect(sample.withinBudget == nil)
            #expect(sample.plainText == "No measurements · n=0 · missing=1")
        }
        bench.timing.finish(answered: true) // Nothing is running.
        #expect(bench.sample(.response)?.missingCount == 1)
    }

    @Test func unpresentedVisibleFeedbackStaysMissingRatherThanFabricatingTiming() throws {
        let bench = Bench()
        bench.timing.begin(at: 995, acknowledged: false)
        bench.now = 1005
        bench.timing.acknowledgeFeedback()
        bench.unpresented() // Headless or no visible window: no true display presentation.

        let ack = try #require(bench.sample(.firstFeedbackAcknowledgement))
        #expect(ack.p95Ms == 10 && ack.sampleCount == 1 && ack.missingCount == 0)

        let presented = try #require(bench.sample(.firstFeedback))
        #expect(presented.p50Ms == nil && presented.p95Ms == nil)
        #expect(presented.sampleCount == 0 && presented.missingCount == 1)
        #expect(presented.withinBudget == nil)
    }

    @Test func firstVisibleFeedbackStrict300MsTargetEvaluatesBoundaryAccurately() throws {
        let bench = Bench()
        bench.timing.begin(at: 1000)
        bench.now = 1299
        bench.present()
        bench.timing.finish(answered: true)
        let met = try #require(bench.sample(.firstFeedback))
        #expect(met.p95Ms == 299 && met.withinBudget == true)
        #expect(met.plainText == "p95 299.0 ms · p50 299.0 ms · target <300 ms (met) · n=1")

        // Adding a 300 ms presentation misses strict <300 ms.
        bench.now = 2000
        bench.timing.begin(at: 2000)
        bench.now = 2300
        bench.present()
        bench.timing.finish(answered: true)
        let missed = try #require(bench.sample(.firstFeedback))
        #expect(missed.p95Ms == 300 && missed.withinBudget == false)
        #expect(missed.plainText == "p95 300.0 ms · p50 299.0 ms · target <300 ms (missed) · n=2")
    }

    @Test func stopDistinguishesInputAckAndPresentationWithStrict150MsTarget() throws {
        let bench = Bench()
        bench.now = 1015
        bench.timing.takenOver(inputMs: 960)
        // Ack is recorded immediately at 55 ms (<150 ms); presentation waits for display sync.
        let ack = try #require(bench.sample(.stopAcknowledgement))
        #expect(ack.p95Ms == 55 && ack.withinBudget == true && ack.stage == .inputToAcknowledgement)
        #expect(bench.sample(.stopPresentation) == nil)

        bench.now = 1095
        bench.present()
        let presented = try #require(bench.sample(.stopPresentation))
        #expect(presented.p95Ms == 135 && presented.withinBudget == true && presented.stage == .inputToPresentation)
        #expect(presented.plainText == "p95 135.0 ms · p50 135.0 ms · target <150 ms (met) · n=1")

        // A future input stamp or mismatched clock origin stays missing, never zero.
        bench.now = 2000
        bench.timing.takenOver(inputMs: 9_000)
        bench.present()
        #expect(bench.timing.outOfOrderCount >= 1)
        let afterFuture = try #require(bench.sample(.stopPresentation))
        #expect(afterFuture.sampleCount == 1 && afterFuture.missingCount == 1)

        bench.timing.recordStop(inputMs: 1950, inputClockOrigin: "wall.clock")
        bench.present()
        #expect(bench.timing.clockMismatchCount >= 1)
        let afterMixed = try #require(bench.sample(.stopPresentation))
        #expect(afterMixed.sampleCount == 1 && afterMixed.missingCount == 2)

        // Exact 150 ms misses strict <150 ms target.
        bench.now = 3150
        bench.timing.recordStop(inputMs: 3000)
        bench.present()
        let missedAck = try #require(bench.sample(.stopAcknowledgement))
        #expect(missedAck.p95Ms == 150 && missedAck.withinBudget == false)
        let missedPres = try #require(bench.sample(.stopPresentation))
        #expect(missedPres.p95Ms == 150 && missedPres.withinBudget == false)
    }

    @Test func presentationPrecedingAckOrFromDifferentClockIsRejectedAsMissing() throws {
        let bench = Bench()
        bench.now = 1050
        bench.timing.recordStop(inputMs: 1000)
        // Presentation timestamp earlier than ack (1040 < 1050) is physically impossible -> missing.
        bench.present(at: 1040)
        let inverted = try #require(bench.sample(.stopPresentation))
        #expect(inverted.sampleCount == 0 && inverted.missingCount == 1)
        #expect(bench.timing.outOfOrderCount == 1)

        // Presentation timestamp from a different clock origin is rejected -> missing.
        bench.now = 2050
        bench.timing.recordStop(inputMs: 2000)
        bench.present(at: 2070, clockOrigin: "provider.remote")
        let mismatched = try #require(bench.sample(.stopPresentation))
        #expect(mismatched.sampleCount == 0 && mismatched.missingCount == 2)
        #expect(bench.timing.clockMismatchCount == 1)
    }

    @Test func comparesDeterministicSamplesAndMissingData() throws {
        let bench = Bench()
        for duration in [40.0, 90.0, 140.0] {
            bench.now = 1000 + duration
            bench.timing.recordStop(inputMs: 1000)
            bench.present(at: 1000 + duration)
        }
        // Two stops without visible presentation add to missingCount without distorting percentiles.
        bench.now = 2020
        bench.timing.recordStop(inputMs: 2000)
        bench.unpresented()
        bench.now = 3030
        bench.timing.recordStop(inputMs: 3000)
        bench.unpresented()

        let stopPres = try #require(bench.sample(.stopPresentation))
        #expect(stopPres.sampleCount == 3)
        #expect(stopPres.missingCount == 2)
        #expect(stopPres.p50Ms == 90.0)
        #expect(stopPres.p95Ms == 140.0)
        #expect(stopPres.withinBudget == true)
        #expect(stopPres.plainText == "p95 140.0 ms · p50 90.0 ms · target <150 ms (met) · n=3 · missing=2")
    }

    @Test func keepsOnlyRecentNumbersAndClearsWithHistory() throws {
        let center = NotificationCenter()
        var now = 0.0
        let timing = ResponseTiming(clock: { now }, afterCommit: { _ in }, center: center)
        for _ in 0..<(ResponseTiming.limit + 5) {
            timing.begin()
            now += 1
            timing.finish(answered: true)
        }
        #expect(timing.sample(for: .response)?.sampleCount == ResponseTiming.limit)
        center.post(name: .runHistoryCleared, object: nil)
        #expect(timing.samples().isEmpty)
        #expect(timing.samples(includeCoreEmpty: true).allSatisfy { $0.sampleCount == 0 && $0.missingCount == 0 })
    }

    @Test func theDetectorAndTheTimerShareOneClock() {
        let detector = Double(HumanTakeoverDetector.monotonicMs())
        #expect(abs(ResponseTiming.uptimeMs() - detector) < 1000)
    }

    @Test func unrelatedVisibleWindowNeverQualifiesForPresentation() throws {
        var now = 1000.0
        let timing = ResponseTiming(clock: { now })

        // An unrelated visible window (e.g., MenuBarExtra status item or Settings) is NOT registered.
        let unrelated = MockVisibleWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        #expect(unrelated.isVisible && unrelated.occlusionState.contains(.visible))
        #expect(timing.presentationWindow(for: nil) == nil)
        #expect(timing.presentationWindow(for: .assistantPanel) == nil)

        // Default production presentation probe ignores unrelated windows and records missing, never fabricated timing.
        now = 1020
        timing.recordStop(inputMs: 1000)
        let stopAck = try #require(timing.sample(for: .stopAcknowledgement))
        #expect(stopAck.sampleCount == 1 && stopAck.p95Ms == 20)
        let stopPres = try #require(timing.sample(for: .stopPresentation))
        #expect(stopPres.sampleCount == 0 && stopPres.missingCount == 1 && stopPres.p95Ms == nil)

        // Registering one surface does not satisfy a request scoped to a different surface.
        let dashboardWindow = MockVisibleWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 420),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        timing.registerPresentationWindow(dashboardWindow, for: .telemetryDashboard)
        #expect(timing.presentationWindow(for: .workspace) == nil)
        #expect(timing.presentationWindow(for: .telemetryDashboard) === dashboardWindow)
        #expect(timing.presentationWindow(for: nil) === dashboardWindow)

        // Unregistering or occluding removes eligibility immediately.
        dashboardWindow.mockOccluded = true
        #expect(timing.presentationWindow(for: .telemetryDashboard) == nil)
        dashboardWindow.mockOccluded = false
        timing.registerPresentationWindow(nil, for: .telemetryDashboard)
        #expect(timing.presentationWindow(for: .telemetryDashboard) == nil)
    }

    @Test func synchronousBlockedTurnCanStillRecordDisplaySyncPresentation() throws {
        let bench = Bench()
        bench.timing.begin(at: 1000, acknowledged: false)
        bench.now = 1005
        bench.timing.acknowledgeFeedback()
        // Blocked turn finishes synchronously on the same run-loop turn right after publishing its feedback.
        bench.timing.finish(answered: true)
        bench.now = 1025
        bench.present()
        let presented = try #require(bench.sample(.firstFeedback))
        #expect(presented.sampleCount == 1 && presented.missingCount == 0)
        #expect(presented.p95Ms == 25 && presented.withinBudget == true)
    }

    @Test func currentUserInputEventMsValidatesFreshMouseAndKeyEventsOnly() throws {
        let nowMs = 50_000.0
        let freshClick = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: .zero,
            modifierFlags: [],
            timestamp: 49.98,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        #expect(ResponseTiming.currentUserInputEventMs(event: freshClick, nowMs: nowMs) == 49_980.0)

        let staleClick = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: .zero,
            modifierFlags: [],
            timestamp: 40.0,
            windowNumber: 0,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1
        ))
        #expect(ResponseTiming.currentUserInputEventMs(event: staleClick, nowMs: nowMs) == nil)

        let mouseMoved = try #require(NSEvent.mouseEvent(
            with: .mouseMoved,
            location: .zero,
            modifierFlags: [],
            timestamp: 49.99,
            windowNumber: 0,
            context: nil,
            eventNumber: 3,
            clickCount: 0,
            pressure: 0
        ))
        #expect(ResponseTiming.currentUserInputEventMs(event: mouseMoved, nowMs: nowMs) == nil)
        #expect(ResponseTiming.currentUserInputEventMs(event: nil, nowMs: nowMs) == nil)
    }

    @Test func nonUserStopsAndMissingInputUserStopsNeverInventTiming() throws {
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.setHUDVisible(true)

        // Non-user stops must NEVER create Stop timing rows (even if reason starts with "Stopped" or takeover is true).
        for nonUser in [
            ("Stopped because app notes are no longer available", false),
            ("Stopped to switch to Watch", false),
            ("Stopped for a model change.", false),
            ("Stopped (Esc×2)", false),
            ("Queue stopped because a selected app came to the front.", true)
        ] {
            #expect(session.sendCommand("Read opening hours", mode: .dryRun))
            session.emergencyStop(reason: nonUser.0, takeover: nonUser.1)
        }
        #expect(session.responseTiming.sample(for: .stopAcknowledgement) == nil)
        #expect(session.responseTiming.sample(for: .stopPresentation) == nil)

        // Programmatic user Stop via PanelConnection without a real NSApp.currentEvent must stay missing (never ~0ms).
        #expect(session.sendCommand("Read opening hours", mode: .dryRun))
        let panel = PanelConnection(
            session: session, stopPending: false, mode: .guide,
            openPip: {}, openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {},
            presentationSurface: .assistantPanel
        )
        _ = panel.perform(.stop)
        let stopAck = try #require(session.responseTiming.sample(for: .stopAcknowledgement))
        #expect(stopAck.sampleCount == 0 && stopAck.missingCount == 1 && stopAck.p95Ms == nil)
        let stopPres = try #require(session.responseTiming.sample(for: .stopPresentation))
        #expect(stopPres.sampleCount == 0 && stopPres.missingCount == 1 && stopPres.p95Ms == nil)
    }

    /// Real session path through submission and Stop: measures acknowledgement when a real
    /// input timestamp is present, refuses to fabricate headless presentation, leaves stopped
    /// response missing, and never leaks task content.
    @Test func theSessionRecordsSubmissionStopAndKeepsHeadlessPresentationMissing() throws {
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: file)
        }
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: ConversationStore(fileURL: file))
        session.setHUDVisible(true)
        // Idle mode switch should not pollute Stop timing.
        session.selectMode(.guide)
        #expect(session.responseTiming.sample(for: .stopAcknowledgement) == nil)

        let privateGoal = "Read private payroll report for Meraj"
        #expect(session.sendCommand(privateGoal, mode: .dryRun))

        // First feedback ack is recorded immediately; headless presentation is honestly missing.
        let fbAck = try #require(session.responseTiming.sample(for: .firstFeedbackAcknowledgement))
        #expect(fbAck.sampleCount == 1 && fbAck.p95Ms != nil)
        let fbPres = try #require(session.responseTiming.sample(for: .firstFeedback))
        #expect(fbPres.sampleCount == 0 && fbPres.missingCount == 1)

        // Explicit user Stop with a real monotonic input timestamp records Stop ack (<150ms) and headless presentation as missing.
        let stopInput = ResponseTiming.uptimeMs()
        session.emergencyStop(reason: "Stopped", stopTiming: .init(inputMs: stopInput, surface: .assistantPanel))

        let stopAck = try #require(session.responseTiming.sample(for: .stopAcknowledgement))
        #expect(stopAck.sampleCount == 1)
        #expect(stopAck.withinBudget == true)
        let stopPres = try #require(session.responseTiming.sample(for: .stopPresentation))
        #expect(stopPres.sampleCount == 0 && stopPres.missingCount == 1)
        #expect(session.responseTiming.sample(for: .response)?.missingCount == 1)

        // Privacy check: zero task words or secrets ever appear in timing output.
        let rendered = session.responseTiming.samples(includeCoreEmpty: true)
            .map { "\($0.label) \($0.plainText) \($0.provenanceSummary)" }
            .joined(separator: "\n")
        #expect(!rendered.contains("payroll"))
        #expect(!rendered.contains("Meraj"))
    }

    @Test func measuresTimeToFirstReversibleActionFromSpeechStart() throws {
        let bench = Bench()
        bench.now = 500
        bench.timing.speechStarted()
        bench.now = 650
        bench.timing.acted(kind: "type", verified: true) // Non-reversible does not count.
        bench.now = 740
        bench.timing.acted(kind: "open", verified: true) // Reversible counts from speech start.
        bench.timing.finishSpeechUtterance()
        let sample = try #require(bench.sample(.firstReversibleFromSpeech))
        #expect(sample.p50Ms == 240)
        #expect(sample.sampleCount == 1)
        #expect(sample.missingCount == 0)

        // Stopped utterance with no verified reversible action stays missing, never zero.
        bench.now = 1000
        bench.timing.speechStarted()
        bench.timing.finishSpeechUtterance()
        let updated = try #require(bench.sample(.firstReversibleFromSpeech))
        #expect(updated.sampleCount == 1)
        #expect(updated.missingCount == 1)
    }
}
