import Foundation
import Testing
@testable import CanopyBrainClient

private final class RecordingDefaults: UserDefaults, @unchecked Sendable {
    var writes: [[String: Any]] = []
    var rejectRecordWrite = false
    override func set(_ value: Any?, forKey key: String) {
        if rejectRecordWrite && key == Preferences.key { return }
        super.set(value, forKey: key)
        writes.append(dictionaryRepresentation())
    }
    override func set(_ value: Bool, forKey key: String) {
        super.set(value, forKey: key)
        writes.append(dictionaryRepresentation())
    }
    override func set(_ value: Double, forKey key: String) {
        super.set(value, forKey: key)
        writes.append(dictionaryRepresentation())
    }
    override func removeObject(forKey key: String) {
        super.removeObject(forKey: key)
        writes.append(dictionaryRepresentation())
    }
}

@MainActor
struct PreferencesTests {
    private func isolated(_ run: (UserDefaults) throws -> Void) throws {
        let name = "CanopyPreferencesTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try run(defaults)
    }

    @Test func freshAndCompletedAreMonotone() throws {
        try isolated { defaults in
            let store = Preferences(defaults: defaults)
            #expect(store.value.step == .meet)
            #expect(store.value.localOnly && !store.value.driveConsent && !store.value.subscriptionAllowCloud)
            #expect(store.value.providerChain.isEmpty)
            #expect(Preferences(defaults: defaults).value == store.value)
            #expect(store.update { $0.step = .finished })
            #expect(store.update { $0.step = .meet })
            #expect(store.value.step == .finished)
            #expect(defaults.bool(forKey: "canopy.setup.completed"))
        }
    }

    @Test func completedWinsOverStaleDraft() throws {
        try isolated { defaults in
            defaults.set(true, forKey: "canopy.setup.completed")
            defaults.set(Data("unreadable".utf8), forKey: "canopy.setup.draft.v1")
            let store = Preferences(defaults: defaults)
            #expect(store.value.step == .finished)
            #expect(defaults.data(forKey: Preferences.key) != nil)
            #expect(defaults.object(forKey: "canopy.setup.draft.v1") == nil)
        }
    }

    @Test func proposalsDoNotGrantAuthority() throws {
        try isolated { defaults in
            struct Draft: Encodable {
                let autoResume = true
                let page = "permissions"
                let localOnly = false
                let cap = 3.0
                let routes = [RouteRole: RoleRouteConfiguration]()
                let inputs = InputModalityPreferences(inputAuthorityOptIn: true)
                let unknown = "unsaved-draft-marker"
            }
            let data = try JSONEncoder().encode(Draft())
            defaults.set(data, forKey: "canopy.setup.draft.v1")
            let store = Preferences(defaults: defaults)
            #expect(store.value.step == .permissions && store.value.draft?.inputs.inputAuthorityOptIn == true)
            #expect(store.value.localOnly && !store.value.driveConsent)
            let saved = try #require(defaults.data(forKey: Preferences.key))
            #expect(!String(decoding: saved, as: UTF8.self).contains("unsaved-draft-marker"))
            #expect(Preferences(defaults: defaults).value.draft == store.value.draft)
        }
    }

    @Test func legacyModelsAndPriorUse() throws {
        for (chain, kept) in [("fake:demo", ""), ("missing:model,local:backup", ""), ("local:real", "local:real")] {
            try isolated { defaults in
                defaults.set(chain, forKey: "canopy.providerChain")
                let store = Preferences(defaults: defaults, modelExists: { !$0.hasPrefix("missing:") })
                #expect(store.value.providerChain == kept)
                #expect(store.value.localOnly && !store.value.driveConsent)
                #expect(store.value.step == .finished)
            }
        }
    }

