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
        public var draft: Proposal?
        public var localOnly = true
        public var driveConsent = false
        public var confirmations = true
        public var subscriptionAllowCloud = false
        public var integration = BrainIntegrationMode.canopyUsesPlanner.rawValue
        public var maxSpendUSD = 2.0
        public var providerChain = ""
        public var preferredPlannerModel: String?
        public var plannerFallback: String?
        public var providerManagedPlannerModel: String?
        public var savedRouteDigest: String?
        public init() {}
    }

    @Published public private(set) var value = Record()
    @Published public private(set) var unreadable = false
    private let defaults: UserDefaults
    private var saved: Data?

    public init(defaults: UserDefaults, hasPriorData: Bool = false,
                modelExists: (String) -> Bool = { _ in true }) {
        self.defaults = defaults
        func model(_ raw: String?) -> String? {
            guard let raw, let selection = PlannerModelSelection(providerSpec: raw),
                  selection.routeID != "fake", modelExists(selection.providerSpec) else { return nil }
            return selection.providerSpec
        }
        if defaults.object(forKey: Self.key) != nil {
            guard let data = defaults.data(forKey: Self.key),
                  var record = try? JSONDecoder().decode(Record.self, from: data),
                  Self.valid(record) else { unreadable = true; return }
            saved = data
            value = record
            // Pre-release v2 stores can still contain an unavailable explicit
            // choice. Repair before writing any compatibility mirrors.
            if let preferred = record.preferredPlannerModel, model(preferred) == nil {
                record.preferredPlannerModel = nil
                record.providerChain = ""
                record.plannerFallback = nil
                record.providerManagedPlannerModel = nil
                record.savedRouteDigest = nil
            }
            respectRevocations(&record)
            if defaults.bool(forKey: Self.completedKey), record.step != .finished {
                record.step = .finished
                record.draft = nil
            }
            if record != value {
                value = record
                if !save(record) { unreadable = true }
            }
            return
        }
        var record = Record()
        if defaults.bool(forKey: Self.completedKey) {
            record.step = .finished
        } else if defaults.object(forKey: Self.draftKey) != nil {
            struct Draft: Decodable {
                let autoResume: Bool
                let page: SetupPage
                let routes: [RouteRole: RoleRouteConfiguration]
                let localOnly: Bool
                let cap: Double
                let inputs: InputModalityPreferences
            }
            guard let data = defaults.data(forKey: Self.draftKey),
                  let old = try? JSONDecoder().decode(Draft.self, from: data) else {
                unreadable = true
                return
            }
            if old.autoResume {
                let selection = model(old.routes[.planning]?.providerSpec)
                record.draft = Proposal(model: selection, localOnly: old.localOnly,
                                        maxSpendUSD: old.cap, inputs: old.inputs)
                switch old.page {
                case .agent, .share: record.step = .model
                case .permissions, .voice: record.step = .permissions
                case .practice: record.step = .firstTask
                }
            } else { record.step = .finished }
        } else if hasPriorData || defaults.dictionaryRepresentation().keys.contains(where: { $0.hasPrefix("canopy.") }) {
            record.step = .finished
        }
        record.localOnly = Self.localOnly(defaults)
        record.driveConsent = defaults.bool(forKey: "canopy.driveConsent")
        record.confirmations = defaults.object(forKey: "canopy.confirmations") as? Bool ?? true
        record.subscriptionAllowCloud = !record.localOnly && defaults.bool(forKey: "canopy.subscriptionAllowCloud")
        record.integration = defaults.string(forKey: "canopy.integrationMode") ?? record.integration
        let cap = defaults.double(forKey: "canopy.maxSpendUSD")
        if cap > 0 { record.maxSpendUSD = cap }
        let oldChain = defaults.string(forKey: "canopy.providerChain") ?? ""
        let models = oldChain.split(separator: ",").map { model(String($0)) }
        // Never silently promote a fallback to an absent primary.
        if models.first.flatMap({ $0 }) != nil {
            record.providerChain = models.compactMap { $0 }.joined(separator: ",")
        }
        let preferredKey = "canopy.preferredPlannerModel"
        record.preferredPlannerModel = model(defaults.string(forKey: preferredKey))
        // Removing an unavailable explicit selection also removes the marker
        // that kept an older provider chain dormant at runtime.
        let lostSelection = defaults.object(forKey: preferredKey) != nil && record.preferredPlannerModel == nil
        if lostSelection {
            record.providerChain = ""
        } else {
            record.plannerFallback = model(defaults.string(forKey: "canopy.plannerFallback"))
        }
        if let preferred = record.preferredPlannerModel,
           defaults.string(forKey: "canopy.providerManagedPlannerModel") == preferred {
            record.providerManagedPlannerModel = preferred
        }
        if !lostSelection, oldChain == record.providerChain {
            record.savedRouteDigest = defaults.string(forKey: "canopy.savedRouteDigest")
        }
        if !save(record) { unreadable = true }
    }

    public static func localOnly(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: "canopy.localOnly") as? Bool ?? true
    }

    private static func valid(_ record: Record) -> Bool {
        record.version == 2 && record.revision >= 0 && record.revision < Int.max &&
            record.maxSpendUSD.isFinite && record.maxSpendUSD > 0 &&
            BrainIntegrationMode(rawValue: record.integration) != nil
    }

    private func respectRevocations(_ next: inout Record) {
        // Older settings surfaces may still revoke access between saves.
        // Never let an unrelated preference update restore an old grant.
        if Self.localOnly(defaults) { next.localOnly = true }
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
        guard !unreadable, defaults.data(forKey: Self.key) == saved else { return false }
        var next = value
        respectRevocations(&next)
        change(&next)
        if value.step == .finished || defaults.bool(forKey: Self.completedKey) { next.step = .finished }
        if next.step == .finished { next.draft = nil }
        if next.localOnly { next.subscriptionAllowCloud = false }
        return save(next)
    }

    /// Transitional handoff from a successful, explicit legacy setup commit.
    @discardableResult
    public func acceptCompletedSetup() -> Bool {
        guard defaults.bool(forKey: Self.completedKey) else { return false }
        return update { next in
            next.step = .finished
            next.localOnly = Self.localOnly(defaults)
            next.driveConsent = defaults.bool(forKey: "canopy.driveConsent")
            next.integration = defaults.string(forKey: "canopy.integrationMode") ?? next.integration
            next.maxSpendUSD = defaults.double(forKey: "canopy.maxSpendUSD")
            next.preferredPlannerModel = nil
            next.plannerFallback = nil
            next.providerManagedPlannerModel = nil
            next.savedRouteDigest = nil
            let chain = defaults.string(forKey: "canopy.providerChain") ?? ""
            next.providerChain = chain.split(separator: ",").contains { $0.lowercased().hasPrefix("fake:") } ? "" : chain
        }
    }

    /// Only the explicit recovery button may replace an unknown record.
    @discardableResult
    public func startFresh() -> Bool {
        var record = Record()
        if defaults.bool(forKey: Self.completedKey) { record.step = .finished }
        return save(record)
    }

    private func save(_ incoming: Record) -> Bool {
        var record = incoming
        if record.localOnly { record.subscriptionAllowCloud = false }
        if !record.subscriptionAllowCloud || record.providerManagedPlannerModel != record.preferredPlannerModel {
            record.providerManagedPlannerModel = nil
        }
        guard Self.valid(record) else { return false }
        record.revision += 1
        guard let data = try? JSONEncoder().encode(record) else { return false }
        defaults.set(data, forKey: Self.key)
        guard let read = defaults.data(forKey: Self.key), read == data,
              (try? JSONDecoder().decode(Record.self, from: read)) == record else { return false }
        saved = data
        if record.step == .finished { defaults.set(true, forKey: Self.completedKey) }
        defaults.removeObject(forKey: Self.draftKey)
        // Compatibility mirrors until the onboarding and Settings screens switch.
        defaults.set(record.localOnly, forKey: "canopy.localOnly")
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
        value = record
        unreadable = false
        return true
    }
}
