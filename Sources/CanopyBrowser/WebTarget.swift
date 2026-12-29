import Foundation

public enum WebTarget: String, CaseIterable, Identifiable, Sendable {
    case maps = "Route"
    case music = "Music"
    case weather = "Weather"
    case video = "YouTube"
    case rail = "Trains"
    case form = "Form"

    static let lookupTargets = allCases.filter { $0 != .form }

    public var id: String { rawValue }

    public var seed: String {
        switch self {
        case .maps: "Bengaluru"
        case .music: "Royalty-free music"
        case .weather: "Bangalore weather now"
        case .video: "Varun Mayya Build What Moves India finale"
        case .form: ""
        case .rail: "Bengaluru to Mysore"
        }
    }

    public var prompt: String {
        switch self {
        case .maps: "Starting point"
        case .music: "Pixabay"
        case .weather: "Weather search"
        case .video: "Channel or video"
        case .form: "HTTPS address"
        case .rail: "ixigo"
        }
    }

    public var editable: Bool { self == .maps || self == .video || self == .weather }

    public func destination(_ text: String) -> URL? {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !editable || (!query.isEmpty && query.count <= 512) else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        switch self {
        case .form:
            guard let url = URL(string: query, encodingInvalidCharacters: false), Self.permitted(url),
                  !Self.humanCheck(url, title: nil) else { return nil }
            return url
        case .maps:
            components.host = "www.google.com"
            components.path = "/maps/dir/"
            components.queryItems = [
                URLQueryItem(name: "api", value: "1"),
                URLQueryItem(name: "origin", value: query),
                URLQueryItem(name: "destination", value: "Kempegowda International Airport, Bengaluru"),
                URLQueryItem(name: "travelmode", value: "driving")
            ]
        case .music:
            components.host = "pixabay.com"
            components.path = "/music/"
        case .weather:
            components.host = "www.google.com"
            components.path = "/search"
            components.queryItems = [URLQueryItem(name: "q", value: query)]
        case .video:
            components.host = "www.youtube.com"
            components.path = "/results"
            components.queryItems = [URLQueryItem(name: "search_query", value: query)]
        case .rail:
            components.host = "www.ixigo.com"
            components.path = "/by-train-rail/bengaluru-to-mysore-by-train"
        }
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    public static func railDestination(dateISO: String? = nil) -> URL? {
        guard let base = WebTarget.rail.destination("") else { return nil }
        guard let dateISO else { return base }
        guard isValidISODate(dateISO),
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        components.queryItems = [URLQueryItem(name: "date", value: dateISO)]
        return components.url
    }

    public static func isValidISODate(_ value: String) -> Bool {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1900...2100).contains(year) else { return false }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let comps = DateComponents(year: year, month: month, day: day)
        guard let date = cal.date(from: comps) else { return false }
        let back = cal.dateComponents([.year, .month, .day], from: date)
        return back.year == year && back.month == month && back.day == day
    }

