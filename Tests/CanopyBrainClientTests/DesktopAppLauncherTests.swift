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

extension DesktopAppLauncherTests {
    @Test func receiptRequiresVerificationAndBoundsLocalChoices() throws {
        typealias Reply = DesktopAppLauncher.OpenReply
        let app = OpenGoalReview.Installed(url: URL(filePath: "/Applications/Example.app"),
                                          bundle: "test.example", display: "Example", names: ["example"])
        #expect(Reply(requested: "Example", match: .unique(app), alreadyOpen: false) == nil)
        #expect(Reply(requested: "Example", match: .unavailable) == nil)
        for active in [false, true] {
            let receipt = try #require(Reply(requested: "EXAMPLE", match: .unique(app),
                                             alreadyOpen: active, verified: true))
            #expect(receipt.state == (active ? .alreadyOpen : .opened))
            #expect(receipt.requested == "EXAMPLE" && receipt.cameForward == true)
            #expect(receipt.bundleID == "test.example" && receipt.candidates.isEmpty)
        }
        let choices = try #require(Reply(requested: "Example", match: .ambiguous((1...8).map { "Option \($0)" })))
        #expect(choices.candidates.count == 5 && choices.state == .ambiguous)
        let missing = try #require(Reply(requested: "Other", match: .notFound))
        let data = try JSONEncoder().encode(missing)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["bundle_id"] is NSNull && json["came_forward"] is NSNull)
        #expect(json["state"] as? String == "not_found" && json["candidates"] == nil)
    }
}

extension DesktopAppLauncherTests {
    private func install(_ root: URL, file: String, name: String, bundle: String) throws {
        let contents = root.appending(path: file + ".app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": bundle, "CFBundlePackageType": "APPL",
                    "CFBundleName": name]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
    }

    private func launch(_ name: String, in root: URL, already: Bool = false,
                        frontBundle: String = "com.apple.mail", stopped: Bool = false,
                        changed: Bool = false) async throws -> DesktopResult {
        let body: [String: Any] = ["cmd_id": "open-fixture", "kind": "open", "args": ["target": name]]
        let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: body))
        let gate = LiveExecutionAuthority(mode: .drive)
        let admitted = gate.admit { { true } }
        try #require(admitted)
        let revision = try #require(gate.activeRevision)
        try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 30))
        if stopped { gate.revoke() }
        var catalog = OpenGoalReview.Catalog(roots: [root.resolvingSymlinksInPath()])
        var current = true
        let result = await DesktopAppLauncher.open(action, authority: gate, current: { current },
            lookup: { catalog.lookup($0, refresh: true) }, prepare: { _ in
                current = !changed
                return already
            }, activate: { app in
                let allowed = ["Mail": "com.apple.mail", "ZÉD Studio": "test.studio"]
                #expect(allowed[name] == app.bundle && !stopped && !changed)
                let observation = self.sample(bundle: app.bundle, frontBundle: frontBundle)
                return { observation }
            })
        return gate.endCommand(result)
    }

    @Test func plannedMailLaunchThroughNativeEntry() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try install(root, file: "Mail", name: "Mail", bundle: "com.apple.mail")
        for active in [false, true] {
            let result = try await launch("Mail", in: root, already: active)
            #expect(result.verified && result.dispatchCertainty == .observedEffect)
            #expect(result.openPID == 7)
            let wire = try #require(result.wire(id: "open-fixture")["open"] as? [String: Any])
            #expect(wire["requested"] as? String == "Mail")
            #expect(wire["state"] as? String == (active ? "already_open" : "opened"))
            #expect(wire["bundle_id"] as? String == "com.apple.mail")
            #expect(wire["came_forward"] as? Bool == true)
        }
        let drift = try await launch("Mail", in: root, frontBundle: "com.apple.Notes")
        #expect(!drift.verified && drift.open == nil && drift.dispatchCertainty == .possiblySent)
        let stopped = try await launch("Mail", in: root, stopped: true)
        #expect(!stopped.verified && stopped.dispatchCertainty == .notSent)
        let missing = try await launch("Zéd Studio", in: root)
        #expect(!missing.verified && missing.open?.state == .notFound && missing.dispatchCertainty == .notSent)
        try install(root, file: "Another", name: "Mail", bundle: "test.other")
        let ambiguous = try await launch("Mail", in: root)
        #expect(!ambiguous.verified && ambiguous.open?.state == .ambiguous && ambiguous.dispatchCertainty == .notSent)
        #expect(ambiguous.open?.candidates.count == 2)
        for answer in [missing, ambiguous] {
            let wire = answer.wire(id: "open-fixture")
            #expect(wire["retryable"] as? Bool == false)
            #expect(wire["dispatch_certainty"] as? String == "not_sent")
            #expect(wire["verified"] as? Bool == false)
            let receipt = try #require(wire["open"] as? [String: Any])
            #expect(receipt["state"] as? String == answer.open?.state.rawValue)
            #expect(receipt["candidates"] == nil && receipt["bundle_id"] is NSNull && receipt["came_forward"] is NSNull)
            let data = try JSONSerialization.data(withJSONObject: wire)
            #expect(!String(decoding: data, as: UTF8.self).contains("Another"))
        }
    }

    @Test func newlyInstalledAppRechecksSourceBeforeWriting() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try install(root, file: "Zed Studio", name: "Zed Studio", bundle: "test.studio")
        let stale = try await launch("ZÉD Studio", in: root, frontBundle: "test.studio", changed: true)
        #expect(!stale.verified && stale.dispatchCertainty == .notSent)
        let result = try await launch("ZÉD Studio", in: root, frontBundle: "test.studio")
        #expect(result.verified && result.open?.bundleID == "test.studio")
        #expect(result.open?.requested == "ZÉD Studio")
    }

    @Test func wrongMailIdentityAndExcludedAppsNeverLaunch() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try install(root, file: "Mail", name: "Mail", bundle: "test.unrelated")
        try install(root, file: "Bitwarden", name: "Ordinary", bundle: "test.fake")
        try install(root, file: "Vault", name: "Vault", bundle: "test.dashlane.helper")
        try install(root, file: "Tools", name: "Tools", bundle: "com.apple.keychainaccess")
        for name in ["Mail", "Bitwarden", "Ordinary", "Vault", "Tools"] {
            let denied = try await launch(name, in: root)
            #expect(!denied.verified && denied.dispatchCertainty == .notSent)
        }
    }
}

extension DesktopAppLauncherTests {
    @Test func copiedMailBundleIsNotSystemMail() {
        let copy = OpenGoalReview.Installed(url: URL(filePath: "/Applications/Mail.app"),
                                            bundle: "com.apple.mail", display: "Mail", names: ["mail"])
        #expect(DesktopAppLauncher.prepareLaunch(copy) == nil)
    }
}
