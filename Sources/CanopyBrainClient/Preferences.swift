import Foundation
import Combine

/// One record for committed choices. Onboarding proposals are never runtime grants.
@MainActor
public final class Preferences: ObservableObject {
    public static let key = "canopy.preferences.v2"
    private static let draftKey = "canopy.setup.draft.v1"
    private static let completedKey = "canopy.setup.completed"
    public enum Step: String, Codable, Sendable { case meet, model, permissions, firstTask, finished }

    public struct Proposal: Codable, Equatable, Sendable {
        public var model: String?
        public var localOnly: Bool
        public var maxSpendUSD: Double
        public var inputs: InputModalityPreferences
        public var page: SetupPage?
        public var mode: BrainIntegrationMode?
        public var routes: [RouteRole: RoleRouteConfiguration]?

        public init(model: String?, localOnly: Bool, maxSpendUSD: Double, inputs: InputModalityPreferences) {
            self.model = model
            self.localOnly = localOnly
            self.maxSpendUSD = maxSpendUSD
            self.inputs = inputs
        }
    }

    public struct Record: Codable, Equatable, Sendable {
        public fileprivate(set) var version = 2
        public fileprivate(set) var revision = 0
        public var step: Step = .meet
        fileprivate var setupDecisionRecorded: Bool?
        public var reviewedSetupAccess: Bool?
        public var setupCheckedModel: String?
        public var setupKeyVersion: String?
        public var draft: Proposal?
        // Exact progress for the legacy screens, never applied as runtime grants.
        var setupProgress: Data?
        var savedInputs: Data?
        var savedRoutes: Data?
        public var cursorSpeed: String?
        public var showAgentCursor: Bool?
        public var agentCursorVisible: Bool { showAgentCursor ?? true }
        public var actionPace: CursorSpeedPreset {
            CursorSpeedPreset.parse(cursorSpeed) ?? .standard
        }
        public var autoStartBrain: Bool?
        public var localOnly = true
        public var driveConsent = false
        /// The user answered the pointer question, either way. An answer is never the permission itself.
        public var pointerAnswered: Bool?
        /// The mode the user picked last. It is a starting place, never a permission.
        public var lastMode: String?
        public var confirmations = true
        public var subscriptionAllowCloud = false
        public var integration = BrainIntegrationMode.canopyUsesPlanner.rawValue
        public var maxSpendUSD = 2.0
        public var providerChain = ""
        public var preferredPlannerModel: String? {
            didSet { if oldValue != preferredPlannerModel { setupKeyVersion = nil } }
        }
        /// Non-secret destination approved with the exact primary model. Never used for a backup.
        public var hostedModel: HostedModel? {
            didSet { if oldValue != hostedModel { setupKeyVersion = nil } }
        }
        public var approvedHostedModel: HostedModel? {
            guard let hostedModel, preferredPlannerModel == hostedModel.selection.providerSpec,
                  providerChain.isEmpty, plannerFallback == nil else { return nil }
            return hostedModel
        }
        public var retiredModel: String?
        public var needsRouteSelection: Bool?
        fileprivate var confirmedCompanies: [String]?

        public var plannerRoutes: PlannerRoutes { PlannerRoutes(self) }
        public var plannerFallback: String?
        public var providerManagedPlannerModel: String?
        public var savedRouteDigest: String?
        public var pairedRouteDigest: String?
        /// What each company may receive. Missing, damaged or older values mean nothing.
        public var sharing: SharingChoices?
        /// The user lets one hosted live view watch while Pip acts. Missing means off.
        public var liveView: Bool?
        /// Separate from hosted Live View. Older records have no grant.
        public var localPlannerConsent: Bool?

        public var supportsLocalPlanner: Bool {
            guard integration == BrainIntegrationMode.canopyUsesPlanner.rawValue,
                  needsRouteSelection != true, !plannerRoutes.personal.isEmpty else { return false }
            // Check even dormant routes, before local-only filtering or backup selection.
            let chain = providerChain.isEmpty ? [] : providerChain.components(separatedBy: ",")
            return PlannerRoutes.supportsLocalPlanner(chain + [preferredPlannerModel, plannerFallback].compactMap { $0 })
        }
        public init() {}
    }

