import AppKit
import CanopyBrainClient
import Combine
import Foundation
import QuartzCore

/// How quickly Pip stops and answers, measured on one monotonic uptime clock (`mac.uptime_monotonic`)
/// and kept in a bounded, content-free in-memory ring buffer. Never stores words, goals, app IDs,
/// endpoints, or window content. Distinguishes input, acknowledgement, and display-sync presentation
/// (Core Animation commit + next display link on a registered feedback surface); what was not
/// measured or had no eligible visible surface stays missing (`nil`), never zero.
@MainActor
final class ResponseTiming: ObservableObject {
    nonisolated static let clockOrigin = ProductionTimingLedger.macUptimeClockOrigin
    nonisolated static let stopBudgetMs: Double = 150
    nonisolated static let firstFeedbackBudgetMs: Double = 300
    nonisolated static let limit = 200
    nonisolated static let presentationTimeoutSeconds: TimeInterval = 2.0
    nonisolated static let eventFreshnessMs: Double = 5_000.0

    /// Canopy surfaces that actually render task feedback and stopped states.
    /// Unrelated windows (MenuBarExtra status items, Settings, arbitrary panels) are never registered.
    enum PresentationSurface: Hashable, Sendable {
        case assistantPanel
        case workspace
        case telemetryDashboard
        case onboarding
    }

    /// Explicit user-Stop timing context passed only by actual user Stop callers.
    /// If `inputMs` is `nil` (no real monotonic input timestamp available), the Stop
    /// measurement stays honestly missing rather than inventing handler-entry time.
    struct StopTimingContext: Sendable {
        let inputMs: Double?
        let inputClockOrigin: String
        let surface: PresentationSurface?

        init(
            inputMs: Double?,
            inputClockOrigin: String = ResponseTiming.clockOrigin,
            surface: PresentationSurface? = nil
        ) {
            self.inputMs = inputMs
            self.inputClockOrigin = inputClockOrigin
            self.surface = surface
        }
    }

    enum Metric: String, CaseIterable {
        case stopAcknowledgement = "stop_acknowledgement"
        case stopPresentation = "stop_presentation"
        case firstFeedbackAcknowledgement = "first_feedback_acknowledgement"
        case firstFeedback = "first_feedback_presentation"
        case firstAction = "first_reversible_step"
        case firstReversibleFromSpeech = "speech_to_first_reversible"
        case response = "whole_response"

        var key: String { rawValue }

        var label: String {
            switch self {
            case .stopAcknowledgement: "Stop (input → acknowledged)"
            case .stopPresentation: "Stop (input → display sync)"
            case .firstFeedbackAcknowledgement: "First feedback (input → acknowledged)"
            case .firstFeedback: "First visible feedback (input → display sync)"
            case .firstAction: "First reversible step"
            case .firstReversibleFromSpeech: "Speech start → First reversible step"
            case .response: "Whole response"
            }
        }

        var stage: TelemetryTimingStage {
            switch self {
            case .stopAcknowledgement, .firstFeedbackAcknowledgement:
                .inputToAcknowledgement
            case .stopPresentation, .firstFeedback:
                .inputToPresentation
            case .firstAction, .firstReversibleFromSpeech:
                .inputToAction
            case .response:
                .endToEnd
            }
        }

        /// Targets: Stop <150 ms, First visible feedback (display sync after CA commit) <300 ms,
        /// First reversible step <=1500 ms. Acknowledgement for first feedback has no presentation
        /// target so acknowledgement can never be mistaken for visible presentation.
        var budgetMs: Double? {
            switch self {
            case .stopAcknowledgement, .stopPresentation: ResponseTiming.stopBudgetMs
            case .firstFeedback: ResponseTiming.firstFeedbackBudgetMs
            case .firstAction: 1500
            case .firstFeedbackAcknowledgement, .firstReversibleFromSpeech, .response: nil
            }
        }

        var strictBudget: Bool {
            switch self {
            case .stopAcknowledgement, .stopPresentation, .firstFeedback: true
            case .firstFeedbackAcknowledgement, .firstAction, .firstReversibleFromSpeech, .response: false
            }
        }

