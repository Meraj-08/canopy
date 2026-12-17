import AppKit
import ApplicationServices

public enum DesktopError: LocalizedError {
    case missing, activation, focus, permission, unsupported, partial

    public var errorDescription: String? {
        switch self {
        case .missing: "App is not installed."
        case .activation: "Could not verify the foreground app."
        case .focus: "Window changed. Inspect the app before retrying."
        case .permission: "Window placement needs Accessibility access for Canopy in System Settings."
        case .unsupported: "This window cannot be resized or has a dialog open."
        case .partial: "Window may have moved. Its final size or position could not be verified."
        }
    }
}

enum WindowStep: Equatable {
    case resize(CGSize)
    case move(CGPoint)

    // macOS can clamp growth at the current origin. Shrink before crossing an
    // edge, move into the destination, then grow inside the available space.
    static func plan(from current: CGRect, to goal: CGRect) -> [WindowStep] {
        let transit = CGSize(width: min(current.width, goal.width), height: min(current.height, goal.height))
        var steps: [WindowStep] = []
        if current.size != transit { steps.append(.resize(transit)) }
        if current.origin != goal.origin { steps.append(.move(goal.origin)) }
        if goal.size != transit { steps.append(.resize(goal.size)) }
        return steps
    }
}

public enum Desktop {
    @MainActor
    public static func minimize(_ target: MacApp) async throws -> String {
        guard AXIsProcessTrusted() else { throw DesktopError.permission }
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: target.bundle)
        guard apps.count == 1, let running = apps.first else { throw DesktopError.missing }
        try Task.checkCancellation()
        guard running.activate() else { throw DesktopError.activation }
        for _ in 0..<25 {
            if running.isActive { break }
            try await Task.sleep(for: .milliseconds(70))
        }
        guard running.isActive else { throw DesktopError.activation }
        try await adjust(pid: running.processIdentifier, bundle: target.bundle, goal: nil)
        return target.rawValue + " · minimized"
    }

    @MainActor
    public static func perform(_ app: MacApp, placement: Placement?, display: CGDirectDisplayID? = nil,
                               preview: (@MainActor @Sendable (CGRect) async -> Void)? = nil) async throws -> String {
        try Task.checkCancellation()
        let workspace = NSWorkspace.shared
        guard let url = workspace.urlForApplication(withBundleIdentifier: app.bundle) else { throw DesktopError.missing }
        if placement != nil && !AXIsProcessTrusted() { throw DesktopError.permission }
        let launched = try await workspace.openApplication(at: url, configuration: .init())
        for _ in 0..<30 {
            if workspace.frontmostApplication == launched { break }
            try await Task.sleep(for: .milliseconds(75))
        }
        try Task.checkCancellation()
        guard launched.bundleIdentifier == app.bundle, !launched.isTerminated,
              workspace.frontmostApplication == launched else { throw DesktopError.activation }
        guard let placement else { return "Activated " + app.rawValue }
        guard let main = NSScreen.screens.first else { throw DesktopError.unsupported }
        let selected = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display }
        guard display == nil || selected != nil else { throw DesktopError.focus }
        let visible = (selected ?? main).visibleFrame
        let area = CGRect(x: visible.minX, y: main.frame.maxY - visible.maxY, width: visible.width, height: visible.height)
        let target = placement.frame(in: area)
        let pid = launched.processIdentifier
        try await adjust(pid: pid, bundle: app.bundle, goal: target, preview: preview)
        return app.rawValue + " · " + placement.rawValue + " verified"
    }

    /// Only the explicitly created, disposable TextEdit document may be moved by this check.
    @MainActor
    public static func checkTextEditWindow() async throws {
        guard AXIsProcessTrusted() else { throw DesktopError.permission }
        let document = FileManager.default.temporaryDirectory
            .appendingPathComponent("Canopy-window-test-" + UUID().uuidString + ".txt")
        try "Canopy window placement test. You can close this file.".write(to: document, atomically: true, encoding: .utf8)
        let workspace = NSWorkspace.shared
        guard let editor = workspace.urlForApplication(withBundleIdentifier: MacApp.textEdit.bundle),
              let screen = NSScreen.screens.first else { throw DesktopError.missing }
        let app = try await workspace.open([document], withApplicationAt: editor, configuration: .init())
        try await Task.sleep(for: .milliseconds(850))
        let visible = screen.visibleFrame
        let area = CGRect(x: visible.minX, y: screen.frame.maxY - visible.maxY,
                          width: visible.width, height: visible.height)
        for placement in [Placement.left, .right, .center, .topLeft, .bottomRight, .center] {
            try await adjust(pid: app.processIdentifier, bundle: MacApp.textEdit.bundle,
                             goal: placement.frame(in: area), document: document)
            print("Verified TextEdit", placement.rawValue)
        }
        // Leave other documents untouched. Move the exact disposable document
        // during preview, then verify the original placement still succeeds.
        let pid = app.processIdentifier
        let bundle = MacApp.textEdit.bundle
        let movedDuringPreview = Placement.right.frame(in: area)
        try await adjust(pid: pid, bundle: bundle, goal: Placement.left.frame(in: area),
                         document: document, preview: { _ in
            try await adjust(pid: pid, bundle: bundle, goal: movedDuringPreview, document: document)
        })
        print("Verified TextEdit placement recovery after preview")
    }

    private static func adjust(pid: pid_t, bundle: String, goal: CGRect?, document: URL? = nil,
                               preview: (@MainActor @Sendable (CGRect) async throws -> Void)? = nil) async throws {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.6)
        func read(_ item: AXUIElement, _ key: String) throws -> CFTypeRef {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(item, key as CFString, &value) == .success,
                  let value else { throw DesktopError.focus }
            return value
        }
        func focused() throws -> AXUIElement {
            try Task.checkCancellation()
            let result = try read(app, kAXFocusedWindowAttribute)
            guard CFGetTypeID(result) == AXUIElementGetTypeID(),
                  NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == bundle,
                  try read(app, kAXFrontmostAttribute) as? Bool == true else { throw DesktopError.focus }
            return result as! AXUIElement
        }
        let window = try focused()
        let canRecover = bundle == MacApp.textEdit.bundle && preview != nil
        func documentIdentity(_ candidate: AXUIElement) throws -> String? {
            var value: CFTypeRef?
            switch AXUIElementCopyAttributeValue(candidate, kAXDocumentAttribute as CFString, &value) {
            case .success: return WindowPreviewRecovery.documentPath(value as? String)
            case .noValue, .attributeUnsupported: return nil
            default: throw DesktopError.focus
            }
        }
        let reviewedDocument = if let document {
            WindowPreviewRecovery.documentPath(document.absoluteString)
        } else if canRecover {
            try documentIdentity(window)
        } else {
            nil as String?
        }
        func validate() throws {
            if let reviewedDocument, try documentIdentity(window) != reviewedDocument {
                throw DesktopError.focus
            }
            guard CFEqual(window, try focused()),
                  try read(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
                  try read(window, kAXModalAttribute) as? Bool == false,
                  try read(window, kAXMinimizedAttribute) as? Bool == false else { throw DesktopError.focus }
            try Task.checkCancellation()
        }
        func frame() throws -> CGRect {
            var p = CGPoint.zero, s = CGSize.zero
            let pos = try read(window, kAXPositionAttribute)
            let size = try read(window, kAXSizeAttribute)
            guard CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID(),
                  AXValueGetValue(pos as! AXValue, .cgPoint, &p),
                  AXValueGetValue(size as! AXValue, .cgSize, &s) else { throw DesktopError.partial }
            return CGRect(origin: p, size: s)
        }
        try validate()
        guard let goal else {
            var movable = DarwinBoolean(false)
            let key = kAXMinimizedAttribute as CFString
            guard AXUIElementIsAttributeSettable(window, key, &movable) == .success,
                  movable.boolValue else { throw DesktopError.unsupported }
            try validate()
            guard AXUIElementSetAttributeValue(window, key, kCFBooleanTrue) == .success else { throw DesktopError.partial }
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(70))
                if try read(window, kAXMinimizedAttribute) as? Bool == true { return }
            }
            throw DesktopError.partial
        }
        let original = try frame()
        var start = original
        if let preview {
            try await preview(goal)
            try validate()
            let current = try frame()
            if canRecover, let reviewedDocument {
                guard let windows = try read(app, kAXWindowsAttribute) as? [AXUIElement],
                      windows.count <= 64 else { throw DesktopError.focus }
                var matches = 0
                var includesReviewedWindow = false
                for candidate in windows {
                    try Task.checkCancellation()
                    if try documentIdentity(candidate) == reviewedDocument {
                        matches += 1
                        includesReviewedWindow = includesReviewedWindow || CFEqual(candidate, window)
                        if matches > 1 { throw DesktopError.focus }
                    }
                }
                try validate()
                start = try WindowPreviewRecovery.startFrame(
                    live: current, secondRead: frame(),
                    matchingDocuments: matches, includesReviewedWindow: includesReviewedWindow
                )
            } else if current != original {
                // Unsaved TextEdit documents and all other apps have no
                // recovery identity. Keep their existing fail-closed behavior.
                throw DesktopError.focus
            }
        }
        let steps = WindowStep.plan(from: start, to: goal)
        let changes: [(String, AXValue?)] = steps.map { step in
            switch step {
            case .move(var point): return (kAXPositionAttribute, AXValueCreate(.cgPoint, &point))
            case .resize(var size): return (kAXSizeAttribute, AXValueCreate(.cgSize, &size))
            }
        }
        for (key, _) in changes {
            var settable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(window, key as CFString, &settable) == .success,
                  settable.boolValue else { throw DesktopError.unsupported }
        }
        if preview != nil {
            try validate()
            guard try frame() == start else { throw DesktopError.focus }
        }
        for (key, value) in changes {
            try validate()
            guard let value,
                  AXUIElementSetAttributeValue(window, key as CFString, value) == .success else {
                throw DesktopError.partial
            }
        }
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(70))
            try validate()
            let result = try frame()
            if abs(result.minX - goal.minX) <= 2 && abs(result.minY - goal.minY) <= 2 &&
               abs(result.width - goal.width) <= 2 && abs(result.height - goal.height) <= 2 { return }
        }
        if document != nil { print("Expected", goal, "observed", try frame()) }
        throw DesktopError.partial
    }
}
