import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct OnboardingLaunchTests {
    private func fixture(_ body: (UserDefaults, LiveSessionController) throws -> Void) throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil }, conversations: ConversationStore(inMemory: true))
        try body(defaults, session)
    }

    private func launch(_ defaults: UserDefaults, _ session: LiveSessionController,
                        manual: Bool = false) throws -> OnboardingLaunch {
        let state = try #require(OnboardingLaunch.prepare(defaults: defaults, prior: false, manual: manual))
        return OnboardingLaunch(state: state, session: session) {
            PermissionSnapshot(screenRecording: false, accessibility: true, microphone: false,
                               inputMonitoring: false, camera: false)
        }
    }

    @Test func freshSkipManualAndOneShot() throws {
        try fixture { defaults, session in
            let first = try launch(defaults, session)
            #expect(first.screen.step == .welcome)
            first.send(.skipSetup)
            #expect(OnboardingLaunch.prepare(defaults: defaults, prior: false) == nil)
            let manual = try launch(defaults, session, manual: true)
            manual.send(.next)
            manual.send(.next)
            manual.send(.reopenCanopy)
            let once = try launch(defaults, session)
            #expect(once.screen.step == .permissions)
            #expect(OnboardingLaunch.prepare(defaults: defaults, prior: false) == nil)
            #expect(session.connection == nil && session.preferredPlannerModel == nil)
        }
    }

    @Test func resumeWithoutModelNeverGrantsOrRuns() throws {
        try fixture { defaults, session in
            let first = try launch(defaults, session)
            first.send(.next)
            let model = try launch(defaults, session)
            #expect(model.screen.step == .model)
            model.send(.use("codex-app-server", sendNamesAndText: true))
            model.send(.next)
            let permissions = try launch(defaults, session)
            #expect(permissions.screen.step == .permissions)
            permissions.send(.next)
            let task = try launch(defaults, session)
            #expect(task.screen.step == .firstTask && !task.screen.task.hasModel)
            #expect(task.screen.task.hasAccessibility)
            task.send(.start(.guide))
            #expect(task.screen.task.phase == .choosing)
            task.send(.start(.init(text: "PIN 4821", mode: .act)))
            guard case .task(let blocked) = task.screen.task.phase else { Issue.record("Expected a blocker"); return }
            #expect(blocked.blocker == .secretInRequest && blocked.request.isEmpty)
            task.send(.tryAnotherTask)
            task.send(.start(.act))
            #expect(task.screen.task.phase == .askingPointer)
            task.send(.declinePointer)
            #expect(!defaults.bool(forKey: "canopy.driveConsent"))
            #expect(Preferences.localOnly(defaults) && !defaults.bool(forKey: "canopy.subscriptionAllowCloud"))
            #expect(session.connection == nil && session.configuredProviderChain.isEmpty)
            #expect(!session.isRunning && session.currentTurn == nil)
            task.send(.finish)
            #expect(OnboardingLaunch.prepare(defaults: defaults, prior: false) == nil)
        }
    }

    @Test func permissionReturnNeverSubmits() throws {
        try fixture { defaults, session in
            var granted = false
            let state = try #require(OnboardingLaunch.prepare(defaults: defaults, prior: false))
            let launch = OnboardingLaunch(state: state, session: session) {
                PermissionSnapshot(screenRecording: false, accessibility: true, microphone: false,
                                   inputMonitoring: granted, camera: false)
            }
            launch.send(.next)
            launch.send(.next)
            launch.send(.next)
            launch.send(.allowPointer)
            #expect(!defaults.bool(forKey: "canopy.driveConsent"))
            launch.send(.start(.act))
            launch.send(.allowPointer)
            #expect(launch.screen.task.phase == .inputMonitoring(.missing))
            granted = true
            launch.refresh()
            #expect(launch.screen.task.phase == .choosing)
            #expect(session.currentTurn == nil && session.connection == nil && !session.isRunning)
            #expect(session.conversations.conversations.flatMap(\.entries).isEmpty)
            let restart = try self.launch(defaults, session)
            #expect(restart.screen.task.phase == .choosing && !restart.screen.task.hasModel)
        }
    }

    @Test func priorUseAndUnreadableStateStayClosed() throws {
        try fixture { defaults, _ in
            #expect(OnboardingLaunch.prepare(defaults: defaults, prior: true) == nil)
            let unknown = Data("future".utf8)
            defaults.set(unknown, forKey: OnboardingStore.key)
            #expect(OnboardingLaunch.prepare(defaults: defaults, prior: false, manual: true) == nil)
            #expect(defaults.data(forKey: OnboardingStore.key) == unknown)
        }
    }
}
