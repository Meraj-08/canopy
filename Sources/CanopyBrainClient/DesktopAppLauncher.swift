import AppKit

/// Only named, known applications. Never interpret planner text as a URL,
/// filesystem path, AppleScript, or command-line arguments.
@MainActor
enum DesktopAppLauncher {
    static func destination(_ name: String) -> String? {
        resolve(name).bundle
    }

    struct Sample {
        let pid: pid_t
        let bundle: String?
        let terminated: Bool
        let finished: Bool
        let frontPID: pid_t?
        let frontBundle: String?
        let visibleOnSpace: Bool?
        let minimized: Bool?

        var evidence: String {
            let space = visibleOnSpace.map { $0 ? "visible" : "no visible window" } ?? "unknown"
            let state = minimized.map { $0 ? "yes" : "no" } ?? "unknown"
            return "current Space=\(space), minimized=\(state)"
        }
    }

    struct Verification {
        let expected: String
        private(set) var pid: pid_t?
        private var wasReady = false
        private var lastState = "launch pending"

        init(expected: String) { self.expected = expected }

        // A different foreground PID can be the previous app during activation.
        // A different bundle for the launched PID is never an acceptable match.
        mutating func observe(_ sample: Sample?, expired: Bool) -> DesktopResult? {
            if expired { return .failure("Application readiness timed out (\(lastState))") }
            guard let sample else { wasReady = false; return nil }
            guard sample.bundle == expected, sample.pid > 0, pid == nil || pid == sample.pid,
                  sample.frontPID != sample.pid || sample.frontBundle == expected else {
                return .failure("Launch identity mismatch for \(expected)")
            }
            guard !sample.terminated else { return .failure("Application terminated during activation") }
            pid = sample.pid
            let frontmost = sample.frontPID == sample.pid
            lastState = "finished=\(sample.finished), frontmost=\(frontmost), \(sample.evidence)"
            let ready = sample.finished && frontmost && sample.visibleOnSpace == true && sample.minimized != true
            defer { wasReady = ready }
            guard ready && wasReady else { return nil }
            return .success("Frontmost application verified: \(expected) (\(sample.evidence))")
        }
    }

    // The OS completion may arrive after our deadline. Its only destination
    // is this request's private state, never another launch or a second write.
    @MainActor private final class Request {
        var app: NSRunningApplication?
        var failed = false
    }

    typealias Poll = @MainActor () async throws -> Sample?

    /// Inject only OS boundaries in offline tests. Identity checks, the write
    /// fence and result construction are shared with the live path.
    static func open(_ action: DesktopAction, authority: LiveExecutionAuthority,
                     current: () -> Bool,
                     lookup: @MainActor (String) -> OpenGoalReview.Match = { resolve($0, refresh: true) },
                     prepare: @MainActor (OpenGoalReview.Installed) -> Bool? = prepareLaunch,
                     activate: @MainActor (OpenGoalReview.Installed) -> Poll = activateApp
    ) async -> DesktopResult {
        guard authority.mode == .drive, authority.isActive, !Task.isCancelled, current(),
              action.kind == "open", let name = action.args.target,
              !OpenGoalReview.Catalog.excluded(name) else { return .refused("Application unavailable") }
        let match = lookup(name)
        guard case .unique(let app) = match else {
            var result = DesktopResult.refused("Application unavailable")
            result.open = OpenReply(requested: name, match: match)
            return result
        }
        guard !ActionRisk.protected(app.bundle), !ActionRisk.terminalBundles.contains(app.bundle.lowercased()),
              !OpenGoalReview.Catalog.excluded(app.bundle),
              !app.names.contains(where: OpenGoalReview.Catalog.excluded),
              !OpenGoalReview.Catalog.excluded(app.display),
              let already = prepare(app), current(),
              !Task.isCancelled, authority.commitWrite() else { return .refused("Application unavailable or changed") }
        let poll = activate(app)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var verification = Verification(expected: app.bundle)
        while !Task.isCancelled && authority.isActive {
            let sample: Sample?
            do { sample = try await poll() }
            catch { return .failure("Application launch or identity check failed") }
            guard !Task.isCancelled, authority.isActive else { break }
            if var result = verification.observe(sample, expired: ContinuousClock.now >= deadline) {
                if result.verified, let pid = verification.pid {
                    result.openPID = pid
                    result.open = OpenReply(requested: name, match: match, alreadyOpen: already, verified: true)
                }
                return result
            }
            do { try await Task.sleep(for: .milliseconds(75)) } catch { break }
        }
        return .failure("Application activation interrupted")
    }

