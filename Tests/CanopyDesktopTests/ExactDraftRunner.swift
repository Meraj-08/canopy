import Foundation
@testable import CanopyDesktop

/// Single-attempt evaluation runner (test-target only; never bundled in Canopy.app)
/// that requires exact, foreground-focused TextEdit readback and fails closed on
/// trust loss, ambiguity, foreground drift, or replay.
@MainActor
final class ExactDraftRunner {
    enum Refusal: Error, Equatable, Sendable {
        case repeated, untrusted, unverified
    }

    typealias Proof = (verified: Bool, outcome: DraftDeliveryDiagnostics.Outcome?)

    struct RunTelemetry: Equatable, Sendable {
        let succeeded: Bool
        let observations: Int
        let finalOutcome: DraftDeliveryDiagnostics.Outcome?
        let refusal: Refusal?
        let draftError: DraftError?
        let prepareMs: Double?
        let openMs: Double?
        let verifyMs: Double?
        let totalMs: Double
        let wrongTargetObserved: Bool
        let duplicateAttempted: Bool
    }

    private var attempted = false

    init() {}

    static func startupForeground<App: Equatable>(
        _ current: App?,
        previous: App?,
        isTextEdit: (App) -> Bool
    ) -> Bool {
        guard let current else { return false }
        // TextEdit may have come forward since the first sample. Only the
        // next production read can prove the expected instance and document.
        return current == previous || isTextEdit(current)
    }

    /// A replay must fail before even the trust callback runs.
    func refusesReplayWithoutCallbacks() async -> Bool {
        var called = false
        do {
            try await run(
                trusted: { called = true; return false },
                prepare: { called = true },
                open: { called = true },
                pause: { _ in called = true },
                verify: { called = true; return (false, nil) }
            )
        } catch Refusal.repeated {
            return !called
        } catch {
            return false
        }
        return false
    }

    func run(
        trusted: () -> Bool,
        prepare: () throws -> Void,
        open: () async throws -> Void,
        pause: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        verify: () async throws -> Proof
    ) async throws {
        guard !attempted else { throw Refusal.repeated }
        attempted = true
        func check() throws {
            try Task.checkCancellation()
            guard trusted() else { throw Refusal.untrusted }
        }
        try check()
        try prepare()
        try check()
        try await open()
        var acquiredForeground = false
        for observation in 1...30 {
            try check()
            let proof = try await verify()
            try check()
            if proof.verified && proof.outcome == .editorExact { return }
            guard !proof.verified, observation < 30 else { throw Refusal.unverified }
            switch proof.outcome {
            case .beforeReadback(.missingForeground), .beforeReadback(.otherApp):
                guard !acquiredForeground else { throw Refusal.unverified }
            case .awaitingWindow:
                acquiredForeground = true
            default:
                throw Refusal.unverified
            }
            try await pause(.milliseconds(100))
        }
        throw Refusal.unverified
    }

    /// Executes `run(...)` while recording monotonic phase durations and final outcome
    /// without altering any safety or trust boundary check.
    func runWithTelemetry(
        trusted: () -> Bool,
        prepare: () throws -> Void,
        open: () async throws -> Void,
        pause: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        verify: () async throws -> Proof
    ) async throws -> RunTelemetry {
        let start = ContinuousClock.now
        var prepareMs: Double?
        var openMs: Double?
        var verifyMs: Double?
        var observations = 0
        var lastOutcome: DraftDeliveryDiagnostics.Outcome?
        var wrongTarget = false

        func elapsedMs(since mark: ContinuousClock.Instant) -> Double {
            let duration = mark.duration(to: .now)
            let seconds = Double(duration.components.seconds)
            let attoseconds = Double(duration.components.attoseconds)
            return max(0.0, (seconds + attoseconds / 1e18) * 1000.0)
        }

        do {
            try await run(
                trusted: trusted,
                prepare: {
                    let t0 = ContinuousClock.now
                    try prepare()
                    prepareMs = elapsedMs(since: t0)
                },
                open: {
                    let t0 = ContinuousClock.now
                    try await open()
                    openMs = elapsedMs(since: t0)
                },
                pause: pause,
                verify: {
                    let t0 = ContinuousClock.now
                    observations += 1
                    let proof = try await verify()
                    verifyMs = (verifyMs ?? 0.0) + elapsedMs(since: t0)
                    lastOutcome = proof.outcome
                    if Self.isWrongTarget(proof.outcome) {
                        wrongTarget = true
                    }
                    return proof
                }
            )
            return RunTelemetry(
                succeeded: true,
                observations: observations,
                finalOutcome: lastOutcome,
                refusal: nil,
                draftError: nil,
                prepareMs: prepareMs,
                openMs: openMs,
                verifyMs: verifyMs,
                totalMs: elapsedMs(since: start),
                wrongTargetObserved: wrongTarget,
                duplicateAttempted: false
            )
        } catch let refusal as Refusal {
            return RunTelemetry(
                succeeded: false,
                observations: observations,
                finalOutcome: lastOutcome,
                refusal: refusal,
                draftError: nil,
                prepareMs: prepareMs,
                openMs: openMs,
                verifyMs: verifyMs,
                totalMs: elapsedMs(since: start),
                wrongTargetObserved: wrongTarget,
                duplicateAttempted: refusal == .repeated
            )
        } catch let draftError as DraftError {
            return RunTelemetry(
                succeeded: false,
                observations: observations,
                finalOutcome: lastOutcome,
                refusal: nil,
                draftError: draftError,
                prepareMs: prepareMs,
                openMs: openMs,
                verifyMs: verifyMs,
                totalMs: elapsedMs(since: start),
                wrongTargetObserved: wrongTarget,
                duplicateAttempted: draftError == .repeated
            )
        }
    }

    static func isWrongTarget(_ outcome: DraftDeliveryDiagnostics.Outcome?) -> Bool {
        switch outcome {
        case .beforeReadback(.differentTextEdit),
             .lostDuringReadback(.differentTextEdit),
             .lostDuringReadback(.otherApp):
            return true
        default:
            return false
        }
    }
}
