import AppKit
import ApplicationServices

public struct PreflightFinding: Equatable, Sendable {
    public let index: Int
    public let message: String
    public let blocked: Bool
}

/// Read-only review of a compiled plan. Runtime checks still own every action.
public enum Preflight {
    struct Environment {
        let installed: Set<MacApp>
        let running: [MacApp: Int]
        let front: MacApp?
        let accessibility: Bool
    }

    @MainActor
    public static func check(_ steps: [Intent]) -> [PreflightFinding] {
        let workspace = NSWorkspace.shared
        let apps = Set(steps.compactMap(target))
        let installed = apps.filter { workspace.urlForApplication(withBundleIdentifier: $0.bundle) != nil }
        let front = workspace.frontmostApplication?.bundleIdentifier
        var running = [MacApp: Int]()
        for app in apps {
            running[app] = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundle).count
        }
        return check(steps, environment: Environment(installed: installed, running: running,
            front: apps.first { $0.bundle == front }, accessibility: AXIsProcessTrusted()))
    }

    private static func target(_ step: Intent) -> MacApp? {
        switch step {
        case .open(let app, _), .minimize(let app), .native(let app, _, _),
             .inspect(let app), .read(let app): app
        case .draft, .saveResult: .textEdit
        case .pdf, .savePDF: .preview
        case .browser, .game, .poster, .weather, .route, .video, .trains: nil
        }
    }

    static func check(_ steps: [Intent], environment: Environment) -> [PreflightFinding] {
        var findings = [PreflightFinding]()
        var front = environment.front
        var running = environment.running
        for (offset, step) in steps.enumerated() {
            func report(_ message: String, blocked: Bool = false) {
                findings.append(.init(index: offset + 1, message: message, blocked: blocked))
            }
            func requireAccessibility() {
                if !environment.accessibility {
                    report("Enable Accessibility for Canopy in System Settings before running.", blocked: true)
                }
            }
            func activate(_ app: MacApp) {
                front = app
                running[app] = max(1, running[app, default: 0])
            }
            func web(_ domain: String) {
                report("Sends the lookup to " + domain + ". You may need to complete a human check.")
                front = nil
            }
            if let app = target(step), !environment.installed.contains(app) {
                report("macOS cannot locate " + app.rawValue + ".", blocked: true)
            }
            switch step {
            case .open(let app, let placement):
                if placement != nil {
                    requireAccessibility()
                    report("Moves or resizes the focused window. A dialog can prevent placement.")
                }
                if app == .booth { report("Photo Booth may activate the camera.") }
                activate(app)
            case .minimize(let app):
                requireAccessibility()
                if running[app, default: 0] != 1 {
                    report("Minimizing requires one running instance of " + app.rawValue + ".", blocked: true)
                }
                front = nil
            case .read(let app), .inspect(let app):
                if front != app {
                    report("Add Open " + app.rawValue + " immediately before this step to bring it forward.", blocked: true)
                }
                if case .read = step {
                    requireAccessibility()
                    if app != .textEdit && app != .preview {
                        report("Only TextEdit and Preview support document reading.", blocked: true)
                    }
                    report("Reads a visible excerpt locally. Check the intended document is selected.")
                } else if !environment.accessibility {
                    report("Only visible window bounds can be checked without Accessibility.")
                }
            case .native(let app, let operation, _):
                requireAccessibility()
                if case .search = operation {
                    report("Replaces the search field. The app may send the query to its service.")
                } else {
                    report("Requires one matching enabled control in the focused window.")
                }
                activate(app)
            case .draft, .saveResult:
                report("Creates a new local file in Canopy/Drafts and opens it in TextEdit.")
                activate(.textEdit)
            case .pdf, .savePDF:
                report("Creates a new local PDF in Canopy/Exports and opens it in Preview.")
                activate(.preview)
            case .weather, .route: web("www.google.com")
            case .video: web("www.youtube.com")
            case .trains: web("www.ixigo.com")
            case .browser, .game, .poster: front = nil
            }
        }
        return findings
    }
}
