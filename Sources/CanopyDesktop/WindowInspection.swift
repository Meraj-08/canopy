import AppKit
import ApplicationServices

/// Read-only metadata for the reviewed foreground application. No activation,
/// document names, window titles, field values or screen pixels are requested.
public enum WindowInspection {
    public enum Failure: LocalizedError {
        case inactive, unavailable, changed

        public var errorDescription: String? {
            switch self {
            case .inactive: "Open the requested app before inspecting its window."
            case .unavailable: "No visible window geometry could be verified for this app."
            case .changed: "The active app or its window changed during inspection."
            }
        }
    }

    struct VisibleWindow: Equatable {
        let number: CGWindowID
        let bounds: CGRect
    }

    public struct Target: Equatable, Sendable {
        public let app: MacApp
        public let pid: pid_t
        public let bounds: CGRect
        public let focused: Bool
        fileprivate let windowID: CGWindowID?

        public var description: String {
            WindowInspection.summary(app, bounds: bounds, focused: focused)
        }
    }

    @MainActor
    public static func inspect(_ app: MacApp) async throws -> String {
        try Task.checkCancellation()
        if !AXIsProcessTrusted() { return try await target(app).description }
        let workspace = NSWorkspace.shared
        guard let process = workspace.frontmostApplication,
              process.bundleIdentifier == app.bundle, !process.isTerminated else { throw Failure.inactive }
        let bounds = try await sampleFocused(pid: process.processIdentifier)
        try Task.checkCancellation()
        guard workspace.frontmostApplication == process, !process.isTerminated else { throw Failure.changed }
        return summary(app, bounds: bounds, focused: true)
    }

    @MainActor
    public static func target(_ app: MacApp) async throws -> Target {
        try Task.checkCancellation()
        let workspace = NSWorkspace.shared
        guard let process = workspace.frontmostApplication,
              process.bundleIdentifier == app.bundle, !process.isTerminated else {
            throw Failure.inactive
        }
        let pid = process.processIdentifier
        guard pid > 0 else { throw Failure.unavailable }
        let focused = AXIsProcessTrusted()
        let visible = try await sampleVisible(pid: pid)
        let bounds = if focused { try await sampleFocused(pid: pid) } else { visible.bounds }
        try Task.checkCancellation()
        guard !process.isTerminated, workspace.frontmostApplication == process,
              process.bundleIdentifier == app.bundle,
              bounds == visible.bounds, try visibleWindow(pid: pid) == visible else { throw Failure.changed }
        return Target(app: app, pid: pid, bounds: bounds, focused: focused, windowID: visible.number)
    }

    @MainActor
    public static func remainsVisible(_ target: Target) -> Bool {
        let process = NSWorkspace.shared.frontmostApplication
        guard process?.processIdentifier == target.pid, process?.bundleIdentifier == target.app.bundle,
              let window = try? visibleWindow(pid: target.pid) else { return false }
        return window.number == target.windowID && window.bounds == target.bounds
    }

    private static func sampleFocused(pid: pid_t) async throws -> CGRect {
        try focusedBounds(pid: pid)
    }

    static func summary(_ app: MacApp, bounds: CGRect, focused: Bool) -> String {
        let scope = focused ? "focused window" : "front visible window (focus unconfirmed)"
        let geometry = String(format: "%.0f × %.0f pt at (%.0f, %.0f)",
                              bounds.width, bounds.height, bounds.origin.x, bounds.origin.y)
        return "\(app.rawValue) · \(scope) · \(geometry)"
    }

    private static func sampleVisible(pid: pid_t) async throws -> VisibleWindow {
        try Task.checkCancellation()
        // A newly delivered TextEdit document can replace an existing front
        // window during its entrance animation. Only re-read geometry here.
        var samples = StableGeometry()
        for _ in 0..<16 {
            try Task.checkCancellation()
            guard await MainActor.run(body: {
                NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
            }) else { throw Failure.changed }
            let window = try? visibleWindow(pid: pid)
            if samples.record(window) != nil, let window { return window }
            try await Task.sleep(for: .milliseconds(90))
        }
        throw Failure.unavailable
    }