    @Test func missingSelectionNeverPromotesEarlierRoutes() throws {
        for preferred in ["fake:demo", "invalid", "missing:model"] {
            for chain in ["openai:x", "ollama:x", "ollama:x,openai:y"] {
                try isolated { defaults in
                    defaults.set(preferred, forKey: "canopy.preferredPlannerModel")
                    defaults.set(chain, forKey: "canopy.providerChain")
                    defaults.set("openai:y", forKey: "canopy.plannerFallback")
                    defaults.set("stale", forKey: "canopy.savedRouteDigest")
                    defaults.set(false, forKey: "canopy.localOnly")
                    let store = Preferences(defaults: defaults, modelExists: { !$0.hasPrefix("missing:") })
                    for record in [store.value, Preferences(defaults: defaults).value] {
                        #expect(record.providerChain.isEmpty && record.preferredPlannerModel == nil)
                        #expect(record.plannerFallback == nil && record.savedRouteDigest == nil)
                    }
                    #expect(defaults.string(forKey: "canopy.providerChain") == "")
                    #expect(defaults.object(forKey: "canopy.preferredPlannerModel") == nil)
                    #expect(defaults.object(forKey: "canopy.plannerFallback") == nil)
                    #expect(defaults.object(forKey: "canopy.savedRouteDigest") == nil)
                }
            }
        }
    }

    @Test func unreadableAndFutureRecordsStayIntact() throws {
        for raw in ["broken", "{\"version\":3}"] {
            try isolated { defaults in
                let data = Data(raw.utf8)
                defaults.set(data, forKey: Preferences.key)
                defaults.set(data, forKey: "canopy.setup.draft.v1")
                let store = Preferences(defaults: defaults)
                #expect(store.unreadable)
                let changed = store.update { $0.driveConsent = true }
                #expect(!changed)
                #expect(defaults.data(forKey: Preferences.key) == data)
                #expect(defaults.data(forKey: "canopy.setup.draft.v1") == data)
                #expect(store.startFresh())
                #expect(!store.unreadable && !store.value.driveConsent && store.value.localOnly)
            }
        }
    }

    @Test func failedFreshSettingsSaveLeavesUnreadableRecordInPlace() throws {
        let suite = UUID().uuidString
        let defaults = try #require(RecordingDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = Data("unreadable preferences".utf8)
        defaults.set(original, forKey: Preferences.key)
        let preferences = Preferences(defaults: defaults)
        #expect(preferences.unreadable && defaults.data(forKey: Preferences.key) == original)
        defaults.rejectRecordWrite = true
        #expect(!preferences.startFresh())
        #expect(preferences.unreadable && defaults.data(forKey: Preferences.key) == original)
    }

    @Test func unrelatedSaveCannotRestoreRevokedAccess() throws {
        try isolated { defaults in
            defaults.set(true, forKey: "canopy.driveConsent")
            defaults.set(false, forKey: "canopy.localOnly")
            defaults.set(true, forKey: "canopy.subscriptionAllowCloud")
            let store = Preferences(defaults: defaults)
            defaults.set(false, forKey: "canopy.driveConsent")
            defaults.set(true, forKey: "canopy.localOnly")
            #expect(store.update { $0.maxSpendUSD = 1 })
            #expect(!store.value.driveConsent && store.value.localOnly && !store.value.subscriptionAllowCloud)
            #expect(!defaults.bool(forKey: "canopy.driveConsent"))
        }
    }

    @Test func restartRespectsRevocationBeforeRecordingCompletion() throws {
        try isolated { defaults in
            let store = Preferences(defaults: defaults)
            #expect(store.update { $0.localOnly = false; $0.driveConsent = true; $0.subscriptionAllowCloud = true })
            defaults.removeObject(forKey: "canopy.localOnly")
            defaults.set(false, forKey: "canopy.driveConsent")
            defaults.set(true, forKey: "canopy.setup.completed")
            let loaded = Preferences(defaults: defaults)
            #expect(loaded.value.step == .finished && loaded.value.localOnly)
            #expect(!loaded.value.driveConsent && !loaded.value.subscriptionAllowCloud)
        }
    }

