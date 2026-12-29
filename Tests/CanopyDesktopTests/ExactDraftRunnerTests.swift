import AppKit
import ApplicationServices
import Foundation
import Testing
@testable import CanopyDesktop

@MainActor
struct ExactDraftRunnerTests {
    // Separate opt-in so the ordinary delivery test cannot also open a draft.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_EXACT_DRAFT_TEST"] == "1" &&
                       ProcessInfo.processInfo.environment["CANOPY_DOCUMENT_TEST"] != "1"))
    func realExactDraft() async throws {
        let session = DocumentSession()
        let start = ContinuousClock.now
        var checks = 0, trusted = false, opened = false
        var previous: NSRunningApplication?
        var sawTextEdit = false
        defer {
            print(session.deliverySummary)
            print("Trust checks", checks, "trusted", trusted, "prepared", session.filename != nil,
                  "opened", opened, "elapsed", start.duration(to: .now))
        }
        func checkTrust() -> Bool {
            checks += 1
            trusted = AXIsProcessTrusted()
            return trusted
        }
        try await ExactDraftRunner().run(trusted: checkTrust, prepare: {
            try session.prepare(text: "Canopy live draft verification\nनमस्ते\n")
        }, open: {
            previous = NSWorkspace.shared.frontmostApplication
            try await session.open()
            opened = true
            try Task.checkCancellation()
            guard checkTrust() else { throw ExactDraftRunner.Refusal.untrusted }
            try await Task.sleep(for: .milliseconds(1500))
        }, verify: {
            let verified = try await session.verified()
            if sawTextEdit, case .beforeReadback = session.deliveryOutcome {
                throw ExactDraftRunner.Refusal.unverified
            }
            if session.deliveryOutcome == .beforeReadback(.otherApp) {
                let current = NSWorkspace.shared.frontmostApplication
                guard ExactDraftRunner.startupForeground(
                    current,
                    previous: previous,
                    isTextEdit: { $0.bundleIdentifier == MacApp.textEdit.bundle }
                ) else {
                    throw ExactDraftRunner.Refusal.unverified
                }
                sawTextEdit = current?.bundleIdentifier == MacApp.textEdit.bundle
            }
            return (verified, session.deliveryOutcome)
        })
    }

    @Test func foregroundTransition() {
        func accepted(_ current: Int?, previous: Int? = 1) -> Bool {
            ExactDraftRunner.startupForeground(current, previous: previous, isTextEdit: { $0 == 2 })
        }
        #expect(accepted(1))
        #expect(accepted(2))
        #expect(accepted(2, previous: nil))
        #expect(!accepted(3))
        #expect(!accepted(nil))
        #expect(!accepted(nil, previous: nil))
    }

    @Test(arguments: [0, 1, 2, 3])
    func trustLossStopsAtBoundary(_ allowedChecks: Int) async throws {
        var checks = 0
        var steps = [String]()
        let runner = ExactDraftRunner()
        await #expect(throws: ExactDraftRunner.Refusal.untrusted) {
            try await runner.run(trusted: {
                defer { checks += 1 }
                return checks < allowedChecks
            }, prepare: { steps.append("prepare") }, open: { steps.append("open") }, verify: {
                steps.append("verify")
                return (true, .editorExact)
            })
        }
        #expect(checks == allowedChecks + 1)
        #expect(steps == Array(["prepare", "open", "verify"].prefix(allowedChecks)))
        await #expect(throws: ExactDraftRunner.Refusal.repeated) {
            try await runner.run(trusted: { true }, prepare: { Issue.record("replayed") },
                                 open: {}, verify: { (true, .editorExact) })
        }
    }

    enum Scenario: CaseIterable {
        case exact, diskOnly, missing, falseSuccess, wrongInstance, changedInstance, unavailable, unicode
    }

    @Test(arguments: Scenario.allCases)
    func requiresFocusedExactReadback(_ scenario: Scenario) async throws {
        let session = DocumentSession(support: URL(fileURLWithPath: "/unused"))
        var diagnostics = DraftDeliveryDiagnostics()
        var steps = [String]()
        let expected = "नमस्ते 👋 a\u{301}\u{327}\n"
        let reordered = "नमस्ते 👋 a\u{327}\u{301}\n"
        #expect(expected == reordered)
        #expect(Data(expected.utf8) != Data(reordered.utf8))
        func current(after: Bool) -> Bool {
            let changed = after ? scenario == .changedInstance : scenario == .wrongInstance
            return diagnostics.checkForeground(editor: 1, terminated: false, frontmost: changed ? 2 : 1,
                                               afterReadback: after, isTextEdit: { _ in true })
        }
        func attempt() async throws {
            try await ExactDraftRunner().run(trusted: { true }, prepare: { steps.append("prepare") },
                                             open: { steps.append("open") }, verify: {
                steps.append("verify")
                guard current(after: false) else { return (false, diagnostics.lastOutcome) }
                if scenario == .diskOnly { return (true, .diskAndForegroundOnly) }
                if scenario == .missing { return (true, nil) }
                if scenario == .falseSuccess { return (false, .editorExact) }
                steps.append("read")
                let text = scenario == .unicode ? reordered : expected
                let result = scenario == .unavailable ? DraftEditorReadback.unavailable :
                    DraftEditorReadback.compare(text, expected: Data(expected.utf8))
                guard current(after: true) else { return (false, diagnostics.lastOutcome) }
                let verified = try session.acceptEditorReadback(result)
                return (verified, session.deliveryOutcome)
            })
        }
        switch scenario {
        case .exact:
            try await attempt()
            #expect(session.deliveryOutcome == .editorExact)
        case .unicode:
            await #expect(throws: DraftError.editorChanged) { try await attempt() }
            #expect(session.deliveryOutcome == .editorChanged)
        default:
            await #expect(throws: ExactDraftRunner.Refusal.unverified) { try await attempt() }
        }
        if scenario == .wrongInstance { #expect(diagnostics.lastOutcome == .beforeReadback(.differentTextEdit)) }
        if scenario == .changedInstance { #expect(diagnostics.lastOutcome == .lostDuringReadback(.differentTextEdit)) }
        if scenario == .unavailable { #expect(session.deliveryOutcome == .readbackUnavailable) }
        let reads = [Scenario.exact, .unicode, .changedInstance, .unavailable].contains(scenario)
        #expect(steps == ["prepare", "open", "verify"] + (reads ? ["read"] : []))
        #expect(session.filename == nil)
    }

    @Test func telemetryTracksPhasesWrongTargetAndDuplicates() async throws {
        let runner = ExactDraftRunner()
        let ok = try await runner.runWithTelemetry(
            trusted: { true },
            prepare: {},
            open: {},
            pause: { _ in },
            verify: { (true, .editorExact) }
        )
        #expect(ok.succeeded)
        #expect(ok.observations == 1)
        #expect(ok.finalOutcome == .editorExact)
        #expect(!ok.wrongTargetObserved)
        #expect(!ok.duplicateAttempted)
        #expect(ok.prepareMs != nil && ok.openMs != nil && ok.verifyMs != nil)

        let replay = try await runner.runWithTelemetry(
            trusted: { true },
            prepare: {},
            open: {},
            pause: { _ in },
            verify: { (true, .editorExact) }
        )
        #expect(!replay.succeeded)
        #expect(replay.refusal == .repeated)
        #expect(replay.duplicateAttempted)

        let wrongRunner = ExactDraftRunner()
        let wrong = try await wrongRunner.runWithTelemetry(
            trusted: { true },
            prepare: {},
            open: {},
            pause: { _ in },
            verify: { (false, .beforeReadback(.differentTextEdit)) }
        )
        #expect(!wrong.succeeded)
        #expect(wrong.refusal == .unverified)
        #expect(wrong.wrongTargetObserved)
    }
}

extension ExactDraftRunnerTests {
    enum Readiness: CaseIterable {
        case lastSuccess, exhausted, cancelledBetween, cancelledDuring, trustBetween, trustDuring
        case lostForeground, ambiguous, editorChanged, diskChanged, diskOnly, truncated
    }

    @Test(arguments: Readiness.allCases)
    func boundedReadiness(_ mode: Readiness) async throws {
        let runner = ExactDraftRunner()
        var prepared = 0, opened = 0, observations = 0
        var delays = [Duration]()
        var trusted = true
        var diagnostics = DraftDeliveryDiagnostics()
        if mode == .truncated {
            for _ in 0..<29 { diagnostics.record(.readbackUnavailable) }
        }
        let task = Task { @MainActor in
            try await runner.run(trusted: { trusted }, prepare: { prepared += 1 }, open: { opened += 1 },
                                 pause: { duration in
                delays.append(duration)
                if mode == .cancelledBetween { withUnsafeCurrentTask { $0?.cancel() } }
                if mode == .trustBetween { trusted = false }
            }, verify: {
                observations += 1
                if observations == 1 || mode == .exhausted || (mode == .lastSuccess && observations < 30) {
                    diagnostics.record(.beforeReadback(.missingForeground))
                    return (false, diagnostics.lastOutcome)
                }
                switch mode {
                case .cancelledDuring: withUnsafeCurrentTask { $0?.cancel() }
                case .trustDuring: trusted = false
                case .lostForeground: return (false, .lostDuringReadback(.missingForeground))
                case .ambiguous: return (false, .readbackUnavailable)
                case .editorChanged: throw DraftError.editorChanged
                case .diskChanged: throw DraftError.changed
                case .diskOnly: return (true, .diskAndForegroundOnly)
                default: break
                }
                diagnostics.record(.editorExact)
                return (true, diagnostics.lastOutcome)
            })
        }
        switch mode {
        case .lastSuccess:
            try await task.value
            #expect(diagnostics.lastOutcome == .editorExact)
        case .cancelledBetween, .cancelledDuring:
            await #expect(throws: CancellationError.self) { try await task.value }
        case .trustBetween, .trustDuring:
            await #expect(throws: ExactDraftRunner.Refusal.untrusted) { try await task.value }
        case .editorChanged:
            await #expect(throws: DraftError.editorChanged) { try await task.value }
        case .diskChanged:
            await #expect(throws: DraftError.changed) { try await task.value }
        default:
            await #expect(throws: ExactDraftRunner.Refusal.unverified) { try await task.value }
        }
        if mode == .truncated { #expect(diagnostics.lastOutcome == nil) }
        let atLimit = mode == .lastSuccess || mode == .exhausted
        let between = mode == .cancelledBetween || mode == .trustBetween
        #expect(observations == (atLimit ? 30 : between ? 1 : 2))
        #expect(delays == Array(repeating: Duration.milliseconds(100), count: atLimit ? 29 : 1))
        await #expect(throws: ExactDraftRunner.Refusal.repeated) {
            try await runner.run(trusted: { true }, prepare: { prepared += 1 }, open: { opened += 1 },
                                 verify: { (true, .editorExact) })
        }
        #expect(prepared == 1 && opened == 1)
    }
}

extension ExactDraftRunnerTests {
    enum Startup: CaseIterable {
        case previous, window, both, exhaustedWindow, lost, otherAfterAcquisition, wrongEditor, terminated
    }

    @Test(arguments: Startup.allCases)
    func startupSequence(_ mode: Startup) async throws {
        typealias Outcome = DraftDeliveryDiagnostics.Outcome
        let previous = Outcome.beforeReadback(.otherApp)
        let sequence: [Outcome]
        switch mode {
        case .previous: sequence = [previous, .editorExact]
        case .window: sequence = [.awaitingWindow, .editorExact]
        case .both: sequence = [previous, .awaitingWindow, .editorExact]
        case .exhaustedWindow: sequence = Array(repeating: .awaitingWindow, count: 30)
        case .lost: sequence = [.awaitingWindow, .beforeReadback(.missingForeground)]
        case .otherAfterAcquisition: sequence = [.awaitingWindow, previous]
        case .wrongEditor: sequence = [previous, .beforeReadback(.differentTextEdit)]
        case .terminated: sequence = [.awaitingWindow, .beforeReadback(.terminated)]
        }
        let session = DocumentSession(support: URL(fileURLWithPath: "/unused"))
        var observations = 0, waits = 0, opens = 0, preparations = 0
        func attempt() async throws {
            try await ExactDraftRunner().run(trusted: { true }, prepare: { preparations += 1 },
                                             open: { opens += 1 }, pause: { delay in
                #expect(delay == .milliseconds(100))
                waits += 1
            }, verify: {
                try #require(observations < sequence.count)
                let next = sequence[observations]
                observations += 1
                if next == .awaitingWindow {
                    let verified = try session.acceptEditorReadback(.awaitingWindow)
                    return (verified, session.deliveryOutcome)
                }
                return (next == .editorExact, next)
            })
        }
        if sequence.last == .editorExact {
            try await attempt()
        } else {
            await #expect(throws: ExactDraftRunner.Refusal.unverified) { try await attempt() }
        }
        #expect(preparations == 1 && opens == 1)
        #expect(observations == sequence.count && waits == sequence.count - 1)
    }
}