    struct StableGeometry {
        private var last: VisibleWindow?
        private var consecutive = 0

        mutating func record(_ window: VisibleWindow?) -> CGRect? {
            defer { last = window }
            guard let window else { consecutive = 0; return nil }
            consecutive = window == last ? consecutive + 1 : 1
            return consecutive >= 3 ? window.bounds : nil
        }
    }

    private static func visibleWindow(pid: pid_t) throws -> VisibleWindow {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]],
              let match = firstVisible(in: rows, pid: pid) else { throw Failure.unavailable }
        return match
    }

    // On-screen rows arrive in front-to-back order. Their order cannot
    // establish keyboard focus, so the caller labels this fallback separately.
    static func firstVisible(in rows: [[String: Any]], pid: pid_t) -> VisibleWindow? {
        guard pid > 0 else { return nil }
        for row in rows {
            guard row[kCGWindowOwnerPID as String] as? pid_t == pid,
                  row[kCGWindowLayer as String] as? Int == 0,
                  row[kCGWindowIsOnscreen as String] as? Bool != false,
                  let alpha = row[kCGWindowAlpha as String] as? Double, alpha > 0, alpha <= 1,
                  let number = row[kCGWindowNumber as String] as? CGWindowID, number != kCGNullWindowID,
                  let fields = row[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: fields as CFDictionary),
                  valid(bounds) else { continue }
            return VisibleWindow(number: number, bounds: bounds)
        }
        return nil
    }

    static func valid(_ bounds: CGRect) -> Bool {
        !bounds.isInfinite && bounds.width.isFinite && bounds.height.isFinite &&
        bounds.size.width > 0 && bounds.size.height > 0 &&
        bounds.minX.isFinite && bounds.minY.isFinite && bounds.maxX.isFinite && bounds.maxY.isFinite
    }

    static func frame(position: CFTypeRef, size: CFTypeRef) -> CGRect? {
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard CFGetTypeID(position) == AXValueGetTypeID(),
              CFGetTypeID(size) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        let result = CGRect(origin: origin, size: extent)
        return valid(result) ? result : nil
    }

    static func visiblePortion(of frame: CGRect, within viewports: [CGRect]) -> CGRect? {
        guard valid(frame), viewports.allSatisfy(valid) else { return nil }
        let clipped = viewports.reduce(frame) { $0.intersection($1) }
        return valid(clipped) ? clipped : nil
    }

    private static func focusedBounds(pid: pid_t) throws -> CGRect {
        let application = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(application, 0.35) == .success else {
            throw Failure.unavailable
        }
        func read(_ item: AXUIElement, _ attribute: String) throws -> CFTypeRef {
            try Task.checkCancellation()
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(item, attribute as CFString, &value) == .success,
                  let value else { throw Failure.unavailable }
            return value
        }
        func current() throws -> AXUIElement {
            guard try read(application, kAXFrontmostAttribute) as? Bool == true else { throw Failure.changed }
            let value = try read(application, kAXFocusedWindowAttribute)
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { throw Failure.unavailable }
            let window = value as! AXUIElement
            var owner: pid_t = 0
            guard AXUIElementGetPid(window, &owner) == .success, owner == pid,
                  try read(window, kAXMinimizedAttribute) as? Bool == false else { throw Failure.changed }
            return window
        }
        let window = try current()
        func frame() throws -> CGRect {
            let position = try read(window, kAXPositionAttribute)
            let size = try read(window, kAXSizeAttribute)
            guard let result = WindowInspection.frame(position: position, size: size) else { throw Failure.unavailable }
            return result
        }
        let before = try frame()
        guard try frame() == before, CFEqual(window, try current()) else { throw Failure.changed }
        return before
    }
}
