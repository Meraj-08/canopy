import Foundation
import Testing
@testable import Canopy
@testable import CanopyBrainClient

@MainActor
struct TaskTextConsentTests {
    let model = PlannerModelSelection(routeID: "codex-app-server", modelID: "chat")

    private func session(_ defaults: UserDefaults) -> LiveSessionController {
        LiveSessionController(defaults: defaults, foreground: { nil }, conversations: ConversationStore(inMemory: true))
    }

    private func fixture(_ body: @MainActor (OnboardingLaunch, UserDefaults) async throws -> Void) async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(false, forKey: "canopy.localOnly")
        defaults.set(true, forKey: "canopy.subscriptionAllowCloud")
        defaults.set(model.providerSpec, forKey: "canopy.preferredPlannerModel")
        var state = OnboardingState()
        state.next()
        let launch = OnboardingLaunch(state: state, session: session(defaults)) {
            PermissionSnapshot(screenRecording: false, accessibility: false, microphone: false,
                               inputMonitoring: false, camera: false)
        }
        launch.lookup = { account, credits in
            #expect(account == .codex)
            #expect(credits == nil)
            let data = #"{"schema_version":1,"state":"ready","recommended":"codex-app-server","connections":[{"route_id":"codex-app-server","name":"Codex","recipient":"OpenAI","local":false,"installed":true,"signed_in":true,"usable":true,"code":"ready","detail":"Ready","models":["chat"],"provider_spec":"codex-app-server:chat"}]}"#
            let request = ConnectionRequest(check_online: account?.rawValue, managed_billing: false,
                                            stored_keys: [:], verified_local: [:])
            return try ModelConnectionReport(data: Data(data.utf8), request: request, answered: nil)
        }
        launch.discover(account: .codex)
        await launch.scan?.value
        #expect(launch.session.activeTextChoice == nil)
        launch.send(.choose(model.routeID))
        #expect(launch.screen.models.askingChoice?.model == model.modelID)
        try await body(launch, defaults)
        launch.dismiss()
    }

    @Test(arguments: [false, true])
    func useAndReopen(enabled: Bool) async throws {
        try await fixture { launch, defaults in
            var requests: [PlannerModelSelection] = []
            launch.checkReply = { selected, id, credits in
                #expect(!credits)
                requests.append(selected)
                return ModelReplyProof(model: selected, sessionID: id)
            }
            launch.send(.use(model.routeID, sendNamesAndText: enabled))
            await launch.scan?.value
            #expect(requests == [model])
            #expect(launch.screen.task.hasModel)
            launch.session.plannerPrivacyChanged()
            launch.refresh()
            #expect(!launch.screen.task.hasModel)
            #expect(session(defaults).activeTextChoice == nil)
            launch.discover(account: .codex)
            await launch.scan?.value
            launch.send(.choose(model.routeID))
            launch.send(.use(model.routeID, sendNamesAndText: enabled))
            await launch.scan?.value
            let reopened = session(defaults)
            let saved = try #require(reopened.activeTextChoice)
            #expect(saved.company == "OpenAI" && saved.model == model && saved.sendNamesAndText == enabled)
            let revision = reopened.sharingRevision
            reopened.setTaskText(!enabled, for: saved, revision: revision)
            reopened.setTaskText(enabled, for: saved, revision: revision)
            #expect(session(defaults).activeTextChoice?.sendNamesAndText == !enabled)
            reopened.persistPlannerModel(.init(routeID: "openai", modelID: "chat"))
            reopened.persistPlannerModel(model)
            #expect(session(defaults).activeTextChoice == nil)
            #expect(defaults.object(forKey: "canopy.providerManagedPlannerModel") == nil)
            #expect(defaults.bool(forKey: "canopy.subscriptionAllowCloud"))
            #expect(!Preferences.localOnly(defaults))
        }
    }

    @Test func optingOutSurvivesFailedRecheck() async throws {
        try await fixture { launch, defaults in
            #expect(ModelTextChoice(model: model, company: "Google", sendNamesAndText: true) == nil)
            let before = defaults.dictionaryRepresentation()
            launch.checkReply = { selected, id, _ in ModelReplyProof(model: selected, sessionID: id) }
            launch.send(.use(model.routeID, sendNamesAndText: true))
            await launch.scan?.value
            #expect(launch.session.activeTextChoice?.sendNamesAndText == true)
            launch.discover(account: .codex)
            await launch.scan?.value
            launch.send(.choose(model.routeID))
            launch.checkReply = { _, _, _ in throw ModelConnectionError.helperUnavailable }
            launch.send(.use(model.routeID, sendNamesAndText: false))
            #expect(launch.session.activeTextChoice?.sendNamesAndText == false)
            await launch.scan?.value
            #expect(!launch.screen.task.hasModel)
            #expect(session(defaults).activeTextChoice?.sendNamesAndText == false)
            var after = defaults.dictionaryRepresentation()
            after.removeValue(forKey: "canopy.modelTextChoice.v1")
            #expect(NSDictionary(dictionary: before).isEqual(to: after))
        }
    }

    @Test(arguments: ["dismiss", "revoked", "provider", "wrongID", "wrongModel", "localOnly", "cancel", "status"])
    func staleOrUnavailable(reason: String) async throws {
        try await fixture { launch, defaults in
            let other = PlannerModelSelection(routeID: model.routeID, modelID: "other")
            var calls = 0
            if reason != "status" {
                launch.checkReply = { [weak launch] selected, id, _ in
                    calls += 1
                    switch reason {
                    case "dismiss": launch?.dismiss()
                    case "revoked": launch?.session.plannerPrivacyChanged()
                    case "provider":
                        launch?.session.persistPlannerModel(other)
                        launch?.session.persistPlannerModel(model)
                    case "wrongID": return ModelReplyProof(model: selected, sessionID: UUID())
                    case "wrongModel": return ModelReplyProof(model: other, sessionID: id)
                    default: Issue.record("Unexpected reply check")
                    }
                    return ModelReplyProof(model: selected, sessionID: id)
                }
            }
            if reason == "localOnly" { defaults.set(true, forKey: "canopy.localOnly") }
            if reason == "cancel" { launch.send(.cancelUse) }
            launch.send(.use(model.routeID, sendNamesAndText: true))
            await launch.scan?.value
            #expect(calls == (["localOnly", "cancel", "status"].contains(reason) ? 0 : 1))
            #expect(!launch.screen.task.hasModel)
            #expect(session(defaults).activeTextChoice == nil)
            #expect(Preferences.localOnly(defaults) == (reason == "localOnly"))
        }
    }
}
