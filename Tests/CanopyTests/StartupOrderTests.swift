import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct StartupOrderTests {
    @Test(arguments: [false, true], [false, true])
    func firstMenuAccessRepairsRoutes(v2: Bool, corrupt: Bool) throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let future = Data("unknown version".utf8)
        if corrupt { defaults.set(future, forKey: OnboardingStore.key) }
        var record = Preferences.Record()
        record.localOnly = false
        record.preferredPlannerModel = "malformed"
        record.providerChain = "openai:dormant"
        record.plannerFallback = "ollama:fallback"
        record.savedRouteDigest = "stale"
        if v2 { defaults.set(try JSONEncoder().encode(record), forKey: Preferences.key) }
        defaults.set(false, forKey: "canopy.localOnly")
        defaults.set(record.preferredPlannerModel, forKey: "canopy.preferredPlannerModel")
        defaults.set(record.providerChain, forKey: "canopy.providerChain")
        defaults.set(record.plannerFallback, forKey: "canopy.plannerFallback")
        defaults.set(record.savedRouteDigest, forKey: "canopy.savedRouteDigest")

        for _ in 0..<2 {
            let delegate = CanopyAppDelegate(defaults: defaults, hasPriorData: true)
            let session = delegate.liveSession
            #expect(session.defaults === defaults)
            #expect(session.preferredPlannerModel == nil && session.plannerFallback == nil)
            #expect(session.configuredProviderChain.isEmpty && session.connectedProviders.isEmpty)
            #expect(session.connection == nil && !session.plannerLocalOnly)
            #expect(defaults.string(forKey: "canopy.providerChain") == "")
            #expect(defaults.object(forKey: "canopy.savedRouteDigest") == nil)
            if corrupt {
                #expect(delegate.initialIntroduction == nil)
                #expect(defaults.data(forKey: OnboardingStore.key) == future)
            }
            let data = try #require(defaults.data(forKey: Preferences.key))
            let saved = try JSONDecoder().decode(Preferences.Record.self, from: data)
            #expect(saved.preferredPlannerModel == nil && saved.providerChain.isEmpty)
        }
    }

    @Test func malformedChoiceBeforeRepairIsInert() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("openai:dormant", forKey: "canopy.providerChain")
        for raw in ["", "malformed", "ollama:", "fake:demo"] {
            defaults.set(raw, forKey: "canopy.preferredPlannerModel")
            let session = LiveSessionController(defaults: defaults, foreground: { nil })
            #expect(session.preferredPlannerModel == nil && session.configuredProviderChain.isEmpty)
        }
    }
}
