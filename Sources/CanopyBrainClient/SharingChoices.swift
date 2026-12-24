import Foundation

/// What a company may receive in addition to the request and the names of buttons and fields.
public enum SharingKind: String, CaseIterable, Sendable {
    /// Names, file names and text on screen.
    case text
    /// Pictures of the window Pip is using.
    case pictures
    /// The user's reviewed notes about an app.
    case notes
}

/// The company behind a model route. Must match COMPANIES in brain/src/canopy_brain/sharing.py.
public enum SharingCompany: String, CaseIterable, Sendable {
    case openai, anthropic, google, xai, openrouter

    public var name: String {
        switch self {
        case .openai: "OpenAI"
        case .anthropic: "Anthropic"
        case .google: "Google"
        case .xai: "xAI"
        case .openrouter: "OpenRouter"
        }
    }

    public init?(name: String) {
        guard let match = Self.allCases.first(where: { $0.name == name }) else { return nil }
        self = match
    }

    public init?(providerSpec: String) {
        switch PlannerModelSelection(providerSpec: providerSpec)?.routeID {
        case "openai", "openai-realtime", "codex-app-server", "codex-acp": self = .openai
        case "anthropic", "claude-code": self = .anthropic
        case "gemini", "antigravity-acp": self = .google
        case "xai", "grok-acp": self = .xai
        case "openrouter": self = .openrouter
        default: return nil
        }
    }
}

/// Saved per-company choices. Everything is off until the user turns it on, and anything
/// missing, damaged or unknown reads as off without making other settings unreadable.
public struct SharingChoices: Codable, Equatable, Sendable {
    private var allowed: [SharingCompany: Set<SharingKind>] = [:]

    public init() {}

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: Decoder) {
        guard let root = try? decoder.container(keyedBy: Key.self) else { return }
        for company in SharingCompany.allCases {
            guard let saved = try? root.nestedContainer(keyedBy: Key.self, forKey: Key(stringValue: company.rawValue))
            else { continue }
            for kind in SharingKind.allCases
                where (try? saved.decode(Bool.self, forKey: Key(stringValue: kind.rawValue))) == true {
                set(kind, company, true)
            }
        }
    }

    public func encode(to encoder: Encoder) throws {
        var root = encoder.container(keyedBy: Key.self)
        for (company, kinds) in wire { try root.encode(kinds, forKey: Key(stringValue: company)) }
    }

    /// The same shape is saved and sent to the local brain with each observation.
    var wire: [String: [String: Bool]] {
        allowed.reduce(into: [:]) { result, entry in
            result[entry.key.rawValue] = entry.value.reduce(into: [:]) { $0[$1.rawValue] = true }
        }
    }

    public mutating func set(_ kind: SharingKind, _ company: SharingCompany, _ enabled: Bool) {
        var kinds = allowed[company] ?? []
        if enabled { kinds.insert(kind) } else { kinds.remove(kind) }
        allowed[company] = kinds.isEmpty ? nil : kinds
    }

    public func allows(_ kind: SharingKind, _ company: SharingCompany) -> Bool {
        allowed[company]?.contains(kind) == true
    }

    /// For Settings, by the company name shown there.
    public func allows(_ kind: SharingKind, company name: String) -> Bool {
        SharingCompany(name: name).map { allows(kind, $0) } ?? false
    }

    /// For a model route. Models on this Mac are not affected by company choices.
    public func allows(_ kind: SharingKind, providerSpec: String) -> Bool {
        if let route = PlannerModelSelection(providerSpec: providerSpec)?.routeID,
           ["ollama", "lmstudio", "vllm"].contains(route) { return true }
        return SharingCompany(providerSpec: providerSpec).map { allows(kind, $0) } ?? false
    }

    public func intersection(_ other: Self) -> Self {
        var result = Self()
        for (company, kinds) in allowed {
            for kind in kinds where other.allows(kind, company) { result.set(kind, company, true) }
        }
        return result
    }

    public func subtracting(_ other: Self) -> Self {
        var result = self
        for (company, kinds) in other.allowed { for kind in kinds { result.set(kind, company, false) } }
        return result
    }

    public var companies: Set<SharingCompany> { Set(allowed.keys) }
}