    public static func origin(of url: URL?) -> String? {
        guard permitted(url), let url, let host = url.host?.lowercased(),
              let scheme = url.scheme?.lowercased() else { return nil }
        if let port = url.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    public static func permitted(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host,
              !host.isEmpty, url.user == nil, url.password == nil else { return false }
        return true
    }

    public static func humanCheck(_ url: URL?, title: String?) -> Bool {
        let host = url?.host?.lowercased() ?? ""
        let path = url?.path.lowercased() ?? ""
        let title = title?.lowercased() ?? ""
        if path.hasPrefix("/sorry/") || path.contains("/captcha") ||
            host == "accounts.google.com" || path.hasPrefix("/signin") || path.hasPrefix("/login") {
            return true
        }
        if ["verify you are human", "just a moment", "security check", "captcha", "unusual traffic"]
            .contains(where: { title.contains($0) }) {
            return true
        }
        return title.range(of: #"\b(?:sign|log)\s*in\b"#, options: .regularExpression) != nil
    }
}

/// Canonical identity of a browser profile (e.g. Chrome Work vs Personal, Safari Profile, or Canopy WebKit).
public struct BrowserProfile: Codable, Sendable, Equatable, Hashable {
    public let id: String
    public let name: String
    public let browserBundleID: String
    public let accountEmail: String?

    public init(
        id: String,
        name: String,
        browserBundleID: String,
        accountEmail: String? = nil
    ) {
        self.id = id
        self.name = name
        self.browserBundleID = browserBundleID
        self.accountEmail = accountEmail
    }

    public func matchesQuery(_ raw: String) -> Bool {
        let needle = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty, needle != "*" else { return false }
        if id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == needle { return true }
        if name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == needle { return true }
        if let email = accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !email.isEmpty, email == needle {
            return true
        }
        return false
    }
}

/// Full native identity binding for a specific browser tab inside a specific window and profile.
/// Title or tab index alone never suffices when multiple profiles or windows exist.
public struct BrowserTabIdentity: Codable, Sendable, Equatable, Hashable {
    public let profile: BrowserProfile
    public let windowID: UInt32
    public let tabID: String
    public let tabIndex: Int?
    public let title: String
    public let url: URL
    public let isActiveTab: Bool
    public let isFocusedWindow: Bool
    public let isPrivateOrIncognito: Bool

    public init(
        profile: BrowserProfile,
        windowID: UInt32,
        tabID: String,
        tabIndex: Int? = nil,
        title: String,
        url: URL,
        isActiveTab: Bool = true,
        isFocusedWindow: Bool = true,
        isPrivateOrIncognito: Bool = false
    ) {
        self.profile = profile
        self.windowID = windowID
        self.tabID = tabID
        self.tabIndex = tabIndex
        self.title = title
        self.url = url
        self.isActiveTab = isActiveTab
        self.isFocusedWindow = isFocusedWindow
        self.isPrivateOrIncognito = isPrivateOrIncognito
    }

    public var origin: String? {
        WebTarget.origin(of: url)
    }
}

public struct BrowserTargetRequest: Sendable, Equatable {
    public let requiredProfileQuery: String?
    public let requiredProfileID: String?
    public let expectedBrowserBundleID: String?
    public let expectedWindowID: UInt32?
    public let expectedTabID: String?
    public let expectedTitle: String?
    public let expectedOrigin: String?
    public let expectedURL: URL?
    public let requireActiveTab: Bool
    public let allowPrivateWindow: Bool

    public init(
        requiredProfileQuery: String? = nil,
        requiredProfileID: String? = nil,
        expectedBrowserBundleID: String? = nil,
        expectedWindowID: UInt32? = nil,
        expectedTabID: String? = nil,
        expectedTitle: String? = nil,
        expectedOrigin: String? = nil,
        expectedURL: URL? = nil,
        requireActiveTab: Bool = false,
        allowPrivateWindow: Bool = false
    ) {
        self.requiredProfileQuery = requiredProfileQuery
        self.requiredProfileID = requiredProfileID
        self.expectedBrowserBundleID = expectedBrowserBundleID
        self.expectedWindowID = expectedWindowID
        self.expectedTabID = expectedTabID
        self.expectedTitle = expectedTitle
        self.expectedOrigin = expectedOrigin
        self.expectedURL = expectedURL
        self.requireActiveTab = requireActiveTab
        self.allowPrivateWindow = allowPrivateWindow
    }
}

public enum BrowserTargetBlocker: Error, LocalizedError, Sendable, Equatable {
    case invalidRequest(String)
    case missingProfile(requested: String)
    case wrongProfile(expected: String, actual: String)
    case ambiguousProfile(requested: String, matchingProfiles: [BrowserProfile])
    case ambiguousTab(title: String, matchingTabs: [BrowserTabIdentity])
    case tabSwappedOrMoved(expectedTabID: String, actualTabID: String?)
    case profileSwapped(expectedProfileID: String, actualProfileID: String)
    case originMismatch(expected: String, actual: String?)
    case humanChallengeDetected(url: URL?, title: String?)
    case privateWindowBlocked
    case noMatchingTab

    public var errorDescription: String? {
        switch self {
        case .invalidRequest(let detail):
            "Invalid browser target request: \(detail)"
        case .missingProfile(let requested):
            "Requested browser profile '\(requested)' is not available."
        case .wrongProfile(let expected, let actual):
            "Targeted window belongs to profile '\(actual)', expected '\(expected)'."
        case .ambiguousProfile(let requested, let matching):
            "Multiple browser profiles match '\(requested)' (\(matching.map(\.name).joined(separator: ", "))); ask the user which profile to use."
        case .ambiguousTab(let title, let tabs):
            "Multiple tabs/windows match '\(title)' across \(tabs.count) tabs; disambiguation required."
        case .tabSwappedOrMoved(let expected, _):
            "Bound browser tab '\(expected)' swapped or closed before action."
        case .profileSwapped(let expected, let actual):
            "Active browser profile changed from '\(expected)' to '\(actual)'."
        case .originMismatch(let expected, let actual):
            "Browser origin changed from '\(expected)' to '\(actual ?? "none")'."
        case .humanChallengeDetected:
            "Sign-in or human verification challenge detected; hand back control to the user."
        case .privateWindowBlocked:
            "Private/incognito browser window is blocked for this profile request."
        case .noMatchingTab:
            "No matching browser tab found."
        }
    }
}

public enum BrowserTargetResolution: Sendable, Equatable {
    case matched(BrowserTabIdentity)
    case blocked(BrowserTargetBlocker)

    public var tab: BrowserTabIdentity? {
        if case .matched(let tab) = self { return tab }
        return nil
    }

    public var blocker: BrowserTargetBlocker? {
        if case .blocked(let blocker) = self { return blocker }
        return nil
    }
}

/// Deterministic disambiguator that distinguishes multiple browser profiles and windows
/// sharing identical page titles, and blocks wrong-profile or ambiguous-tab operations.
public enum BrowserTargetResolver {
    public static func normalizeTitle(_ title: String) -> String {
        title.split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .precomposedStringWithCanonicalMapping
            .lowercased()
    }

    public static func resolve(
        request: BrowserTargetRequest,
        candidates: [BrowserTabIdentity]
    ) -> BrowserTargetResolution {
        if let query = request.requiredProfileQuery,
           query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || query.contains("*") {
            return .blocked(.invalidRequest("Empty or wildcard profile selector is forbidden."))
        }
        if let id = request.requiredProfileID,
           id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || id.contains("*") {
            return .blocked(.invalidRequest("Empty or wildcard profile ID is forbidden."))
        }

        var pool = candidates
        if let expectedBundle = request.expectedBrowserBundleID?.lowercased() {
            pool = pool.filter { $0.profile.browserBundleID.lowercased() == expectedBundle }
            if pool.isEmpty { return .blocked(.noMatchingTab) }
        }

        // 1. Profile disambiguation (never guess or fall back to another profile).
        var profileScoped = pool
        if let requiredID = request.requiredProfileID {
            profileScoped = pool.filter { $0.profile.id == requiredID }
            if profileScoped.isEmpty {
                let distinctProfiles = uniqueProfiles(in: pool)
                if distinctProfiles.count == 1, let only = distinctProfiles.first {
                    return .blocked(.wrongProfile(expected: requiredID, actual: only.id))
                }
                return .blocked(.missingProfile(requested: requiredID))
            }
        } else if let query = request.requiredProfileQuery {
            let distinctProfiles = uniqueProfiles(in: pool)
            let matchingProfiles = distinctProfiles.filter { $0.matchesQuery(query) }
            if matchingProfiles.count > 1 {
                return .blocked(.ambiguousProfile(requested: query, matchingProfiles: matchingProfiles))
            }
            guard let targetProfile = matchingProfiles.first else {
                if distinctProfiles.count == 1, let only = distinctProfiles.first {
                    return .blocked(.wrongProfile(expected: query, actual: only.name))
                }
                return .blocked(.missingProfile(requested: query))
            }
            profileScoped = pool.filter { $0.profile.id == targetProfile.id }
        }

        // 2. Tab ID binding (when re-targeting an already observed tab).
        if let expectedTabID = request.expectedTabID {
            let idMatches = profileScoped.filter { $0.tabID == expectedTabID }
            if idMatches.isEmpty {
                if let crossProfile = pool.first(where: { $0.tabID == expectedTabID }) {
                    let expected = request.requiredProfileID ?? request.requiredProfileQuery ?? ""
                    return .blocked(.wrongProfile(expected: expected, actual: crossProfile.profile.id))
                }
                let activeID = profileScoped.first(where: \.isActiveTab)?.tabID
                return .blocked(.tabSwappedOrMoved(expectedTabID: expectedTabID, actualTabID: activeID))
            }
            if idMatches.count > 1 {
                return .blocked(.ambiguousTab(title: request.expectedTitle ?? "", matchingTabs: idMatches))
            }
            guard let tab = idMatches.first else { return .blocked(.noMatchingTab) }
            return validateSingleMatch(tab, request: request)
        }

        // 3. Attribute-based filtering inside the profile scope.
        var matches = profileScoped
        if let expectedWindowID = request.expectedWindowID {
            matches = matches.filter { $0.windowID == expectedWindowID }
            if matches.isEmpty { return .blocked(.noMatchingTab) }
        }
        if let expectedURL = request.expectedURL {
            matches = matches.filter { $0.url == expectedURL }
            if matches.isEmpty { return .blocked(.noMatchingTab) }
        }
        if let expectedOrigin = request.expectedOrigin?.lowercased() {
            let beforeOrigin = matches
            matches = matches.filter { $0.origin?.lowercased() == expectedOrigin }
            if matches.isEmpty {
                if beforeOrigin.count == 1, let single = beforeOrigin.first {
                    return .blocked(.originMismatch(expected: expectedOrigin, actual: single.origin))
                }
                return .blocked(.noMatchingTab)
            }
        }
        if request.requireActiveTab {
            let activeMatches = matches.filter(\.isActiveTab)
            if activeMatches.isEmpty { return .blocked(.noMatchingTab) }
            matches = activeMatches
        }

        if let expectedTitle = request.expectedTitle {
            let targetTitle = normalizeTitle(expectedTitle)
            // WebKit can finish navigation before publishing its title. A blank
            // title in the remaining scope cannot establish another tab's uniqueness.
            let hasUnknownTitle = matches.contains { normalizeTitle($0.title).isEmpty }
            matches = matches.filter { normalizeTitle($0.title) == targetTitle }
            if matches.count == 1 && hasUnknownTitle { return .blocked(.noMatchingTab) }
        }

        // If matching tabs span multiple distinct profiles and the caller did NOT specify a profile,
        // block rather than silently picking whichever window happens to be focused.
        let matchingProfiles = uniqueProfiles(in: matches)
        if request.requiredProfileID == nil && request.requiredProfileQuery == nil && matchingProfiles.count > 1 {
            let desc = request.expectedTitle ?? request.expectedOrigin ?? "tab"
            return .blocked(.ambiguousProfile(requested: desc, matchingProfiles: matchingProfiles))
        }

        // Even within a single profile, multiple windows/tabs with identical titles must disambiguate.
        if matches.count > 1 {
            let titleDesc = request.expectedTitle ?? matches.first?.title ?? ""
            return .blocked(.ambiguousTab(title: titleDesc, matchingTabs: matches))
        }

        guard let unique = matches.first else {
            return .blocked(.noMatchingTab)
        }
        return validateSingleMatch(unique, request: request)
    }

    /// Revalidates an already-bound tab immediately before performing any action or readback.
    public static func revalidate(
        bound: BrowserTabIdentity,
        currentCandidates: [BrowserTabIdentity],
        requireActiveTab: Bool = false,
        expectedOrigin: String? = nil
    ) -> BrowserTargetResolution {
        let sameTabID = currentCandidates.filter { $0.tabID == bound.tabID }
        guard sameTabID.count <= 1 else {
            return .blocked(.ambiguousTab(title: bound.title, matchingTabs: sameTabID))
        }
        guard let current = sameTabID.first else {
            let activeOther = currentCandidates.first(where: { $0.isActiveTab && $0.isFocusedWindow })
                ?? currentCandidates.first(where: \.isActiveTab)
            if let activeOther, activeOther.profile.id != bound.profile.id {
                return .blocked(.profileSwapped(expectedProfileID: bound.profile.id, actualProfileID: activeOther.profile.id))
            }
            return .blocked(.tabSwappedOrMoved(expectedTabID: bound.tabID, actualTabID: activeOther?.tabID))
        }
        if current.profile.id != bound.profile.id || current.profile.browserBundleID != bound.profile.browserBundleID {
            return .blocked(.profileSwapped(expectedProfileID: bound.profile.id, actualProfileID: current.profile.id))
        }
        if current.windowID != bound.windowID {
            return .blocked(.tabSwappedOrMoved(expectedTabID: bound.tabID, actualTabID: current.tabID))
        }
        if requireActiveTab && !current.isActiveTab {
            let activeOther = currentCandidates.first(where: { $0.windowID == bound.windowID && $0.isActiveTab })
            return .blocked(.tabSwappedOrMoved(expectedTabID: bound.tabID, actualTabID: activeOther?.tabID))
        }
        let targetOrigin = (expectedOrigin ?? bound.origin)?.lowercased()
        if let targetOrigin, current.origin?.lowercased() != targetOrigin {
            return .blocked(.originMismatch(expected: targetOrigin, actual: current.origin))
        }
        if !WebTarget.permitted(current.url) {
            return .blocked(.originMismatch(expected: targetOrigin ?? "https", actual: current.url.scheme))
        }
        if WebTarget.humanCheck(current.url, title: current.title) {
            return .blocked(.humanChallengeDetected(url: current.url, title: current.title))
        }
        if current.isPrivateOrIncognito != bound.isPrivateOrIncognito {
            return .blocked(.privateWindowBlocked)
        }
        return .matched(current)
    }

    private static func validateSingleMatch(
        _ tab: BrowserTabIdentity,
        request: BrowserTargetRequest
    ) -> BrowserTargetResolution {
        if let expectedWindow = request.expectedWindowID, tab.windowID != expectedWindow {
            return .blocked(.tabSwappedOrMoved(expectedTabID: tab.tabID, actualTabID: tab.tabID))
        }
        if let expectedOrigin = request.expectedOrigin?.lowercased(),
           tab.origin?.lowercased() != expectedOrigin {
            return .blocked(.originMismatch(expected: expectedOrigin, actual: tab.origin))
        }
        if let expectedURL = request.expectedURL, tab.url != expectedURL {
            return .blocked(.originMismatch(expected: expectedURL.absoluteString, actual: tab.url.absoluteString))
        }
        if let expectedTitle = request.expectedTitle,
           normalizeTitle(tab.title) != normalizeTitle(expectedTitle) {
            return .blocked(.noMatchingTab)
        }
        if !WebTarget.permitted(tab.url) {
            return .blocked(.originMismatch(expected: "https", actual: tab.url.scheme))
        }
        if WebTarget.humanCheck(tab.url, title: tab.title) {
            return .blocked(.humanChallengeDetected(url: tab.url, title: tab.title))
        }
        if tab.isPrivateOrIncognito && !request.allowPrivateWindow {
            return .blocked(.privateWindowBlocked)
        }
        if request.requireActiveTab && !tab.isActiveTab {
            return .blocked(.tabSwappedOrMoved(expectedTabID: tab.tabID, actualTabID: nil))
        }
        return .matched(tab)
    }

    private static func uniqueProfiles(in tabs: [BrowserTabIdentity]) -> [BrowserProfile] {
        var seen = Set<String>()
        var out: [BrowserProfile] = []
        for tab in tabs where seen.insert(tab.profile.id).inserted {
            out.append(tab.profile)
        }
        return out
    }
}
