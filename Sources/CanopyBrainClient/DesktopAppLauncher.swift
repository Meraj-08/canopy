import AppKit

/// Only named, known applications. Never interpret planner text as a URL,
/// filesystem path, AppleScript, or command-line arguments.
@MainActor
enum DesktopAppLauncher {
    static let applications = [
        "calculator": "com.apple.calculator", "textedit": "com.apple.TextEdit",
        "safari": "com.apple.Safari", "google chrome": "com.google.Chrome",
        "finder": "com.apple.finder", "notes": "com.apple.Notes",
        "preview": "com.apple.Preview", "calendar": "com.apple.iCal",
        "photos": "com.apple.Photos", "maps": "com.apple.Maps",
        "music": "com.apple.Music", "freeform": "com.apple.freeform",
        "photo booth": "com.apple.PhotoBooth", "adobe photoshop": "com.adobe.Photoshop",
        "chatgpt": "com.openai.chat", "codex": "com.openai.codex"
    ]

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

    static func open(_ action: DesktopAction, authority: LiveExecutionAuthority) async -> DesktopResult {
        let workspace = NSWorkspace.shared
        guard action.kind == "open", let name = action.args.target,
              let bundle = applications[name.lowercased()],
              let url = workspace.urlForApplication(withBundleIdentifier: bundle),
              !Task.isCancelled else { return .refused("Unsupported or unavailable application") }
        guard Bundle(url: url)?.bundleIdentifier == bundle else {
            return .refused("Resolved application bundle identity mismatch for \(bundle)")
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = false
        let request = Request()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        guard authority.commitWrite() else { return .refused("Launch cancelled") }
        workspace.openApplication(at: url, configuration: config) { app, error in
            Task { @MainActor in
                request.failed = error != nil || app == nil
                request.app = app
            }
        }
        var verification = Verification(expected: bundle)
        while !Task.isCancelled && authority.isActive {
            if request.failed { return .failure("Application launch failed") }
            var sample: Sample?
            if let app = request.app, ContinuousClock.now < deadline {
                guard app.bundleIdentifier == bundle else { return .failure("Launch identity mismatch for \(bundle)") }
                let pid = app.processIdentifier
                let state = await windowState(pid: pid)
                let front = workspace.frontmostApplication
                sample = Sample(pid: pid, bundle: app.bundleIdentifier, terminated: app.isTerminated,
                                finished: app.isFinishedLaunching && !app.isHidden,
                                frontPID: front?.processIdentifier, frontBundle: front?.bundleIdentifier,
                                visibleOnSpace: state.visible, minimized: state.minimized)
            }
            guard !Task.isCancelled, authority.isActive else { break }
            if let result = verification.observe(sample, expired: ContinuousClock.now >= deadline) { return result }
            do { try await Task.sleep(for: .milliseconds(75)) } catch { break }
        }
        return .failure("Application activation interrupted")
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