    /// Both launch paths and the consent prompt use this same set of destinations.
    public struct PlannerRoutes: Sendable {
        public let preferred: PlannerModelSelection?
        public let fallback: PlannerModelSelection?
        public let personal: [String]
        public let paired: [String]
        public let providers: [String]
        public let companies: [String]?
        public let confirmed: Bool

        public static func local(_ spec: String) -> Bool {
            guard let model = PlannerModelSelection(providerSpec: spec) else { return false }
            return ["ollama", "lmstudio", "vllm"].contains(model.routeID)
        }

        static func supportsLocalPlanner(_ providers: [String]) -> Bool {
            !providers.isEmpty && providers.allSatisfy { spec in
                guard local(spec), let model = PlannerModelSelection(providerSpec: spec) else { return false }
                return model.providerSpec == spec && !model.modelID.lowercased().contains("cloud")
            }
        }

        public func route(pairedRequest: Bool, useFallback: Bool = true) -> [String] {
            if pairedRequest { return paired }
            if !useFallback, let preferred { return [preferred.providerSpec] }
            return personal
        }

        fileprivate init(_ record: Record) {
            preferred = record.integration == BrainIntegrationMode.canopyUsesPlanner.rawValue
                ? record.preferredPlannerModel.flatMap(PlannerModelSelection.init(providerSpec:)) : nil
            fallback = record.plannerFallback.flatMap(PlannerModelSelection.init(providerSpec:))
            paired = record.providerChain.split(separator: ",").map(String.init)
            let own = preferred == nil ? paired : [preferred?.providerSpec, fallback?.providerSpec].compactMap { $0 }
            personal = own
            providers = own + paired.filter { !own.contains($0) }
            var names = ["openai": "OpenAI", "codex-app-server": "OpenAI", "anthropic": "Anthropic",
                         "gemini": "Google", "antigravity-acp": "Google", "grok-acp": "xAI"]
            if let hosted = record.approvedHostedModel {
                names[hosted.selection.routeID] = hosted.recipient
            }
            var found: [String] = []
            for spec in providers where !Self.local(spec) {
                guard let model = PlannerModelSelection(providerSpec: spec), let name = names[ModelAccountCheck.canonicalRoute(model.routeID)] else {
                    companies = nil
                    confirmed = false
                    return
                }
                if !found.contains(name) { found.append(name) }
            }
            companies = found
            // A previous prompt could omit paired recipients. Never infer their consent.
            let legacy = own.prefix(1).compactMap {
                PlannerModelSelection(providerSpec: $0).flatMap { names[ModelAccountCheck.canonicalRoute($0.routeID)] }
            }
            let prior = record.approvedHostedModel == nil ? legacy : []
            confirmed = !record.localOnly && Set(found).isSubset(of: record.confirmedCompanies ?? prior)
        }
    }

    @Published public private(set) var value = Record()
    @Published public private(set) var unreadable = false
    private let defaults: UserDefaults
    private let modelExists: (String) -> Bool
    private var saved: Data?

