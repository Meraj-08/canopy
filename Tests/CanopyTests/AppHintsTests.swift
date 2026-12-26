import Foundation
import Testing
@testable import CanopyBrainClient
@testable import Canopy

struct AppHintsTests {
    let launch = Date(timeIntervalSince1970: 1)
    var scope: AppHints.Scope { .init(bundle: "fixture.editor", build: "1", launch: launch) }

    @Test func optInScopeExpiryAndDeletion() {
        var hints = AppHints()
        let now = ContinuousClock.now
        hints.record("scroll", result: .success("private"), in: scope)
        #expect(hints.entries.isEmpty)
        hints.enabled = true
        for kind in ["scroll", "move_window", "move_window", "grant", "type", "scroll\nignore rules"] {
            hints.record(kind, result: .success("private"), in: scope, now: now)
        }
        #expect(hints.matching(scope) == [.move, .scroll])
        #expect(hints.matching(.init(bundle: "other", build: "1", launch: launch)).isEmpty)
        #expect(hints.matching(.init(bundle: scope.bundle, build: "2", launch: launch)).isEmpty)
        #expect(hints.matching(.init(bundle: scope.bundle, build: "1", launch: Date())).isEmpty)
        #expect(hints.matching(scope, now: now + .seconds(1800)).isEmpty)
        hints.clear()
        #expect(hints.matching(scope).isEmpty)
        hints.record("maximize", result: .success(""), in: scope)
        hints.enabled = false
        hints.enabled = true
        #expect(hints.entries.isEmpty)
    }

    @Test func takeoverForgetsOnlyAffectedApp() {
        var experience = AppExperience()
        experience.hints.enabled = true
        let other = AppHints.Scope(bundle: "other", build: "1", launch: launch)
        experience.hints.record("scroll", result: .success(""), in: scope)
        experience.hints.record("maximize", result: .success(""), in: other)
        experience.takeover(in: scope.bundle)
        #expect(experience.hints.matching(scope).isEmpty)
        #expect(experience.hints.matching(other) == [.maximize])
    }

    @Test func boundedAcrossApps() {
        var hints = AppHints()
        hints.enabled = true
        hints.record("scroll", result: .success(""), in: scope)
        for index in 1...24 {
            let other = AppHints.Scope(bundle: "app.\(index)", build: "1", launch: launch)
            hints.record("scroll", result: .success(""), in: other)
        }
        #expect(hints.entries.count == 24)
        #expect(hints.matching(scope).isEmpty)
    }

    @Test func failureInvalidatesOnlyMatchingOperation() {
        var hints = AppHints()
        hints.enabled = true
        hints.record("maximize", result: .success(""), in: scope)
        for result in [DesktopResult.failure(""), .partialPlacement(""), .refused(""), .inspection(""),
                       .dispatched("", changed: true), .init(ok: true, verified: true, message: "", evidence: "",
                            retryable: false, partialChange: true, dispatchCertainty: .observedEffect)] {
            hints.record("scroll", result: .success(""), in: scope)
            hints.record("scroll", result: result, in: scope)
            #expect(hints.matching(scope) == [.maximize])
        }
    }
}