        var spec: BoundedTimingMetricSpec {
            BoundedTimingMetricSpec(
                key: key,
                label: label,
                stage: stage,
                budgetMs: budgetMs,
                strictBudget: strictBudget
            )
        }

        /// Core Stop and First Visual Feedback metrics always surfaced in diagnostics
        /// (showing explicit missing/empty state when unmeasured).
        static let diagnosticCore: [Metric] = [
            .stopAcknowledgement,
            .stopPresentation,
            .firstFeedbackAcknowledgement,
            .firstFeedback
        ]
    }

    /// Invokes `completion(presentedMs, clockOrigin)` when the target surface completes a
    /// Core Animation commit + next display-link callback, or `completion(nil, clockOrigin)`
    /// when no eligible registered visible surface exists (or the display link times out).
    typealias PresentationProbe = @MainActor (
        _ surface: PresentationSurface?,
        _ completion: @escaping @MainActor (Double?, String) -> Void
    ) -> Void

    /// Steps that lose nothing and that the user can put back. Opening an app counts.
    /// A press or a menu item is left out: its kind does not say what it did.
    static let reversible: Set<String> = ["scroll", "focus", "open", "move_window", "maximize", "minimize", "drag", "inspect"]

    private struct Turn {
        let id: UUID
        let inputMs: Double
        let inputClockOrigin: String
        var ackMs: Double?
        var ackRecorded = false
        var feedbackRecorded = false
        var actionMs: Double?
    }

    private struct PendingFeedback {
        let id: UUID
        let inputMs: Double
        let inputClockOrigin: String
        let ackMs: Double
        let ackClockOrigin: String
    }

    private final class WeakWindowBox {
        weak var window: NSWindow?
        init(_ window: NSWindow?) { self.window = window }
    }

    @Published private(set) var revision = 0

    private let clock: () -> Double
    private var customPresentationProbe: PresentationProbe?
    private var registeredSurfaces: [PresentationSurface: WeakWindowBox] = [:]
    private var ledger: ProductionTimingLedger
    private var turn: Turn?
    private var settledFeedbackPendingPresentation: PendingFeedback?
    private var speechStartMs: Double?
    private var speechStartClockOrigin: String = ResponseTiming.clockOrigin
    private var speechActionMs: Double?
    private var clearGeneration: UInt64 = 0
    /// Ends with this object.
    private var clearObserver: AnyCancellable?