    public init(defaults: UserDefaults, hasPriorData: Bool = false,
                modelExists: @escaping (String) -> Bool = { _ in true }) {
        self.defaults = defaults
        self.modelExists = modelExists
        if defaults.object(forKey: Self.key) != nil {
            guard let data = defaults.data(forKey: Self.key),
                  var record = try? JSONDecoder().decode(Record.self, from: data),
                  Self.valid(record), Self.legacyTypesAreValid(defaults) else { unreadable = true; return }
            saved = data
            value = record
            if let rawSpeed = record.cursorSpeed, let migrated = CursorSpeedPreset.parse(rawSpeed),
               migrated.rawValue != rawSpeed {
                record.cursorSpeed = migrated.rawValue
            }
            respectRevocations(&record)
            normalizeModels(&record)
            // Older installs inferred completion from the support directory and wrote
            // its mirror on the first save. An actual Skip or Finish took a second save.
            var inferred = Record()
            inferred.revision = 1
            inferred.step = .finished
            let recovering = value == inferred && record == inferred
                && defaults.object(forKey: Self.draftKey) == nil
                && defaults.object(forKey: "canopy.onboarding.v1") == nil
            if recovering {
                record.step = .meet
            } else if defaults.bool(forKey: Self.completedKey), record.step != .finished {
                record.step = .finished
                record.draft = nil
            }
            let hasDraft = defaults.object(forKey: Self.draftKey) != nil
            if hasDraft && record.step != .finished && !importDraft(into: &record) {
                unreadable = true
                return
            }
            if (!record.localOnly && !record.plannerRoutes.confirmed) || record != value || (hasDraft && record.step != .finished) {
                guard save(record, consumingDraft: record.step != .finished) else { unreadable = true; return }
                if recovering { defaults.removeObject(forKey: Self.completedKey) }
            } else {
                repairRestrictions(record)
            }
            return
        }
        guard Self.legacyTypesAreValid(defaults) else { unreadable = true; return }
        var record = Record()
        if defaults.bool(forKey: Self.completedKey) {
            record.step = .finished
        } else if defaults.object(forKey: Self.draftKey) != nil {
            guard importDraft(into: &record) else { unreadable = true; return }
        } else if Self.hasLegacySetup(defaults) {
            record.step = .finished
        }
        record.autoStartBrain = defaults.object(forKey: "canopy.autoStartBrain") as? Bool
        record.showAgentCursor = defaults.object(forKey: "canopy.showAgentCursor") as? Bool
        record.cursorSpeed = defaults.string(forKey: "canopy.cursorSpeed").map {
            CursorSpeedPreset.parse($0)?.rawValue ?? $0
        }
        record.savedInputs = defaults.data(forKey: FirstRunSetupModel.inputPrefsDefaultsKey)
        record.savedRoutes = defaults.data(forKey: FirstRunSetupModel.roleRoutesDefaultsKey)
        record.localOnly = Self.localOnly(defaults)
        record.driveConsent = defaults.bool(forKey: "canopy.driveConsent")
        record.confirmations = defaults.object(forKey: "canopy.confirmations") as? Bool ?? true
        record.subscriptionAllowCloud = !record.localOnly && defaults.bool(forKey: "canopy.subscriptionAllowCloud")
        record.integration = defaults.string(forKey: "canopy.integrationMode") ?? record.integration
        let cap = defaults.double(forKey: "canopy.maxSpendUSD")
        if cap > 0 { record.maxSpendUSD = cap }
        record.providerChain = defaults.string(forKey: "canopy.providerChain") ?? ""
        record.preferredPlannerModel = defaults.string(forKey: "canopy.preferredPlannerModel")
        record.plannerFallback = defaults.string(forKey: "canopy.plannerFallback")
        record.providerManagedPlannerModel = defaults.string(forKey: "canopy.providerManagedPlannerModel")
        record.savedRouteDigest = defaults.string(forKey: "canopy.savedRouteDigest")
        if !save(record, consumingDraft: true) { unreadable = true }
    }

    // An archive or an unrelated preference can survive a reinstall.
    static func hasLegacySetup(_ defaults: UserDefaults) -> Bool {
        ["canopy.providerChain", "canopy.preferredPlannerModel", "canopy.savedRouteDigest"].contains {
            !(defaults.string(forKey: $0) ?? "").isEmpty
        } || defaults.data(forKey: FirstRunSetupModel.roleRoutesDefaultsKey) != nil
    }

    private func importDraft(into record: inout Record) -> Bool {
        struct Draft: Decodable {
            let autoResume: Bool
            let page: SetupPage
            let mode: BrainIntegrationMode?
            let routes: [RouteRole: RoleRouteConfiguration]
            let localOnly: Bool?
            let cap: Double
            let inputs: InputModalityPreferences
        }
        guard let data = defaults.data(forKey: Self.draftKey),
              let old = try? JSONDecoder().decode(Draft.self, from: data),
              old.cap.isFinite, old.cap > 0,
              old.routes.allSatisfy({ $0.key == $0.value.role }) else { return false }
        record.setupProgress = nil
        guard old.autoResume else { record.step = .finished; record.draft = nil; return true }
        let routes = old.routes.mapValues { route in
            route.ownership == .noModel ? RouteCatalog.noModel(for: route.role) : route
        }
        var proposal = Proposal(model: routes[.planning]?.providerSpec, localOnly: old.localOnly ?? true,
                                maxSpendUSD: old.cap, inputs: old.inputs)
        proposal.page = old.page
        proposal.mode = old.mode
        proposal.routes = routes
        record.draft = proposal
        switch old.page {
        case .agent, .share: record.step = .model
        case .permissions, .voice: record.step = .permissions
        case .practice: record.step = .firstTask
        }
        return true
    }