    @Test func unrelatedSaveCannotRestoreAnOldBillingAgreement() throws {
        try isolated { defaults in
            let store = Preferences(defaults: defaults)
            let accepted = store.update {
                $0.localOnly = false
                $0.subscriptionAllowCloud = true
                $0.preferredPlannerModel = "codex-acp:fixture"
                $0.providerManagedPlannerModel = $0.preferredPlannerModel
            }
            #expect(accepted && store.value.providerManagedPlannerModel != nil)
            defaults.removeObject(forKey: "canopy.providerManagedPlannerModel")
            #expect(store.update { $0.maxSpendUSD = 1 })
            #expect(Preferences(defaults: defaults).value.providerManagedPlannerModel == nil)
            #expect(defaults.object(forKey: "canopy.providerManagedPlannerModel") == nil)
        }
    }

    @Test func staleWriterCannotRestoreConsent() throws {
        try isolated { defaults in
            let first = Preferences(defaults: defaults)
            let second = Preferences(defaults: defaults)
            #expect(first.update { $0.localOnly = true })
            let changed = second.update { $0.localOnly = false }
            #expect(!changed)
            #expect(Preferences(defaults: defaults).value.localOnly)
        }
    }

    @Test func retiredPrimaryIsRememberedButNeverReplaced() throws {
        for key in ["canopy.preferredPlannerModel", "canopy.providerChain"] {
            try isolated { defaults in
                defaults.set("vendor:Retired", forKey: key)
                defaults.set("ollama:backup", forKey: "canopy.plannerFallback")
                let store = Preferences(defaults: defaults, modelExists: { $0 != "vendor:Retired" })
                #expect(store.value.retiredModel == "Retired")
                #expect(store.value.preferredPlannerModel == nil && store.value.providerChain.isEmpty)
                #expect(store.value.plannerFallback == nil)
                #expect(Preferences(defaults: defaults).value == store.value)
            }
        }
    }

    @Test func malformedLegacyChoicesAreNotCoercedToGrants() throws {
        for key in ["canopy.localOnly", "canopy.driveConsent", "canopy.setup.draft.v1"] {
            try isolated { defaults in
                defaults.set("yes", forKey: key)
                let store = Preferences(defaults: defaults)
                #expect(store.unreadable && store.value.localOnly && !store.value.driveConsent)
                #expect(defaults.object(forKey: Preferences.key) == nil)
                #expect(defaults.string(forKey: key) == "yes")
            }
        }
    }

    @Test func keptOnlineChoiceDoesNotGrantCloudAccess() throws {
        try isolated { defaults in
            defaults.set("openai:kept", forKey: "canopy.preferredPlannerModel")
            defaults.set(true, forKey: "canopy.subscriptionAllowCloud")
            let store = Preferences(defaults: defaults)
            #expect(store.value.preferredPlannerModel == "openai:kept")
            #expect(store.value.localOnly && !store.value.subscriptionAllowCloud)
            #expect(!store.value.driveConsent)
        }
    }

    @Test func missingAndExplicitPrivacyChoices() throws {
        for value: Bool? in [nil, true, false] {
            try isolated { defaults in
                defaults.set(value, forKey: "canopy.localOnly")
                #expect(Preferences.localOnly(defaults) == (value ?? true))
                let store = Preferences(defaults: defaults)
                #expect(store.value.localOnly == (value ?? true))
                #expect(Preferences(defaults: defaults).value.localOnly == (value ?? true))
            }
        }
    }