    nonisolated static func uptimeMs() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0
    }

    /// Returns the validated monotonic uptime timestamp (ms) of a fresh user input `NSEvent`
    /// (mouse or keyboard) on `mac.uptime_monotonic`. Returns `nil` when no real input event
    /// is available or when the event timestamp is stale, non-positive, non-finite, or in the future.
    static func currentUserInputEventMs(
        event: NSEvent? = NSApp?.currentEvent,
        nowMs: Double = ResponseTiming.uptimeMs()
    ) -> Double? {
        guard let event else { return nil }
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
             .otherMouseDown, .otherMouseUp, .keyDown, .keyUp:
            break
        default:
            return nil
        }
        let eventMs = event.timestamp * 1_000.0
        guard eventMs.isFinite, eventMs > 0, nowMs.isFinite,
              eventMs <= nowMs, (nowMs - eventMs) <= eventFreshnessMs else {
            return nil
        }
        return eventMs
    }

    init(
        clock: @escaping () -> Double = ResponseTiming.uptimeMs,
        afterPresentation: PresentationProbe? = nil,
        center: NotificationCenter = .default
    ) {
        self.clock = clock
        self.customPresentationProbe = afterPresentation
        self.ledger = ProductionTimingLedger(
            clockOrigin: Self.clockOrigin,
            route: "this Mac",
            capacity: Self.limit,
            metrics: Metric.allCases.map(\.spec)
        )
        clearObserver = center.publisher(for: .runHistoryCleared).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.clear() }
        }
    }

    /// Convenience initializer for deterministic tests providing a simple surface-agnostic probe.
    convenience init(
        clock: @escaping () -> Double = ResponseTiming.uptimeMs,
        afterPresentationSimple: @escaping @MainActor (@escaping @MainActor (Double?, String) -> Void) -> Void,
        center: NotificationCenter = .default
    ) {
        self.init(
            clock: clock,
            afterPresentation: { _, completion in afterPresentationSimple(completion) },
            center: center
        )
    }

    /// Compatibility initializer for deterministic tests providing a simple post-commit hook
    /// on the same monotonic `clock`.
    convenience init(
        clock: @escaping () -> Double = ResponseTiming.uptimeMs,
        afterCommit: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void,
        center: NotificationCenter = .default
    ) {
        self.init(
            clock: clock,
            afterPresentation: { _, completion in
                afterCommit { completion(clock(), ResponseTiming.clockOrigin) }
            },
            center: center
        )
    }

    var clockMismatchCount: Int { ledger.clockMismatchCount }
    var outOfOrderCount: Int { ledger.outOfOrderCount }

    /// Registers or unregisters a real Canopy window that displays feedback/Stop state.
    /// Unrelated windows (MenuBarExtra status windows, Settings, etc.) are never registered.
    func registerPresentationWindow(_ window: NSWindow?, for surface: PresentationSurface) {
        if let window {
            registeredSurfaces[surface] = WeakWindowBox(window)
        } else {
            registeredSurfaces.removeValue(forKey: surface)
        }
    }

    /// Resolves the eligible visible, unoccluded window for `surface`.
    /// When `surface` is specified, only that registered surface qualifies; when `nil`,
    /// only explicitly registered feedback surfaces qualify (never arbitrary `NSApp.windows`).
    func presentationWindow(for surface: PresentationSurface?) -> NSWindow? {
        func isEligible(_ window: NSWindow?) -> NSWindow? {
            guard let window,
                  window.isVisible,
                  window.occlusionState.contains(.visible),
                  !window.frame.isEmpty else {
                return nil
            }
            return window
        }
        if let surface {
            return isEligible(registeredSurfaces[surface]?.window)
        }
        let priority: [PresentationSurface] = [.assistantPanel, .workspace, .telemetryDashboard, .onboarding]
        for candidate in priority {
            if let window = isEligible(registeredSurfaces[candidate]?.window) {
                return window
            }
        }
        return nil
    }

    func clear() {
        clearGeneration &+= 1
        turn = nil
        settledFeedbackPendingPresentation = nil
        speechStartMs = nil
        speechActionMs = nil
        ledger.clear()
        revision &+= 1
    }

    /// Marks the onset of a spoken utterance on the Mac's uptime clock.
    func speechStarted(at start: Double? = nil, clockOrigin: String = ResponseTiming.clockOrigin) {
        guard speechStartMs == nil else { return }
        speechStartMs = start ?? clock()
        speechStartClockOrigin = clockOrigin
        speechActionMs = nil
    }

    /// Starts timing a turn from `start` (when the request reached the app on `clockOrigin`).
    /// Pass `acknowledged: false` if the caller will publish visible feedback state separately
    /// and then call `acknowledgeFeedback()`; pass `acknowledged: true` (default) when state is
    /// already published on the main actor.
    func begin(
        at start: Double? = nil,
        clockOrigin: String = ResponseTiming.clockOrigin,
        acknowledged: Bool = true,
        surface: PresentationSurface? = nil
    ) {
        if let previous = turn {
            finalizeUnrecordedFeedback(for: previous)
        }
        if settledFeedbackPendingPresentation != nil {
            settledFeedbackPendingPresentation = nil
            ledger.recordMissing(metric: Metric.firstFeedback.key)
            revision &+= 1
        }
        let id = UUID()
        let inputMs = start ?? clock()
        turn = Turn(id: id, inputMs: inputMs, inputClockOrigin: clockOrigin)
        if acknowledged {
            acknowledgeFeedback(surface: surface)
        }
    }

    /// Marks that the turn's first visible feedback state has been synchronously committed
    /// on the main actor (acknowledgement) and schedules display-sync presentation measurement
    /// on the eligible registered feedback surface.
    func acknowledgeFeedback(
        at ackMs: Double? = nil,
        clockOrigin: String = ResponseTiming.clockOrigin,
        surface: PresentationSurface? = nil
    ) {
        guard var current = turn, !current.ackRecorded else { return }
        let acknowledged = ackMs ?? clock()
        current.ackMs = acknowledged
        current.ackRecorded = true
        turn = current

        _ = ledger.recordSpan(
            metric: Metric.firstFeedbackAcknowledgement.key,
            startMs: current.inputMs,
            endMs: acknowledged,
            startClockOrigin: current.inputClockOrigin,
            endClockOrigin: clockOrigin
        )
        revision &+= 1

        let turnID = current.id
        let gen = clearGeneration
        observePresentation(for: surface) { [weak self] presentedMs, presentedClockOrigin in
            guard let self, self.clearGeneration == gen else { return }
            if var active = self.turn, active.id == turnID, !active.feedbackRecorded {
                active.feedbackRecorded = true
                self.turn = active
                self.recordPresentationSpan(
                    metric: .firstFeedback,
                    inputMs: active.inputMs,
                    inputClockOrigin: active.inputClockOrigin,
                    ackMs: acknowledged,
                    ackClockOrigin: clockOrigin,
                    presentedMs: presentedMs,
                    presentedClockOrigin: presentedClockOrigin
                )
                self.revision &+= 1
            } else if let pending = self.settledFeedbackPendingPresentation, pending.id == turnID {
                self.settledFeedbackPendingPresentation = nil
                self.recordPresentationSpan(
                    metric: .firstFeedback,
                    inputMs: pending.inputMs,
                    inputClockOrigin: pending.inputClockOrigin,
                    ackMs: pending.ackMs,
                    ackClockOrigin: pending.ackClockOrigin,
                    presentedMs: presentedMs,
                    presentedClockOrigin: presentedClockOrigin
                )
                self.revision &+= 1
            }
        }
    }

    /// Only a step whose effect was read back counts.
    func acted(kind: String, verified: Bool) {
        guard verified, Self.reversible.contains(kind) else { return }
        let now = clock()
        if speechStartMs != nil, speechActionMs == nil {
            speechActionMs = now
        }
        guard turn != nil, turn?.actionMs == nil else { return }
        turn?.actionMs = now
    }

    /// A stopped task gave no response, so its total stays missing.
    /// When `answered == true` (including synchronous blocked/refused replies whose feedback
    /// state was just published) and feedback acknowledgement already scheduled display sync,
    /// allow that in-flight presentation callback to settle instead of prematurely marking missing.
    func finish(answered: Bool) {
        var changed = false
        if let turn {
            self.turn = nil
            if answered, turn.ackRecorded, !turn.feedbackRecorded, let ackMs = turn.ackMs {
                settledFeedbackPendingPresentation = PendingFeedback(
                    id: turn.id,
                    inputMs: turn.inputMs,
                    inputClockOrigin: turn.inputClockOrigin,
                    ackMs: ackMs,
                    ackClockOrigin: Self.clockOrigin
                )
            } else {
                finalizeUnrecordedFeedback(for: turn)
            }
            if let actionMs = turn.actionMs {
                _ = ledger.recordSpan(
                    metric: Metric.firstAction.key,
                    startMs: turn.inputMs,
                    endMs: actionMs,
                    startClockOrigin: turn.inputClockOrigin,
                    endClockOrigin: Self.clockOrigin
                )
            } else {
                ledger.recordMissing(metric: Metric.firstAction.key)
            }
            if answered {
                _ = ledger.recordSpan(
                    metric: Metric.response.key,
                    startMs: turn.inputMs,
                    endMs: clock(),
                    startClockOrigin: turn.inputClockOrigin,
                    endClockOrigin: Self.clockOrigin
                )
            } else {
                ledger.recordMissing(metric: Metric.response.key)
            }
            changed = true
        }
        if let start = speechStartMs {
            let action = speechActionMs
            let origin = speechStartClockOrigin
            speechStartMs = nil
            speechActionMs = nil
            if let action {
                _ = ledger.recordSpan(
                    metric: Metric.firstReversibleFromSpeech.key,
                    startMs: start,
                    endMs: action,
                    startClockOrigin: origin,
                    endClockOrigin: Self.clockOrigin
                )
            } else {
                ledger.recordMissing(metric: Metric.firstReversibleFromSpeech.key)
            }
            changed = true
        }
        if changed {
            revision &+= 1
        }
    }

    func finishSpeechUtterance() {
        guard turn == nil, let start = speechStartMs else { return }
        let action = speechActionMs
        let origin = speechStartClockOrigin
        speechStartMs = nil
        speechActionMs = nil
        if let action {
            _ = ledger.recordSpan(
                metric: Metric.firstReversibleFromSpeech.key,
                startMs: start,
                endMs: action,
                startClockOrigin: origin,
                endClockOrigin: Self.clockOrigin
            )
        } else {
            ledger.recordMissing(metric: Metric.firstReversibleFromSpeech.key)
        }
        revision &+= 1
    }

    /// Records a user Stop event from validated monotonic `inputMs` through synchronous
    /// acknowledgement (authority revoked + held inputs released + session stopped) and
    /// display-sync presentation on the eligible registered surface.
    /// If `inputMs` is `nil` or invalid, both ack and presentation stay honestly missing.
    func recordStop(
        inputMs: Double?,
        ackMs: Double? = nil,
        inputClockOrigin: String = ResponseTiming.clockOrigin,
        ackClockOrigin: String = ResponseTiming.clockOrigin,
        surface: PresentationSurface? = nil
    ) {
        let acknowledged = ackMs ?? clock()
        let validatedInput = inputMs.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        _ = ledger.recordSpan(
            metric: Metric.stopAcknowledgement.key,
            startMs: validatedInput,
            endMs: acknowledged,
            startClockOrigin: inputClockOrigin,
            endClockOrigin: ackClockOrigin
        )
        revision &+= 1

        let gen = clearGeneration
        var settled = false
        observePresentation(for: surface) { [weak self] presentedMs, presentedClockOrigin in
            guard let self, self.clearGeneration == gen, !settled else { return }
            settled = true
            self.recordPresentationSpan(
                metric: .stopPresentation,
                inputMs: validatedInput,
                inputClockOrigin: inputClockOrigin,
                ackMs: acknowledged,
                ackClockOrigin: ackClockOrigin,
                presentedMs: presentedMs,
                presentedClockOrigin: presentedClockOrigin
            )
            self.revision &+= 1
        }
    }

    /// Convenience entry for physical takeover input timestamps (monotonic uptime ms).
    func takenOver(inputMs input: UInt64, ackMs: Double? = nil, surface: PresentationSurface? = nil) {
        recordStop(inputMs: input > 0 ? Double(input) : nil, ackMs: ackMs, surface: surface)
    }

    func sample(for metric: Metric, includeEmpty: Bool = false) -> TelemetryClockSample? {
        ledger.sample(for: metric.key, includeEmpty: includeEmpty)
    }

    /// Returns measured samples (and optionally empty core Stop/Feedback rows for diagnostics).
    func samples(includeCoreEmpty: Bool = false) -> [TelemetryClockSample] {
        Metric.allCases.compactMap { metric in
            let showIfEmpty = includeCoreEmpty && Metric.diagnosticCore.contains(metric)
            return ledger.sample(for: metric.key, includeEmpty: showIfEmpty)
        }
    }

    /// Privacy-safe, value-equatable metrics for `CanopyDiagnosticsModel` and `CanopyDiagnosticsView`.
    func diagnosticMetrics() -> [CanopyDiagnosticTimingMetric] {
        Metric.allCases.compactMap { metric in
            let showIfEmpty = Metric.diagnosticCore.contains(metric)
            guard let sample = ledger.sample(for: metric.key, includeEmpty: showIfEmpty) else {
                return nil
            }
            return CanopyDiagnosticTimingMetric(id: metric.key, sample: sample)
        }
    }

    private func finalizeUnrecordedFeedback(for turn: Turn) {
        if !turn.ackRecorded {
            ledger.recordMissing(metric: Metric.firstFeedbackAcknowledgement.key)
        }
        if !turn.feedbackRecorded {
            ledger.recordMissing(metric: Metric.firstFeedback.key)
        }
    }

    private func observePresentation(
        for surface: PresentationSurface?,
        completion: @escaping @MainActor (Double?, String) -> Void
    ) {
        if let customPresentationProbe {
            customPresentationProbe(surface, completion)
            return
        }
        guard let visibleWindow = presentationWindow(for: surface) else {
            completion(nil, Self.clockOrigin)
            return
        }
        OneShotDisplayPresentation.schedule(
            on: visibleWindow,
            clock: clock,
            clockOrigin: Self.clockOrigin,
            timeoutSeconds: Self.presentationTimeoutSeconds,
            completion: completion
        )
    }

    private func recordPresentationSpan(
        metric: Metric,
        inputMs: Double?,
        inputClockOrigin: String,
        ackMs: Double,
        ackClockOrigin: String,
        presentedMs: Double?,
        presentedClockOrigin: String
    ) {
        guard let presentedMs else {
            ledger.recordMissing(metric: metric.key)
            return
        }
        // Presentation can never precede acknowledgement on the same clock.
        if presentedClockOrigin != Self.clockOrigin || ackClockOrigin != Self.clockOrigin {
            _ = ledger.recordSpan(
                metric: metric.key,
                startMs: inputMs,
                endMs: presentedMs,
                startClockOrigin: inputClockOrigin,
                endClockOrigin: presentedClockOrigin
            )
            return
        }
        if presentedMs.isFinite && ackMs.isFinite && presentedMs < ackMs {
            _ = ledger.recordSpan(
                metric: metric.key,
                startMs: ackMs,
                endMs: presentedMs,
                startClockOrigin: ackClockOrigin,
                endClockOrigin: presentedClockOrigin
            )
            return
        }
        _ = ledger.recordSpan(
            metric: metric.key,
            startMs: inputMs,
            endMs: presentedMs,
            startClockOrigin: inputClockOrigin,
            endClockOrigin: presentedClockOrigin
        )
    }
}

