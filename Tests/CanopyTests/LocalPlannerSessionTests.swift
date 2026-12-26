import Foundation
import Testing
@testable import CanopyBrainClient
@testable import Canopy

@MainActor
struct LocalPlannerSessionTests {
    private func withSession(_ body: (LiveSessionController) async throws -> Void) async throws {
        let name = "LocalPlanner." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: file)
        }
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: ConversationStore(fileURL: file))
        session.activeMode = .drive
        try #require(session.preferences.update {
            $0.driveConsent = true
            $0.preferredPlannerModel = "ollama:demo"
            $0.plannerFallback = "vllm:backup"
        })
        defer { session.emergencyStop() }
        try await body(session)
    }

    private func start(_ session: LiveSessionController) throws -> LiveExecutionAuthority {
        try #require(session.setLocalPlanner(true))
        let gate = LiveExecutionAuthority(mode: .drive)
        let admitted = gate.admit(startMonitor: { { true } })
        try #require(admitted)
        session.authority = gate
        session.connection = BrainConnection(authority: gate)
        session.localPlannerConnected = true
        session.isRunning = true
        session.taskStarted = true
        return gate
    }

    @Test func identityOnlyObservationAllowsOpenButNeverWindowInput() throws {
        let app = try #require(DesktopTarget(pid: 42, bundle: "com.apple.TextEdit", window: nil))
        func allowed(_ kind: String, element: Int? = nil, expect: String = "") throws -> Bool {
            let json = #"{"cmd_id":"fixture","kind":"\#(kind)","args":{"expect":"\#(expect)"},"element":\#(element.map(String.init) ?? "null")}"#
            return try JSONDecoder().decode(DesktopAction.self, from: Data(json.utf8)).supportsWindowlessTarget(app)
        }
        #expect(try allowed("open"))
        #expect(try allowed("new_document"))
        #expect(try allowed("verify", expect: app.bundle))
        #expect(try !allowed("verify", expect: "com.example.other"))
        #expect(try !allowed("open", element: 1))
        for kind in ["click", "ax_set", "press", "type", "minimize", "move_window"] {
            #expect(try !allowed(kind))
        }
    }

    @Test func typedDriveRechecksLocalConsentAndRestrictsOnlyLocalPlannerToForeground() async throws {
        try await withSession { session in
            let negotiation = GeneralActionNegotiation(external: false, liveEnabled: false, hasTurn: true)
            let native = DesktopActionExecutor(ownerToken: "fixture")
            let providers = session.plannerRoutes.personal.joined(separator: ",")
            @MainActor func configure(granted: Bool = true, paired: Bool = false) {
                negotiation.configure(native, requested: true, granted: granted,
                                      paired: paired, integration: .canopyUsesPlanner)
            }
            for local in [false, true] {
                if local { try #require(session.setLocalPlanner(true)) }
                let requested = try session.requestLocalPlanner(mode: .drive, general: true,
                    providers: providers, launchedWithLiveView: false)
                try #require(requested == local)
                configure()
                try #require(session.admitPlannerHandshake(native, localPlanner: requested, mode: .drive))
                #expect(native.generalActions && native.worksBehind == !local)
            }
            for (granted, paired) in [(false, false), (true, true)] {
                configure(granted: granted, paired: paired)
                #expect(!session.admitPlannerHandshake(native, localPlanner: true, mode: .drive))
                #expect(!native.generalActions && !native.worksBehind)
            }
            configure()
            #expect(!session.admitPlannerHandshake(native, localPlanner: true, mode: .background))
            try #require(session.setLocalPlanner(false))
            configure()
            #expect(!session.admitPlannerHandshake(native, localPlanner: true, mode: .drive))
            #expect(!native.worksBehind)
        }
    }

    @Test func separateExplicitGrantPersistsAndDoesNotEnableSharing() async throws {
        try await withSession { session in
            #expect(session.localPlannerOffered && !session.localPlannerChosen)
            #expect(session.setLocalPlanner(true))
            #expect(session.localPlannerChosen && session.localPlannerRefusal(for: .drive) == nil)
            let saved = Preferences(defaults: session.defaults).effective
            #expect(saved.localPlannerConsent == true && saved.liveView == nil && saved.sharing == nil)
            #expect(!session.wantsLiveView && !session.liveEnabled)
            #expect(session.setLocalPlanner(false))
            #expect(Preferences(defaults: session.defaults).effective.localPlannerConsent == nil)
        }
    }

    @Test func mixedRoutesAreRejectedBeforeFilteringEvenWhenDormant() async throws {
        try await withSession { session in
            #expect(session.setLocalPlanner(true))
            #expect(session.preferences.update { $0.plannerFallback = "openai:backup" })
            #expect(session.permittedChain("ollama:demo,openai:backup") == "ollama:demo")
            #expect(session.localPlannerRefusal(for: .drive) != nil && !session.localPlannerOffered)
            #expect(session.localPlannerRefusal(for: .guide) == nil)
            #expect(session.preferences.update { $0.plannerFallback = nil; $0.providerChain = "openai:paired" })
            #expect(session.localPlannerRefusal(for: .drive) != nil)
            #expect(session.setLocalPlanner(false))
            #expect(session.localPlannerRefusal(for: .drive) == nil && !session.setLocalPlanner(true))
        }
    }

    @Test(arguments: [true, false]) func withdrawalStopsEvenWhenSavingFails(stale: Bool) async throws {
        try await withSession { session in
            let gate = try start(session)
            if stale { #expect(Preferences(defaults: session.defaults).update { $0.showAgentCursor = false }) }
            #expect(session.setLocalPlanner(false) == !stale)
            #expect(!gate.isActive && !session.isRunning && !session.localPlannerChosen)
            #expect(session.connection == nil && session.pausedTask == nil && !session.localPlannerConnected)
        }
    }

    @Test func evenAnAllLocalRouteChangeStopsBeforeAnotherAction() async throws {
        try await withSession { session in
            let gate = try start(session)
            #expect(session.preferences.update { $0.plannerFallback = "lmstudio:other" })
            #expect(!gate.isActive && !session.isRunning && session.connection == nil)
            #expect(session.pausedTask == nil && !session.liveViewUse.connected)
        }
    }

    @Test func savedChoiceReachesOnlyPersonalGeneralDriveOnTheExactLaunchedChain() async throws {
        try await withSession { session in
            let providers = session.plannerRoutes.personal
            let chain = providers.joined(separator: ",")
            @MainActor func request(_ mode: BrainExecutionMode = .drive, general: Bool = true) throws -> Bool {
                try session.requestLocalPlanner(mode: mode, general: general, providers: chain, launchedWithLiveView: false)
            }
            #expect(try !request())
            try #require(session.setLocalPlanner(true))
            let gate = LiveExecutionAuthority(mode: .drive)
            let admitted = gate.admit(startMonitor: { { true } })
            try #require(admitted)
            let connection = BrainConnection(ownerToken: BrainProcessManager.generateOwnerToken(), authority: gate)
            let payload = try connection.sessionCreatePayload(
                mode: .drive, driveConsent: session.preferences.effective.driveConsent,
                confirmations: session.preferences.effective.confirmations, reportTaskStarts: true,
                generalActions: true, localOnly: session.plannerLocalOnly, integrationMode: .canopyUsesPlanner,
                expectedProviders: providers, localPlanner: request())
            #expect(payload["local_planner_consent"] as? Bool == true)
            #expect((payload["capabilities"] as? [String])?.contains("realtime.local.planner.v1") == true)
            #expect(try !request(general: false))
            for mode in BrainExecutionMode.allCases where mode != .drive { #expect(try !request(mode)) }
            #expect(throws: BrainRouteError.self) {
                _ = try session.requestLocalPlanner(mode: .drive, general: true, providers: "ollama:demo",
                                                    launchedWithLiveView: false)
            }
            #expect(throws: BrainRouteError.self) {
                _ = try session.requestLocalPlanner(mode: .drive, general: true, providers: chain,
                                                    launchedWithLiveView: true)
            }
            session.external = true
            #expect(try !request())
        }
    }

    @Test(arguments: ["provider", "reservation", "revocation"])
    func unexpectedEventsStopBeforeRoutingOrApproval(_ event: String) async throws {
        try await withSession { session in
            let gate = try start(session)
            session.recordConnectedProviders(session.plannerRoutes.personal)
            let backup = try #require(session.plannerFallback)
            await session.handleServerEvent(.plannerModelActive(backup))
            #expect(gate.isActive && session.connectedProviders.first == backup.providerSpec)
            switch event {
            case "provider":
                await session.handleServerEvent(.plannerModelActive(.init(routeID: "openai", modelID: "other")))
            case "reservation":
                await session.handleServerEvent(.budgetReservation(UUID(), committedUSD: 0.1))
                #expect(session.committedUSD == 0)
            default:
                #expect(Preferences(defaults: session.defaults).update { $0.localPlannerConsent = nil })
                await session.handleServerEvent(.plannerModelActive(backup))
            }
            #expect(!gate.isActive && session.connection == nil && !session.isRunning)
            #expect(session.pausedTask == nil && !session.liveViewUse.connected)
        }
    }

    @Test func localObservationsOmitExistingHostedGrantsWithoutErasingThem() async throws {
        try await withSession { session in
            try #require(session.setSharing(.pictures, company: "OpenAI", enabled: true))
            _ = try start(session)
            session.taskStarted = false
            session.beginSharingForTask()
            #expect(session.taskSharing.allows(.pictures, .openai))
            #expect(session.sharingForBrain() == SharingChoices())
            #expect(session.setLocalPlanner(false))
            #expect(session.sharingChoices.allows(.pictures, .openai))
        }
    }

    @Test func revocationCancelsPendingConnectionAndRetiresCheckpoint() async throws {
        try await withSession { session in
            try #require(session.setLocalPlanner(true))
            let checkpoint = UUID()
            session.drivePause.hold(checkpoint)
            let attempt = Task<Void, Error> { try Task.checkCancellation() }
            session.connectionAttempt = attempt
            #expect(session.setLocalPlanner(false))
            #expect(attempt.isCancelled && session.connectionAttempt == nil)
            #expect(session.drivePause.revoked.contains(checkpoint) && session.pausedTask == nil)
            let canResume = session.drivePause.allowsResume(confirmed: true)
            #expect(!canResume)
        }
    }
}