    static func prepareLaunch(_ app: OpenGoalReview.Installed) -> Bool? {
        // A third-party bundle can copy Mail's name and identifier.
        if app.bundle == "com.apple.mail", app.url.standardizedFileURL.path != "/System/Applications/Mail.app" {
            return nil
        }
        guard app.hasNativeExecutable else { return nil }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundle)
            .filter { !$0.isTerminated }
        guard running.allSatisfy({ $0.bundleURL?.standardizedFileURL.path == app.url.standardizedFileURL.path })
        else { return nil }
        return !running.isEmpty
    }

    private static func activateApp(_ match: OpenGoalReview.Installed) -> Poll {
        let workspace = NSWorkspace.shared
        let url = match.url, bundle = match.bundle
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = false
        let request = Request()
        workspace.openApplication(at: url, configuration: config) { app, error in
            Task { @MainActor in
                request.failed = error != nil || app == nil
                request.app = app
            }
        }
        return {
            guard !request.failed else { throw CocoaError(.executableLoad) }
            guard let app = request.app else { return nil }
            guard app.bundleIdentifier == bundle,
                  app.bundleURL?.standardizedFileURL.path == url.standardizedFileURL.path
            else { throw CocoaError(.executableLoad) }
            let pid = app.processIdentifier
            let state = await windowState(pid: pid)
            let front = workspace.frontmostApplication
            return Sample(pid: pid, bundle: app.bundleIdentifier, terminated: app.isTerminated,
                          finished: app.isFinishedLaunching && !app.isHidden,
                          frontPID: front?.processIdentifier, frontBundle: front?.bundleIdentifier,
                          visibleOnSpace: state.visible, minimized: state.minimized)
        }
    }

    // WindowServer can confirm visibility on the current Space, but cannot
    // distinguish another Space from a minimized window. Keep unknowns explicit.
    nonisolated private static func windowState(pid: pid_t) async -> (visible: Bool?, minimized: Bool?) {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                              kCGNullWindowID) as? [[String: Any]]
        let visible = rows?.contains { row in
            guard row[kCGWindowOwnerPID as String] as? pid_t == pid,
                  row[kCGWindowLayer as String] as? Int == 0,
                  let alpha = row[kCGWindowAlpha as String] as? Double, alpha > 0,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
            return !rect.isEmpty && !rect.isInfinite
        }
        guard AXIsProcessTrusted() else { return (visible, nil) }
        let app = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(app, 0.1) == .success else { return (visible, nil) }
        var window = app.element(kAXFocusedWindowAttribute)
        if window == nil && visible == false {
            var windows: CFArray?
            if AXUIElementCopyAttributeValues(app, kAXWindowsAttribute as CFString, 0, 1, &windows) == .success {
                window = (windows as? [AXUIElement])?.first
            }
        }
        guard let window, AXUIElementSetMessagingTimeout(window, 0.1) == .success else { return (visible, nil) }
        return (visible, window.bool(kAXMinimizedAttribute))
    }
}

extension DesktopAppLauncher {
    private static var catalog = OpenGoalReview.Catalog()

    static func resolve(_ requested: String, refresh: Bool = false) -> OpenGoalReview.Match {
        catalog.lookup(requested, refresh: refresh)
    }

    /// Only attach a successful receipt after Verification has seen two samples.
    struct OpenReply: Encodable, Equatable, Sendable {
        enum State: String, Encodable { case opened, alreadyOpen = "already_open", ambiguous, notFound = "not_found" }
        let requested: String
        let state: State
        let bundleID: String?
        let cameForward: Bool?
        let candidates: [String]

        init?(requested: String, match: OpenGoalReview.Match, alreadyOpen: Bool? = nil, verified: Bool = false) {
            self.requested = requested
            switch match {
            case .unavailable: return nil
            case .unique(let app):
                guard verified, let alreadyOpen else { return nil }
                state = alreadyOpen ? .alreadyOpen : .opened
                bundleID = app.bundle
                cameForward = true
                candidates = []
            case .ambiguous(let names):
                guard !verified else { return nil }
                state = .ambiguous
                candidates = Array(names.prefix(5))
                bundleID = nil
                cameForward = nil
            case .notFound:
                guard !verified else { return nil }
                state = .notFound
                candidates = []
                bundleID = nil
                cameForward = nil
            }
        }

        enum CodingKeys: String, CodingKey {
            case requested, state, candidates, bundleID = "bundle_id", cameForward = "came_forward"
        }

        func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(requested, forKey: .requested)
            try fields.encode(state, forKey: .state)
            try fields.encode(bundleID, forKey: .bundleID)
            try fields.encode(cameForward, forKey: .cameForward)
            if state == .ambiguous { try fields.encode(candidates, forKey: .candidates) }
        }
    }
}
