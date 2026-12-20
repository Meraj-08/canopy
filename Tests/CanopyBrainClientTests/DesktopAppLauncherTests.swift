import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor struct DesktopAppLauncherTests {
    private let bundle = "com.apple.TextEdit"

    private func sample(pid: pid_t = 7, bundle: String = "com.apple.TextEdit", terminated: Bool = false,
                        finished: Bool = true, front: pid_t = 7, frontBundle: String = "com.apple.TextEdit",
                        visible: Bool? = true, minimized: Bool? = false) -> DesktopAppLauncher.Sample {
        .init(pid: pid, bundle: bundle, terminated: terminated, finished: finished, frontPID: front,
              frontBundle: frontBundle, visibleOnSpace: visible, minimized: minimized)
    }

    @Test func requiresStableFinishedForegroundProcess() throws {
        var check = DesktopAppLauncher.Verification(expected: bundle)
        for observation in [sample(finished: false), sample(), sample(front: 4), sample()] {
            #expect(check.observe(observation, expired: false) == nil)
        }
        let result = check.observe(sample(), expired: false)
        let success = try #require(result)
        #expect(success.verified && success.ok)
        #expect(success.evidence.contains(bundle))
        #expect(success.evidence.contains("current Space=visible, minimized=no"))
    }

    @Test func rejectsMismatchedOrReplacedProcessAndTermination() throws {
        for observation in [sample(bundle: "other"), sample(frontBundle: "other"),
                            sample(pid: 9, front: 9), sample(terminated: true)] {
            var check = DesktopAppLauncher.Verification(expected: bundle)
            #expect(check.observe(sample(), expired: false) == nil)
            let result = check.observe(observation, expired: false)
            let failure = try #require(result)
            #expect(!failure.ok && !failure.verified)
            #expect(failure.message.contains(observation.terminated ? "terminated" : "mismatch"))
        }
    }

    @Test func neverConfusesMinimizedAndUnavailableSpaceWithReadiness() throws {
        for observation in [sample(visible: false, minimized: true), sample(visible: nil, minimized: nil),
                            sample(visible: false), sample(minimized: true)] {
            var check = DesktopAppLauncher.Verification(expected: bundle)
            #expect(check.observe(observation, expired: false) == nil)
            #expect(check.observe(observation, expired: false) == nil)
            let result = check.observe(sample(), expired: true)
            let failure = try #require(result)
            #expect(!failure.verified && failure.message.contains(observation.evidence))
        }
    }

    @Test func timeoutIncludesPendingWorkspaceCompletion() throws {
        var check = DesktopAppLauncher.Verification(expected: bundle)
        #expect(check.observe(nil, expired: false) == nil)
        let result = check.observe(nil, expired: true)
        let failure = try #require(result)
        #expect(!failure.ok && failure.message.contains("timed out"))
        #expect(failure.message.contains("launch pending"))
    }
}