@MainActor
private final class OneShotDisplayPresentation: NSObject {
    private static var active: [ObjectIdentifier: OneShotDisplayPresentation] = [:]
    private var link: CADisplayLink?
    private weak var window: NSWindow?
    private var closeObserver: NSObjectProtocol?
    private var timeoutTask: Task<Void, Never>?
    private var clock: (() -> Double)?
    private var clockOrigin: String = ResponseTiming.clockOrigin
    private var completion: (@MainActor (Double?, String) -> Void)?

    static func schedule(
        on window: NSWindow,
        clock: @escaping () -> Double,
        clockOrigin: String,
        timeoutSeconds: TimeInterval,
        completion: @escaping @MainActor (Double?, String) -> Void
    ) {
        let token = OneShotDisplayPresentation()
        token.window = window
        token.clock = clock
        token.clockOrigin = clockOrigin
        token.completion = completion
        let id = ObjectIdentifier(token)
        active[id] = token

        token.closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { token.finish(presentedMs: nil) }
        }

        // Bounded timeout so a sleeping display or stalled display link cannot leak the token
        // or leave a presentation row silently unrecorded.
        let clampedSeconds = max(0.05, timeoutSeconds)
        token.timeoutTask = Task { @MainActor [weak token] in
            do {
                try await Task.sleep(for: .milliseconds(Int64(clampedSeconds * 1_000.0)))
            } catch {
                return
            }
            token?.finish(presentedMs: nil)
        }

        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 2_000_001
        ) { _, _ in
            MainActor.assumeIsolated { token.attachDisplayLink() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    private func attachDisplayLink() {
        guard completion != nil else { return }
        guard let window,
              window.isVisible,
              window.occlusionState.contains(.visible),
              !window.frame.isEmpty else {
            finish(presentedMs: nil)
            return
        }
        let displayLink = window.displayLink(target: self, selector: #selector(handleFrame(_:)))
        link = displayLink
        displayLink.add(to: .main, forMode: .common)
    }

    @objc private func handleFrame(_ sender: CADisplayLink) {
        let stillVisible = window.map {
            $0.isVisible && $0.occlusionState.contains(.visible) && !$0.frame.isEmpty
        } ?? false
        finish(presentedMs: stillVisible ? clock?() : nil)
    }

    private func finish(presentedMs: Double?) {
        guard let callback = completion else { return }
        completion = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        link?.invalidate()
        link = nil
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            self.closeObserver = nil
        }
        Self.active.removeValue(forKey: ObjectIdentifier(self))
        callback(presentedMs, clockOrigin)
    }
}

extension TelemetryClockSample {
    /// Privacy-safe summary showing explicit p95, p50, target status, and measured/missing counts.
    var plainText: String {
        diagnosticSummary
    }
}
