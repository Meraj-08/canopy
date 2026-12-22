import SwiftUI
import Foundation
import Testing
@testable import Canopy
@testable import CanopyBrainClient

@MainActor
struct OnlineConsentHostTests {
    private let model = PlannerModelSelection(routeID: "openai", modelID: "fixture")

    private func fixture(_ body: @MainActor (LiveSessionController, URL) async throws -> Void) async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = URL.temporaryDirectory.appending(path: name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        defaults.set(false, forKey: "canopy.localOnly")
        let session = LiveSessionController(defaults: defaults, foreground: { nil }, conversations: ConversationStore(inMemory: true))
        session.persistPlannerModel(model)
        let store = try #require(session.keychain as? InMemorySecretStore)
        try store.setSecret("synthetic", for: "OPENAI_API_KEY")
        try store.setSecret("unrelated", for: "GEMINI_API_KEY")
        let helper = root.appending(path: ".venv/bin/python3")
        try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"""
        #!/bin/sh
        [ "$*" = "-m canopy_brain.connection_reply" ] || exit 1
        [ "$OPENAI_API_KEY:$GEMINI_API_KEY" = "synthetic:" ] || exit 2
        echo launched >> launches
        /bin/cat > input
        if [ -f delay ]; then /bin/sleep 1; fi
        /usr/bin/sed 's/^{/{"schema_version":1,"code":"answered",/' input
        """#.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        try await body(session, root)
    }

    private func grant(_ session: LiveSessionController, _ root: URL, billing: Bool = true) -> OnlineModelCheck {
        OnlineModelCheck(root: root, session: session, consent: ModelReplyConsent(model: model, recipient: "OpenAI",
            useApproved: true, sharingApproved: true, billingApproved: billing, maxSpendUSD: 1), remainingUSD: 1)
    }

