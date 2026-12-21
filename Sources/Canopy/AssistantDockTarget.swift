import AppKit
import ApplicationServices

struct AssistantDockTarget {
    enum Edge: String { case left, bottom, right }

    struct Screen: Equatable {
        let frame: CGRect
        let visible: CGRect
    }

    struct Layout: Equatable {
        let screens: [Screen]
        let edge: Edge
        let autoHide: Bool
        let tileSize: CGFloat
        let dockRevision: Date?
        let dockPID: pid_t?

        func dockScreen(near origin: CGPoint) -> Screen? {
            let reserved = screens.filter { inset(on: $0) > 5 }
            let candidates = reserved.isEmpty ? screens : reserved
            if edge == .bottom {
                return candidates.first { $0.frame.contains(origin) } ?? candidates.first
            }
            return candidates.min {
                edge == .left ? $0.frame.minX < $1.frame.minX : $0.frame.maxX > $1.frame.maxX
            }
        }

        func inset(on screen: Screen) -> CGFloat {
            switch edge {
            case .left: screen.visible.minX - screen.frame.minX
            case .bottom: screen.visible.minY - screen.frame.minY
            case .right: screen.frame.maxX - screen.visible.maxX
            }
        }

        func fallback(near origin: CGPoint) -> CGPoint? {
            guard let screen = dockScreen(near: origin) else { return nil }
            let depth = max(inset(on: screen), min(64, tileSize + 8)) / 2
            switch edge {
            case .left: return CGPoint(x: screen.frame.minX + depth, y: screen.frame.midY)
            case .bottom: return CGPoint(x: screen.frame.midX, y: screen.frame.minY + depth)
            case .right: return CGPoint(x: screen.frame.maxX - depth, y: screen.frame.midY)
            }
        }

        func containsDockPoint(_ point: CGPoint, near origin: CGPoint) -> Bool {
            guard let screen = dockScreen(near: origin), screen.frame.contains(point) else { return false }
            let inset = inset(on: screen)
            // An auto-hidden Dock has no reliable visible-frame reservation.
            let band = inset > 5 ? inset : (autoHide ? min(110, tileSize + 18) : min(90, tileSize + 8))
            switch edge {
            case .left: return point.x - screen.frame.minX <= band
            case .bottom: return point.y - screen.frame.minY <= band
            case .right: return screen.frame.maxX - point.x <= band
            }
        }

        func appKitCenter(of accessibilityFrame: CGRect) -> CGPoint? {
            guard let primary = screens.first?.frame, !accessibilityFrame.isEmpty,
                  accessibilityFrame.midX.isFinite, accessibilityFrame.midY.isFinite else { return nil }
            let point = CGPoint(x: primary.minX + accessibilityFrame.midX,
                                y: primary.maxY - accessibilityFrame.midY)
            return screens.contains { $0.frame.contains(point) } ? point : nil
        }

        @MainActor
        static func current() -> Self {
            let dock = UserDefaults(suiteName: "com.apple.dock")
            let preferenceFile = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/com.apple.dock.plist")
            let revision = try? preferenceFile.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate
            let screens = NSScreen.screens.map { Screen(frame: $0.frame, visible: $0.visibleFrame) }
            let configured = dock?.string(forKey: "orientation").flatMap(Edge.init(rawValue:))
            let edge = configured ?? ([Edge.left, .right, .bottom].first { edge in
                screens.contains {
                    switch edge {
                    case .left: $0.visible.minX - $0.frame.minX > 5
                    case .right: $0.frame.maxX - $0.visible.maxX > 5
                    case .bottom: $0.visible.minY - $0.frame.minY > 5
                    }
                }
            } ?? .bottom)
            let configuredSize = dock?.double(forKey: "tilesize") ?? 0
            return Self(screens: screens, edge: edge, autoHide: dock?.bool(forKey: "autohide") ?? false,
                        tileSize: configuredSize > 0 ? min(96, configuredSize) : 48,
                        dockRevision: revision,
                        dockPID: NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock")
                            .first?.processIdentifier)
        }
    }

    /// Reads only application identity and the matching item's geometry. The caller
    /// runs this off the main actor, and ordinary permission checks never prompt.
    static func accessibilityFrame(dockPID: pid_t, ownURL: URL, bundleID: String, name: String) -> CGRect? {
        guard AXIsProcessTrusted() else { return nil }
        let dock = AXUIElementCreateApplication(dockPID)
        guard AXUIElementSetMessagingTimeout(dock, 0.04) == .success else { return nil }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(120))
        func attribute(_ item: AXUIElement, _ name: String) -> CFTypeRef? {
            guard ContinuousClock.now < deadline,
                  AXUIElementSetMessagingTimeout(item, 0.04) == .success else { return nil }
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(item, name as CFString, &value) == .success ? value : nil
        }
        func frame(_ item: AXUIElement) -> CGRect? {
            guard let p = attribute(item, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
                  let s = attribute(item, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
            var point = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(p as! AXValue, .cgPoint, &point),
                  AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
            return CGRect(origin: point, size: size)
        }
        let lists = attribute(dock, kAXChildrenAttribute) as? [AXUIElement] ?? []
        var identityMatch: AXUIElement?
        for list in lists where (attribute(list, kAXRoleAttribute) as? String) == kAXListRole {
            let tiles = attribute(list, kAXChildrenAttribute) as? [AXUIElement] ?? []
            for tile in tiles {
                guard ContinuousClock.now < deadline else { break }
                guard attribute(tile, kAXTitleAttribute) as? String == name,
                      attribute(tile, kAXSubroleAttribute) as? String == "AXApplicationDockItem",
                      let raw = attribute(tile, kAXURLAttribute),
                      let url = (raw as? URL) ?? (raw as? String).flatMap(URL.init(string:)),
                      url.isFileURL else { continue }
                if url.standardizedFileURL.resolvingSymlinksInPath() == ownURL { return frame(tile) }
                if Bundle(url: url)?.bundleIdentifier == bundleID {
                    guard identityMatch == nil else { return nil }
                    identityMatch = tile
                }
            }
        }
        return identityMatch.flatMap(frame)
    }
}
