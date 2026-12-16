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

public enum Desktop {
    @MainActor
    public static func perform(_ app: MacApp, placement: Placement?) async throws -> String {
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
        let visible = main.visibleFrame
        let area = CGRect(x: visible.minX, y: main.frame.maxY - visible.maxY, width: visible.width, height: visible.height)
        let target = placement.frame(in: area)
        let pid = launched.processIdentifier
        try await adjust(pid: pid, bundle: app.bundle, goal: target)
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
        for placement in [Placement.left, .right, .center] {
            try await adjust(pid: app.processIdentifier, bundle: MacApp.textEdit.bundle,
                             goal: placement.frame(in: area), document: document)
            print("Verified TextEdit", placement.rawValue)
        }
    }

    private static func adjust(pid: pid_t, bundle: String, goal: CGRect, document: URL? = nil) async throws {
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
        func validate() throws {
            if let document {
                guard let path = try read(window, kAXDocumentAttribute) as? String,
                      let current = URL(string: path), current.isFileURL,
                      current.resolvingSymlinksInPath().path == document.resolvingSymlinksInPath().path
                else { throw DesktopError.focus }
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
        let original = try frame()
        let changes = [(kAXSizeAttribute, original.size != goal.size),
                       (kAXPositionAttribute, original.origin != goal.origin || original.size != goal.size)]
        for (key, needed) in changes where needed {
            var settable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(window, key as CFString, &settable) == .success,
                  settable.boolValue else { throw DesktopError.unsupported }
        }
        var size = goal.size, position = goal.origin
        let values = [AXValueCreate(.cgSize, &size), AXValueCreate(.cgPoint, &position)]
        for (index, change) in changes.enumerated() where change.1 {
            try validate()
            guard let value = values[index],
                  AXUIElementSetAttributeValue(window, change.0 as CFString, value) == .success else {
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
        throw DesktopError.partial
    }
}
