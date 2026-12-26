import AppKit
import Foundation

/// Parsed semantic version for comparing the installed app against a GitHub release tag.
struct AppVersion: Comparable, Equatable, Sendable {
    let major: Int
    let minor: Int
    let patch: Int
    let prerelease: [String]
    let raw: String

    init?(_ rawString: String) {
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withoutPrefix = (trimmed.hasPrefix("v") || trimmed.hasPrefix("V"))
            ? String(trimmed.dropFirst())
            : trimmed
        let withoutBuild = withoutPrefix.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)[0]
        let parts = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreParts = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(coreParts.count) else { return nil }
        var nums: [Int] = []
        for component in coreParts {
            guard !component.isEmpty, component.allSatisfy(\.isNumber), let value = Int(component) else {
                return nil
            }
            nums.append(value)
        }
        let prereleaseParts: [String]
        if parts.count == 2 {
            let pre = String(parts[1])
            guard !pre.isEmpty else { return nil }
            let split = pre.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard split.allSatisfy({ !$0.isEmpty }) else { return nil }
            prereleaseParts = split
        } else {
            prereleaseParts = []
        }

        self.major = nums[0]
        self.minor = nums.count > 1 ? nums[1] : 0
        self.patch = nums.count > 2 ? nums[2] : 0
        self.prerelease = prereleaseParts
        self.raw = trimmed
    }

    var displayString: String {
        prerelease.isEmpty
            ? "\(major).\(minor).\(patch)"
            : "\(major).\(minor).\(patch)-\(prerelease.joined(separator: "."))"
    }

    static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }
        for (left, right) in zip(lhs.prerelease, rhs.prerelease) {
            if left == right { continue }
            switch (Int(left), Int(right)) {
            case let (l?, r?): return l < r
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return left < right
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

struct UpdateRelease: Equatable, Sendable {
    let version: AppVersion
    let tagName: String
    let title: String
    let publishedAt: Date?
    let releasePageURL: URL
    let hasInstallerAssets: Bool
}

enum UpdateCheckState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(current: AppVersion, checkedAt: Date)
    case updateAvailable(current: AppVersion, release: UpdateRelease, checkedAt: Date)
    case noReleasesYet(current: AppVersion, checkedAt: Date)
    case failed(String)
}

struct UpdateHTTPResponse: Sendable {
    let statusCode: Int
    let body: Data
}

protocol UpdateCheckTransport: Sendable {
    func fetchLatestRelease(url: URL) async throws -> UpdateHTTPResponse
}

/// Ephemeral, cookie-free GitHub release lookup that sends no user, device, OS, or usage data.
struct GitHubUpdateTransport: UpdateCheckTransport {
    private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            guard let url = request.url,
                  url.scheme == "https",
                  url.user == nil,
                  url.password == nil,
                  url.port == nil || url.port == 443,
                  let host = url.host?.lowercased(),
                  host == "api.github.com", url == UpdateCheckService.latestReleaseAPIURL else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    func fetchLatestRelease(url: URL) async throws -> UpdateHTTPResponse {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20

        let session = URLSession(configuration: config, delegate: RedirectGuard(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        // GitHub's REST API requires a User-Agent header; send only the fixed app name,
        // never OS version, hardware model, locale, or user/install identifiers.
        request.setValue("Canopy-UpdateCheck", forHTTPHeaderField: "User-Agent")

        let (bytes, response) = try await session.bytes(for: request)
        var data = Data()
        for try await byte in bytes {
            guard data.count < 1_048_576 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return UpdateHTTPResponse(statusCode: http.statusCode, body: data)
    }
}

private struct GitHubLatestReleasePayload: Decodable {
    let tagName: String
    let name: String?
    let htmlUrl: String
    let publishedAt: String?
    let draft: Bool?
    let prerelease: Bool?
    let assets: [Asset]?

    struct Asset: Decodable {
        let name: String
        let browser_download_url: String
    }

    // Eligibility only. The installer independently resolves the pinned tag
    // and authenticates the image, app, version and build before replacement.
    var hasInstallerAssets: Bool {
        guard prerelease == false, let assets else { return false }
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        func unique(_ name: String) -> Bool {
            let matches = assets.filter { $0.name == name }
            let url = "\(UpdateCheckService.releasesPageURL.absoluteString)/download/\(tagName)/\(name)"
            return matches.count == 1 && (matches[0].browser_download_url == url ||
                matches[0].browser_download_url == url.replacingOccurrences(of: "+", with: "%2B"))
        }
        let stem = "Canopy-\(tagName.dropFirst())-"
        let native = stem + arch + ".dmg"
        return unique("SHA256SUMS") && unique(assets.contains { $0.name == native } ? native : stem + "universal.dmg")
    }

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case htmlUrl = "html_url"
        case publishedAt = "published_at"
        case draft
        case prerelease, assets
    }
}

/// Manual checks remain available without enabling installation. Only a
/// persisted opt-in allows a background check and a handoff on normal quit.
@MainActor
final class UpdateCheckService: ObservableObject {
    nonisolated static let repositoryWebURL = URL(string: "https://github.com/Meraj-08/canopy")!
    nonisolated static let releasesPageURL = URL(string: "https://github.com/Meraj-08/canopy/releases")!
    nonisolated static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/Meraj-08/canopy/releases/latest")!

    @Published private(set) var state: UpdateCheckState = .idle
    @Published private(set) var installNotice: String?
    private var expiry: Task<Void, Never>?

    private enum Key {
        static let enabled = "Canopy.automaticUpdates"
        static let checked = "Canopy.lastAutomaticCheck"
        static let attempted = "Canopy.attemptedUpdate"
    }
    private static let interval: TimeInterval = 24 * 60 * 60
    private let defaults: UserDefaults?
    private let installer: UpdateInstaller?
    private let networkAllowed: () -> Bool
    private var lookup: Task<UpdateHTTPResponse, Error>?
    @Published private(set) var automaticUpdates = false
    var canInstall: Bool { installer != nil && defaults != nil }

    let currentVersionString: String?
    private let transport: any UpdateCheckTransport
    private let openURL: @MainActor (URL) -> Bool
    private let now: () -> Date

    init(
        currentVersionString: String? = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
        transport: any UpdateCheckTransport = GitHubUpdateTransport(),
        openURL: @escaping @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) },
        now: @escaping () -> Date = { Date() },
        defaults: UserDefaults? = nil,
        installer: UpdateInstaller? = nil,
        networkAllowed: @escaping () -> Bool = { true }
    ) {
        self.currentVersionString = currentVersionString
        self.transport = transport
        self.openURL = openURL
        self.now = now
        self.defaults = defaults
        self.installer = installer
        self.networkAllowed = networkAllowed
        automaticUpdates = canInstall && defaults?.bool(forKey: Key.enabled) == true
        if let attempted = defaults?.string(forKey: Key.attempted), let target = AppVersion(attempted) {
            if let currentVersion, !(currentVersion < target) {
                defaults?.removeObject(forKey: Key.attempted)
            } else {
                installNotice = "The last update didn’t finish. Quit other Canopy copies, check disk space and try again."
            }
        }
    }

    var currentVersion: AppVersion? {
        currentVersionString.flatMap(AppVersion.init)
    }

    func dismissInstallNotice() {
        guard installNotice != nil else { return }
        defaults?.removeObject(forKey: Key.attempted)
        installNotice = nil
    }

    /// A stale lookup must offer a fresh check in Settings, even when the
    /// previous release still exists on GitHub.
    var freshRelease: UpdateRelease? {
        guard case .updateAvailable(_, let release, let date) = state,
              (0..<Self.interval).contains(now().timeIntervalSince(date)) else { return nil }
        return release
    }

    var releaseForQuit: UpdateRelease? {
        guard automaticUpdates, defaults?.bool(forKey: Key.enabled) == true,
              networkAllowed(), installer != nil, let release = freshRelease,
              release.hasInstallerAssets, let currentVersion, release.version > currentVersion else { return nil }
        return release
    }

    func setAutomaticUpdates(_ enabled: Bool) {
        guard !enabled || (canInstall && networkAllowed()) else { return }
        defaults?.set(enabled, forKey: Key.enabled)
        automaticUpdates = enabled
        invalidateCheck()
    }

    func invalidateCheck() {
        expiry?.cancel()
        lookup?.cancel()
        lookup = nil
        state = .idle
    }

    /// Called on activation. Throttle failures too, including across relaunches.
    func checkAutomaticallyIfDue() async {
        guard automaticUpdates, defaults?.bool(forKey: Key.enabled) == true,
              networkAllowed(), state != .checking else { return }
        if let last = defaults?.object(forKey: Key.checked) as? Date,
           (0..<Self.interval).contains(now().timeIntervalSince(last)) { return }
        defaults?.set(now(), forKey: Key.checked)
        await checkForUpdates()
    }

    func installOnQuit() {
        guard let release = releaseForQuit, let installer else { return }
        invalidateCheck()
        defaults?.set(release.tagName, forKey: Key.attempted)
        do {
            try installer.launch(release.tagName)
        } catch {
            state = .failed("Canopy couldn’t start the installer. Check the installed app and try again.")
        }
    }

    func checkForUpdates() async {
        guard state != .checking, networkAllowed() else { return }
        guard let current = currentVersion else {
            state = .failed("Canopy couldn’t read its own version number. Nothing was changed. Open Canopy from Applications and try again.")
            return
        }

        expiry?.cancel()
        state = .checking
        let checkedAt = now()

        let request = Task { [transport] in
            try Task.checkCancellation()
            return try await transport.fetchLatestRelease(url: Self.latestReleaseAPIURL)
        }
        lookup = request
        defer { if !request.isCancelled { lookup = nil } }
        do {
            let response = try await request.value
            guard !request.isCancelled else { return }
            guard networkAllowed(), !Task.isCancelled else { state = .idle; return }
            if response.statusCode == 404 {
                state = .noReleasesYet(current: current, checkedAt: checkedAt)
                return
            }
            guard response.statusCode == 200 else {
                state = .failed("GitHub didn’t answer with a release right now. Nothing was changed. Try again later.")
                return
            }

            let payload = try JSONDecoder().decode(GitHubLatestReleasePayload.self, from: response.body)
            guard payload.draft == false, payload.prerelease != true,
                  payload.tagName.wholeMatch(of: /v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?/) != nil,
                  payload.htmlUrl == "\(Self.releasesPageURL.absoluteString)/tag/\(payload.tagName)",
                  let releaseVersion = AppVersion(payload.tagName),
                  let releaseURL = Self.validatedReleaseURL(payload.htmlUrl) else {
                state = .failed("Couldn’t read the latest release details from GitHub. Nothing was changed. Try again later.")
                return
            }

            if releaseVersion > current {
                let parsedDate = payload.publishedAt.flatMap { ISO8601DateFormatter().date(from: $0) }
                let trimmedTitle = payload.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                let title = (trimmedTitle?.isEmpty == false ? trimmedTitle! : payload.tagName)
                let release = UpdateRelease(
                    version: releaseVersion,
                    tagName: payload.tagName,
                    title: title,
                    publishedAt: parsedDate,
                    releasePageURL: releaseURL,
                    hasInstallerAssets: payload.hasInstallerAssets
                )
                state = .updateAvailable(current: current, release: release, checkedAt: checkedAt)
                // Refresh an already-open Settings window at expiry. This
                // notification never starts a network request.
                let remaining = checkedAt.addingTimeInterval(Self.interval).timeIntervalSince(now())
                expiry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(max(0, remaining))) } catch { return }
                    self?.objectWillChange.send()
                }
            } else {
                state = .upToDate(current: current, checkedAt: checkedAt)
            }
        } catch {
            guard !request.isCancelled else { return }
            state = .failed("Couldn’t reach GitHub to check for updates. Nothing was changed. Check your internet connection and try again.")
        }
    }

    /// Opens the GitHub release page in the user's browser; never downloads or installs an update.
    @discardableResult
    func openReleasePage() -> Bool {
        switch state {
        case .updateAvailable(_, let release, _):
            return openURL(release.releasePageURL)
        case .upToDate, .noReleasesYet, .idle, .checking, .failed:
            return openURL(Self.releasesPageURL)
        }
    }

    nonisolated static func validatedReleaseURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "github.com",
              components.user == nil,
              components.password == nil,
              components.port == nil || components.port == 443,
              components.query == nil,
              components.fragment == nil else {
            return nil
        }
        let path = components.path
        if path == "/Meraj-08/canopy/releases" || path == "/Meraj-08/canopy/releases/latest" {
            return url
        }
        let tagPrefix = "/Meraj-08/canopy/releases/tag/"
        guard path.hasPrefix(tagPrefix) else { return nil }
        let tag = String(path.dropFirst(tagPrefix.count))
        guard !tag.isEmpty, tag != ".", tag != "..", !tag.contains("/") else {
            return nil
        }
        return url
    }
}
