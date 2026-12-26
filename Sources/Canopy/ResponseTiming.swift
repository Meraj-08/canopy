import CanopyBrainClient
import Combine
import Foundation

/// How quickly Pip answers, as the person at this Mac sees it. Everything is
/// measured on this Mac's uptime clock and kept in memory: four numbers per task,
/// never its words, app or window. What was not measured stays missing, never zero.
@MainActor
final class ResponseTiming {
    enum Metric: CaseIterable {
        case firstFeedback, firstAction, firstReversibleFromSpeech, response, takeover

        var label: String {
            switch self {
            case .firstFeedback: "First visible feedback"
            case .firstAction: "First reversible step"
            case .firstReversibleFromSpeech: "Speech start → First reversible step"
            case .response: "Whole response"
            case .takeover: "You take over → Pip has stopped"
            }
        }

        /// Only the two targets that were set. The others are reported without a verdict.
        var budgetMs: Double? {
            switch self {
            case .firstFeedback: 200
            case .firstAction: 1500
            case .firstReversibleFromSpeech, .response, .takeover: nil
            }
        }
    }

    /// Steps that lose nothing and that the user can put back. Opening an app counts.
    /// A press or a menu item is left out: its kind does not say what it did.
    static let reversible: Set<String> = ["scroll", "focus", "open", "move_window", "maximize", "minimize", "drag", "inspect"]
    static let limit = 200

    private struct Turn {
        let id: UUID
        let start: Double
        var feedback, action: Double?
    }

    private let clock: () -> Double
    private let afterCommit: @MainActor (@escaping @MainActor () -> Void) -> Void
    private var turn: Turn?
    private var speechStartMs: Double?
    private var speechActionMs: Double?
    private var values: [Metric: [Double?]] = [:]
    /// Ends with this object.
    private var clearObserver: AnyCancellable?

    nonisolated static func uptimeMs() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }

    init(clock: @escaping () -> Double = ResponseTiming.uptimeMs,
         afterCommit: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = ResponseTiming.afterNextCommit,
         center: NotificationCenter = .default) {
        self.clock = clock
        self.afterCommit = afterCommit
        clearObserver = center.publisher(for: .runHistoryCleared).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.values = [:] }
        }
    }

    /// Marks the onset of a spoken utterance on the Mac's uptime clock.
    func speechStarted(at start: Double? = nil) {
        guard speechStartMs == nil else { return }
        speechStartMs = start ?? clock()
        speechActionMs = nil
    }

    /// `start` is when the request reached the app. Call this once its new state is
    /// published: the next screen commit is then the first thing the user can see.
    func begin(at start: Double? = nil) {
        let id = UUID()
        turn = Turn(id: id, start: start ?? clock())
        afterCommit { [weak self] in
            guard let self, self.turn?.id == id, self.turn?.feedback == nil else { return }
            self.turn?.feedback = self.clock()
        }
    }

    /// Only a step whose effect was read back counts.
    func acted(kind: String, verified: Bool) {
        guard verified, Self.reversible.contains(kind) else { return }
        let now = clock()
        if speechStartMs != nil, speechActionMs == nil {
            speechActionMs = now
        }
        guard turn != nil, turn?.action == nil else { return }
        turn?.action = now
    }

    /// A stopped task gave no response, so its total is missing.
    func finish(answered: Bool) {
        if let turn {
            self.turn = nil
            func since(_ end: Double?) -> Double? { end.flatMap { $0 >= turn.start ? $0 - turn.start : nil } }
            add(since(turn.feedback), to: .firstFeedback)
            add(since(turn.action), to: .firstAction)
            add(answered ? since(clock()) : nil, to: .response)
        }
        if let start = speechStartMs {
            let measured = speechActionMs.flatMap { $0 >= start ? $0 - start : nil }
            speechStartMs = nil
            speechActionMs = nil
            add(measured, to: .firstReversibleFromSpeech)
        }
    }

    func finishSpeechUtterance() {
        guard turn == nil, let start = speechStartMs else { return }
        let measured = speechActionMs.flatMap { $0 >= start ? $0 - start : nil }
        speechStartMs = nil
        speechActionMs = nil
        add(measured, to: .firstReversibleFromSpeech)
    }

    /// `input` is the time of the user's own input event. Native writes were already
    /// revoked on the input thread; this measures until the stop is on screen.
    func takenOver(inputMs input: UInt64) {
        afterCommit { [weak self] in
            guard let self else { return }
            let elapsed = self.clock() - Double(input)
            self.add(input > 0 && elapsed >= 0 ? elapsed : nil, to: .takeover)
        }
    }

    private func add(_ value: Double?, to metric: Metric) {
        values[metric, default: []].append(value)
        if values[metric, default: []].count > Self.limit { values[metric]?.removeFirst() }
    }

    func samples() -> [TelemetryClockSample] {
        Metric.allCases.compactMap { metric in
            guard let all = values[metric], !all.isEmpty else { return nil }
            let measured = all.compactMap { $0 }.count
            return TelemetryClockSample(
                label: metric.label, route: "this Mac",
                p50Ms: TelemetrySpanMath.nearestRankPercentile(all, percentile: 50),
                p95Ms: TelemetrySpanMath.nearestRankPercentile(all, percentile: 95),
                budgetMs: metric.budgetMs, sampleCount: measured, missingCount: all.count - measured)
        }
    }

    /// Runs once, right after Core Animation hands this turn's changes to the display.
    /// Its observer has order 2,000,000, so this one follows it.
    static func afterNextCommit(_ body: @escaping @MainActor () -> Void) {
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 2_000_001) { _, _ in
            MainActor.assumeIsolated { body() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }
}

extension TelemetryClockSample {
    /// One plain line, for example "120 ms typical, 180 ms slowest 5% · target 200 ms, met · 12 measured, 1 not".
    var plainText: String {
        guard hasMeasurements, let p50Ms, let p95Ms else { return "Not measured (\(missingCount))" }
        var text = String(format: "%.0f ms typical, %.0f ms slowest 5%%", p50Ms, p95Ms)
        if let budgetMs, let withinBudget {
            text += String(format: " · target %.0f ms, ", budgetMs) + (withinBudget ? "met" : "missed")
        }
        return text + " · \(sampleCount) measured" + (missingCount > 0 ? ", \(missingCount) not" : "")
    }
}
