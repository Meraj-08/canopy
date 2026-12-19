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

    static func open(_ action: DesktopAction, authority: LiveExecutionAuthority) async -> DesktopResult {
        let workspace = NSWorkspace.shared
        guard action.kind == "open", let name = action.args.target,
              let bundle = applications[name.lowercased()],
              let url = workspace.urlForApplication(withBundleIdentifier: bundle),
              !Task.isCancelled else { return .failure("Unsupported or unavailable application") }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = false
        do {
            guard authority.commitWrite() else { return .failure("Launch cancelled") }
            let app = try await workspace.openApplication(at: url, configuration: config)
            guard app.bundleIdentifier == bundle else { return .failure("Launch identity mismatch") }
            for _ in 0..<40 {
                try Task.checkCancellation()
                if !app.isTerminated,
                   workspace.frontmostApplication?.processIdentifier == app.processIdentifier {
                    return .success("Frontmost application verified: \(bundle)")
                }
                try await Task.sleep(for: .milliseconds(75))
            }
            return .failure("Application did not become frontmost")
        } catch {
            return .failure("Application activation interrupted or failed")
        }
    }
}