    @Test func productionSourcesHaveOnePrivacyReaderAndNoDemoDefault() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Sources")
        for path in try FileManager.default.subpathsOfDirectory(atPath: root.path) where path.hasSuffix(".swift") {
            var source = try String(contentsOf: root.appending(path: path), encoding: .utf8)
            // The footprint lists legacy keys for users. Ignore only its inventory entry.
            if path == "Canopy/AppBasics/CanopyFootprint.swift",
               let start = source.range(of: "static let settingsKeys: [String] = [")?.upperBound,
               let end = source[start...].firstIndex(of: "]"),
               let entry = source.range(of: #""canopy.localOnly","#, range: start..<end) {
                source.removeSubrange(entry)
            }
            #expect(!source.contains("fake:demo"), "Removed model in \(path)")
            if path != "CanopyBrainClient/Preferences.swift" {
                #expect(!source.contains("canopy.localOnly"), "Direct privacy read in \(path)")
            }
        }
    }

    @Test func interruptionAtEveryMirrorBoundaryKeepsStricterChoices() throws {
        for grant in [false, true] {
            let suite = "CanopyInterrupted." + UUID().uuidString
            let source = try #require(RecordingDefaults(suiteName: suite))
            defer { source.removePersistentDomain(forName: suite) }
            let store = Preferences(defaults: source)
            @MainActor func set(_ enabled: Bool) {
                #expect(store.update {
                    $0.localOnly = !enabled
                    $0.driveConsent = enabled
                    $0.confirmations = enabled
                    $0.subscriptionAllowCloud = enabled
                    $0.maxSpendUSD = enabled ? 2 : 0.25
                })
            }
            set(!grant)
            source.writes = []
            set(grant)
            let committed = try #require(source.data(forKey: Preferences.key))
            #expect(source.writes.count >= 10)
            for snapshot in source.writes {
                try isolated { defaults in
                    for (key, value) in snapshot where key.hasPrefix("canopy.") {
                        defaults.set(value, forKey: key)
                    }
                    // Inspect the interrupted disk state as an old build, before startup repair.
                    let newRecord = defaults.data(forKey: Preferences.key) == committed
                    let local = defaults.bool(forKey: "canopy.localOnly")
                    let drive = defaults.bool(forKey: "canopy.driveConsent")
                    let edits = defaults.bool(forKey: "canopy.confirmations")
                    let subscription = defaults.bool(forKey: "canopy.subscriptionAllowCloud")
                    let cap = defaults.double(forKey: "canopy.maxSpendUSD")
                    if grant != newRecord {
                        #expect(local && !drive && !edits && !subscription && cap == 0.25)
                    }
                    let restored = Preferences(defaults: defaults)
                    #expect(!restored.unreadable)
                    #expect(restored.effective.localOnly == local && Preferences.localOnly(defaults) == local)
                    #expect(restored.effective.driveConsent == drive)
                    #expect(restored.effective.confirmations == edits)
                    #expect(restored.effective.subscriptionAllowCloud == (!local && subscription))
                    #expect(restored.effective.maxSpendUSD == cap)
                }
            }
        }
    }

    @Test func downgradeLowersCapAndConflictingRoutesRequireReselection() throws {
        try isolated { defaults in
            let store = Preferences(defaults: defaults)
            #expect(store.update { $0.localOnly = false; $0.providerChain = "openai:old" })
            defaults.set(0.25, forKey: "canopy.maxSpendUSD")
            defaults.set("gemini:new", forKey: "canopy.providerChain")
            #expect(store.effective.localOnly && store.effective.providerChain.isEmpty)
            #expect(store.update { $0.cursorSpeed = "slow" })
            let loaded = Preferences(defaults: defaults)
            #expect(loaded.value.maxSpendUSD == 0.25 && loaded.value.localOnly)
            #expect(loaded.value.providerChain.isEmpty && loaded.value.preferredPlannerModel == nil)
        }
    }

    @Test func oldPrimaryConsentCannotApproveAnAdditionalRecipient() throws {
        for preferred in [nil, "ollama:local", "gemini:old"] {
            try isolated { defaults in
                defaults.set(false, forKey: "canopy.localOnly")
                defaults.set(preferred, forKey: "canopy.preferredPlannerModel")
                defaults.set("ollama:local,openai:gpt", forKey: "canopy.providerChain")
                let store = Preferences(defaults: defaults)
                #expect(store.value.localOnly && !store.value.plannerRoutes.confirmed)
                #expect(defaults.bool(forKey: "canopy.localOnly"))
                #expect(store.update { $0.localOnly = false })
                #expect(store.update { $0.savedRouteDigest = "personal"; $0.pairedRouteDigest = "paired" })
                let reopened = Preferences(defaults: defaults)
                #expect(reopened.value.plannerRoutes.confirmed && !reopened.value.localOnly)
                #expect(reopened.value.pairedRouteDigest == "paired" && reopened.value.savedRouteDigest == "personal")
                #expect(reopened.update { $0.providerChain = "anthropic:new" })
                #expect(reopened.value.localOnly && reopened.value.pairedRouteDigest == nil && reopened.value.savedRouteDigest == nil)
            }
        }
    }
}