    @Test func sameApprovalCannotReadOrLaunchTwice() async throws {
        try await fixture { session, root in
            let store = try #require(session.keychain as? InMemorySecretStore)
            let approved = grant(session, root)
            let id = UUID()
            let reads = store.readCount
            let proof = try await approved.check(model, id: id, for: session)
            #expect(proof.sessionID == id && proof.model == model)
            #expect(store.readCount == reads + 1)
            await #expect(throws: CancellationError.self) {
                _ = try await approved.check(model, id: id, for: session)
            }
            #expect(store.readCount == reads + 1)
            let launches = try String(contentsOf: root.appending(path: "launches"), encoding: .utf8)
            #expect(launches == "launched\n")
        }
    }

    @Test func settingsScreenUsesExactChoiceAndRejectsStaleWrites() async throws {
        try await fixture { session, root in
            let row = ModelRow(id: model.providerSpec, name: "fixture", company: "OpenAI", state: .keySaved)
            var value = SettingsContent(version: "1", shortcuts: [], language: .india, whisperSize: "", keyCompanies: [])
            value.discovery = .results([row])
            value.localOnly = false
            value.active = row
            value.eligible = [row.id]
            let host = SettingsConsentHost(session: session)
            var accepted = false
            @MainActor func screen() -> SettingsScreen {
                host.screen(content: Binding(get: { value }, set: { value = $0 }),
                    send: { _ in Issue.record("Unexpected forwarding") }, saveKey: { _, _ in },
                    approval: { _ in grant(session, root) }, completed: { accepted = $0 })
            }
            let use = SettingsRequest.use(row, shareText: true, creditNotice: nil)
            screen().send(use)
            let cancelled = host.pending
            host.dismiss()
            await cancelled?.value
            #expect(!accepted && session.activeTextChoice == nil)
            #expect(!FileManager.default.fileExists(atPath: root.appending(path: "launches").path))
            screen().send(use)
            await host.pending?.value
            #expect(accepted && session.taskTextPermission != nil)
            let current = screen()
            #expect(current.content.shareText == ["OpenAI"] && current.content.sharePictures.isEmpty)
            current.content.shareText = []
            #expect(session.taskTextPermission == nil)
            current.content.shareText = ["OpenAI"]
            #expect(session.taskTextPermission == nil)
            screen().content.shareText = ["OpenAI"]
            #expect(session.taskTextPermission != nil)
            let stale = screen()
            session.persistPlannerModel(.init(routeID: "openai", modelID: "other"))
            stale.content.shareText = ["OpenAI"]
            #expect(session.activeTextChoice == nil)
            host.dismiss()
        }
    }

    @Test func settingsRejectsRowChangeDuringReply() async throws {
        try await fixture { session, root in
            let row = ModelRow(id: model.providerSpec, name: "fixture", company: "OpenAI", state: .keySaved)
            var value = SettingsContent(version: "1", shortcuts: [], language: .india, whisperSize: "", keyCompanies: [])
            value.discovery = .results([row])
            value.localOnly = false
            value.active = row
            value.eligible = [row.id]
            let host = SettingsConsentHost(session: session)
            var result: Bool?
            let screen = host.screen(content: Binding(get: { value }, set: { value = $0 }),
                send: { _ in Issue.record("Unexpected forwarding") }, saveKey: { _, _ in },
                approval: { _ in grant(session, root) }, completed: { result = $0 })
            try Data().write(to: root.appending(path: "delay"))
            screen.send(.use(row, shareText: true, creditNotice: nil))
            let input = root.appending(path: "input")
            for _ in 0..<100 where !FileManager.default.fileExists(atPath: input.path) {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(FileManager.default.fileExists(atPath: input.path))
            value.active = ModelRow(id: "openai:other", name: "other", company: "OpenAI", state: .keySaved)
            await host.pending?.value
            #expect(result == false && session.activeTextChoice == nil)
        }
    }

    @Test func settingsProjectsOnlyActiveModel() async throws {
        try await fixture { session, root in
            let row = ModelRow(id: model.providerSpec, name: "fixture", company: "OpenAI", state: .keySaved)
            var content = SettingsContent(version: "1", shortcuts: [], language: .india, whisperSize: "", keyCompanies: [])
            content.discovery = .results([row])
            content.localOnly = false
            content.active = row
            content.eligible = [row.id]
            let host = SettingsTextConsent(session: session)
            let request = SettingsRequest.use(row, shareText: true, creditNotice: nil)
            host.project(into: &content)
            #expect(content.shareText.isEmpty)
            let approved = try await host.use(request, in: content) { grant(session, root) }
            #expect(approved)
            let current = SettingsTextConsent(session: session)
            current.project(into: &content)
            #expect(content.shareText == ["OpenAI"] && content.sharePictures.isEmpty)
            content.shareText = []
            current.applyPrivacy(&content)
            #expect(session.activeTextChoice?.sendNamesAndText == false)
            content.shareText = ["OpenAI"]
            current.applyPrivacy(&content)
            #expect(content.shareText.isEmpty)
            let stale = SettingsTextConsent(session: session)
            session.persistPlannerModel(.init(routeID: "openai", modelID: "other"))
            content.shareText = ["OpenAI"]
            stale.applyPrivacy(&content)
            #expect(content.shareText.isEmpty && session.activeTextChoice == nil)
        }
    }

    @Test(arguments: [false, true])
    func onboardingUsesFixedReply(text: Bool) async throws {
        try await fixture { session, root in
            var state = OnboardingState()
            state.next()
            let launch = OnboardingLaunch(state: state, session: session) {
                PermissionSnapshot(screenRecording: false, accessibility: false, microphone: false,
                                   inputMonitoring: false, camera: false)
            }
            launch.lookup = { account, credits in
                #expect(account == nil && credits == nil)
                let data = #"{"schema_version":1,"state":"no_model","connections":[{"route_id":"openai-api","name":"OpenAI","recipient":"OpenAI","local":false,"key_stored":true,"usable":false,"code":"key_unverified","detail":"Key saved","models":["fixture"]}]}"#
                let request = ConnectionRequest(check_online: nil, managed_billing: false,
                    stored_keys: ["openai-api": true], verified_local: [:])
                return try ModelConnectionReport(data: Data(data.utf8), request: request, answered: nil)
            }
            launch.checkReply = { selected, id, credits in
                #expect(!credits)
                return try await grant(session, root).check(selected, id: id, for: session)
            }
            launch.discover()
            await launch.scan?.value
            let input = root.appending(path: "input")
            #expect(!FileManager.default.fileExists(atPath: input.path))
            launch.send(.choose("openai-api"))
            launch.send(.use("openai-api", sendNamesAndText: text))
            await launch.scan?.value
            #expect(launch.screen.task.hasModel && session.activeTextChoice?.sendNamesAndText == text)
            let wire = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: input)) as? [String: Any])
            #expect(Set(wire.keys) == ["model", "session_id", "request_id", "consent", "local_only", "verified_local"])
            let consent = try #require(wire["consent"] as? [String: Any])
            #expect(Set(consent.keys) == ["model", "recipient", "use", "sharing", "billing", "max_usd"])
            #expect(consent["sharing"] as? Bool == true)
            launch.dismiss()
        }
    }

    @Test func changingModelCancelsRunningCheck() async throws {
        try await fixture { session, root in
            try Data().write(to: root.appending(path: "delay"))
            let approved = grant(session, root)
            let job = Task { try await approved.check(model, id: UUID(), for: session) }
            defer { job.cancel() }
            let marker = root.appending(path: "input")
            for _ in 0..<100 {
                if FileManager.default.fileExists(atPath: marker.path) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(FileManager.default.fileExists(atPath: marker.path))
            let running = try #require(session.pendingReply)
            session.persistPlannerModel(.init(routeID: "openai", modelID: "other"))
            #expect(running.isCancelled)
            await #expect(throws: (any Error).self) { _ = try await job.value }
            #expect(session.activeTextChoice == nil && session.pendingReply == nil)
        }
    }

    @Test func invalidOrStaleGrantDoesNotLaunch() async throws {
        try await fixture { session, root in
            let limited = grant(session, root)
            session.defaults.set(0.25, forKey: "canopy.maxSpendUSD")
            await #expect(throws: (any Error).self) { _ = try await limited.check(model, id: UUID(), for: session) }
            session.defaults.removeObject(forKey: "canopy.maxSpendUSD")
            let denied = grant(session, root, billing: false)
            await #expect(throws: (any Error).self) { _ = try await denied.check(model, id: UUID(), for: session) }
            let stale = grant(session, root)
            session.plannerPrivacyChanged()
            await #expect(throws: (any Error).self) { _ = try await stale.check(model, id: UUID(), for: session) }
            #expect(!FileManager.default.fileExists(atPath: root.appending(path: "input").path))
        }
    }
}