    private static func legacyTypesAreValid(_ defaults: UserDefaults) -> Bool {
        for key in ["autoStartBrain", "showAgentCursor", "setup.completed", "driveConsent", "confirmations", "localOnly", "subscriptionAllowCloud"] {
            if let value = defaults.object(forKey: "canopy." + key),
               CFGetTypeID(value as CFTypeRef) != CFBooleanGetTypeID() { return false }
        }
        for key in ["cursorSpeed", "providerChain", "preferredPlannerModel", "plannerFallback",
                    "providerManagedPlannerModel", "savedRouteDigest", "integrationMode"] {
            if let value = defaults.object(forKey: "canopy." + key), !(value is String) { return false }
        }
        if let raw = defaults.object(forKey: FirstRunSetupModel.inputPrefsDefaultsKey) {
            guard let data = raw as? Data,
                  (try? JSONDecoder().decode(InputModalityPreferences.self, from: data)) != nil else { return false }
        }
        if let raw = defaults.object(forKey: FirstRunSetupModel.roleRoutesDefaultsKey) {
            guard let data = raw as? Data,
                  (try? JSONDecoder().decode([RouteRole: RoleRouteConfiguration].self, from: data)) != nil else { return false }
        }
        if let value = defaults.object(forKey: "canopy.maxSpendUSD") {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue > 0 else { return false }
        }
        return true
    }

    private func normalizeModels(_ record: inout Record) {
        func available(_ raw: String?) -> String? {
            guard let raw, let model = PlannerModelSelection(providerSpec: raw),
                  model.routeID != "fake", modelExists(model.providerSpec) else { return nil }
            return model.providerSpec
        }
        let old = record
        if let draft = old.draft { record.draft?.model = available(draft.model) }
        let chain = old.providerChain.components(separatedBy: ",")
        let primary = old.preferredPlannerModel ?? chain[0]
        record.preferredPlannerModel = available(old.preferredPlannerModel)
        if record.hostedModel?.selection.providerSpec != record.preferredPlannerModel {
            record.hostedModel = nil
        }
        if available(primary) == nil {
            // An unavailable selection must never activate a dormant fallback.
            if let choice = PlannerModelSelection(providerSpec: primary), choice.routeID != "fake" {
                record.retiredModel = choice.modelID
            } else if !primary.isEmpty {
                record.retiredModel = nil
            }
            record.providerChain = ""
            record.plannerFallback = nil
        } else {
            record.retiredModel = nil
            record.providerChain = available(chain[0]) == nil ? "" : chain.compactMap(available).joined(separator: ",")
            record.plannerFallback = available(old.plannerFallback)
        }
        if old.providerChain != record.providerChain || old.preferredPlannerModel != record.preferredPlannerModel ||
            old.plannerFallback != record.plannerFallback {
            record.savedRouteDigest = nil; record.pairedRouteDigest = nil
        }
        if !record.subscriptionAllowCloud || record.providerManagedPlannerModel != record.preferredPlannerModel {
            record.providerManagedPlannerModel = nil
        }
    }

    public nonisolated static func localOnly(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: "canopy.localOnly") as? Bool ?? true
    }

    private static func valid(_ record: Record) -> Bool {
        record.version == 2 && record.revision >= 0 && record.revision < Int.max &&
            (record.draft.map { $0.maxSpendUSD.isFinite && $0.maxSpendUSD > 0 } ?? true) &&
            record.maxSpendUSD.isFinite && record.maxSpendUSD > 0 &&
            BrainIntegrationMode(rawValue: record.integration) != nil
    }

    /// Read both copies even between a v2 commit and its last compatibility write.
    public var effective: Record {
        guard !unreadable, defaults.data(forKey: Self.key) == saved, Self.legacyTypesAreValid(defaults) else {
            var denied = Record()
            denied.confirmations = false
            return denied
        }
        var current = value
        respectRevocations(&current)
        return current
    }

    private func repairRestrictions(_ record: Record) {
        if record.localOnly { defaults.set(true, forKey: "canopy.localOnly") }
        if !record.driveConsent { defaults.set(false, forKey: "canopy.driveConsent") }
        if !record.confirmations { defaults.set(false, forKey: "canopy.confirmations") }
        if !record.subscriptionAllowCloud { defaults.set(false, forKey: "canopy.subscriptionAllowCloud") }
        if record.providerManagedPlannerModel == nil { defaults.removeObject(forKey: "canopy.providerManagedPlannerModel") }
        let oldCap = defaults.object(forKey: "canopy.maxSpendUSD") as? Double ?? 2
        if oldCap > record.maxSpendUSD {
            defaults.set(record.maxSpendUSD, forKey: "canopy.maxSpendUSD")
        }
    }

    private func respectRevocations(_ next: inout Record) {
        let cap = defaults.double(forKey: "canopy.maxSpendUSD")
        if cap > 0 && cap < next.maxSpendUSD {
            next.maxSpendUSD = cap
            next.savedRouteDigest = nil; next.pairedRouteDigest = nil
        }
        let legacyRoutes = defaults.data(forKey: FirstRunSetupModel.roleRoutesDefaultsKey)
        let routesChanged = legacyRoutes != next.savedRoutes
        func planner(_ data: Data?) -> RoleRouteConfiguration? {
            guard let data else { return RouteCatalog.noModel(for: .planning) }
            guard let routes = try? JSONDecoder().decode([RouteRole: RoleRouteConfiguration].self, from: data) else { return nil }
            return routes[.planning] ?? RouteCatalog.noModel(for: .planning)
        }
        let plannerChanged = routesChanged && planner(legacyRoutes) != planner(next.savedRoutes)
        if routesChanged { next.savedRoutes = nil }
        if (defaults.string(forKey: "canopy.providerChain") ?? "") != next.providerChain ||
            defaults.string(forKey: "canopy.preferredPlannerModel") != next.preferredPlannerModel ||
            defaults.string(forKey: "canopy.plannerFallback") != next.plannerFallback ||
            plannerChanged ||
            (defaults.string(forKey: "canopy.integrationMode") ?? BrainIntegrationMode.canopyUsesPlanner.rawValue) != next.integration {
            // Neither route is confirmed. Require a new selection before sending anything.
            next.needsRouteSelection = true
            next.providerChain = ""
            next.preferredPlannerModel = nil
            next.plannerFallback = nil
            next.savedRoutes = nil
            next.savedRouteDigest = nil; next.pairedRouteDigest = nil
            next.localOnly = true
        }
        // Older settings surfaces may still revoke access between saves.
        // Never let an unrelated preference update restore an old grant.
        if !next.localOnly && Self.localOnly(defaults) { next.localOnly = true; next.savedRouteDigest = nil; next.pairedRouteDigest = nil }
        if !defaults.bool(forKey: "canopy.driveConsent") { next.driveConsent = false }
        if next.localOnly || !defaults.bool(forKey: "canopy.subscriptionAllowCloud") {
            next.subscriptionAllowCloud = false
        }
        if !next.subscriptionAllowCloud ||
            defaults.string(forKey: "canopy.providerManagedPlannerModel") != next.providerManagedPlannerModel {
            next.providerManagedPlannerModel = nil
        }
        if defaults.object(forKey: "canopy.confirmations") as? Bool == false { next.confirmations = false }
    }

    @discardableResult
    public func update(_ change: (inout Record) -> Void) -> Bool {
        guard !unreadable, defaults.data(forKey: Self.key) == saved, Self.legacyTypesAreValid(defaults) else { return false }
        var next = value
        respectRevocations(&next)
        change(&next)
        if value.step == .finished || defaults.bool(forKey: Self.completedKey) { next.step = .finished }
        if next.step == .finished { next.draft = nil }
        if next.step == .finished || next.preferredPlannerModel != value.preferredPlannerModel ||
            next.hostedModel != value.hostedModel {
            next.setupCheckedModel = nil
        }
        if !value.localOnly && !next.localOnly {
            let previous = Set(value.plannerRoutes.companies ?? [])
            if next.plannerRoutes.companies.map({ !Set($0).isSubset(of: previous) }) ?? true {
                next.localOnly = true
            }
        }
        if !next.providerChain.isEmpty || next.preferredPlannerModel != nil { next.needsRouteSelection = nil }
        if next.hostedModel != value.hostedModel || next.providerChain != value.providerChain || next.preferredPlannerModel != value.preferredPlannerModel ||
            next.plannerFallback != value.plannerFallback ||
            next.localOnly != value.localOnly || next.maxSpendUSD != value.maxSpendUSD ||
            next.integration != value.integration || next.subscriptionAllowCloud != value.subscriptionAllowCloud {
            next.savedRouteDigest = nil; next.pairedRouteDigest = nil
        }
        if next.localOnly { next.subscriptionAllowCloud = false }
        return save(next)
    }

    /// Only the explicit recovery button may replace an unknown record.
    @discardableResult
    public func startFresh() -> Bool {
        var record = Record()
        if defaults.bool(forKey: Self.completedKey) { record.step = .finished }
        return save(record)
    }

    private func save(_ incoming: Record, consumingDraft: Bool = false) -> Bool {
        var record = incoming
        if record.step == .finished { record.setupDecisionRecorded = true }
        if record.localOnly { record.subscriptionAllowCloud = false }
        normalizeModels(&record)
        if record.localOnly {
            record.confirmedCompanies = nil
        } else if saved != nil && value.localOnly {
            guard let names = record.plannerRoutes.companies else { return false }
            record.confirmedCompanies = names
        } else if !record.plannerRoutes.confirmed {
            record.localOnly = true
            record.subscriptionAllowCloud = false
            record.providerManagedPlannerModel = nil
            record.savedRouteDigest = nil; record.pairedRouteDigest = nil
        }
        guard Self.valid(record) else { return false }
        guard record.revision < Int.max - 1 else { return false }
        record.revision += 1
        guard let data = try? JSONEncoder().encode(record) else { return false }
        // Revoke before committing, including when the next launch is an older build.
        // A failed commit can leave a restriction in place, never a new grant.
        repairRestrictions(record)
        defaults.set(data, forKey: Self.key)
        guard let read = defaults.data(forKey: Self.key), read == data,
              (try? JSONDecoder().decode(Record.self, from: read)) == record else { return false }
        saved = data
        if record.step == .finished { defaults.set(true, forKey: Self.completedKey) }
        if consumingDraft { defaults.removeObject(forKey: Self.draftKey) }
        // Compatibility mirrors until the onboarding and Settings screens switch.
        defaults.set(record.autoStartBrain, forKey: "canopy.autoStartBrain")
        defaults.set(record.showAgentCursor, forKey: "canopy.showAgentCursor")
        defaults.set(record.cursorSpeed, forKey: "canopy.cursorSpeed")
        defaults.set(record.savedInputs, forKey: FirstRunSetupModel.inputPrefsDefaultsKey)
        defaults.set(record.savedRoutes, forKey: FirstRunSetupModel.roleRoutesDefaultsKey)
        defaults.set(record.driveConsent, forKey: "canopy.driveConsent")
        defaults.set(record.confirmations, forKey: "canopy.confirmations")
        defaults.set(record.subscriptionAllowCloud, forKey: "canopy.subscriptionAllowCloud")
        defaults.set(record.integration, forKey: "canopy.integrationMode")
        defaults.set(record.maxSpendUSD, forKey: "canopy.maxSpendUSD")
        defaults.set(record.providerChain, forKey: "canopy.providerChain")
        defaults.set(record.preferredPlannerModel, forKey: "canopy.preferredPlannerModel")
        defaults.set(record.plannerFallback, forKey: "canopy.plannerFallback")
        defaults.set(record.providerManagedPlannerModel, forKey: "canopy.providerManagedPlannerModel")
        defaults.set(record.savedRouteDigest, forKey: "canopy.savedRouteDigest")
        defaults.set(record.localOnly, forKey: "canopy.localOnly")
        value = record
        unreadable = false
        return true
    }
}
