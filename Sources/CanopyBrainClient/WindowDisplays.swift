import AppKit

/// All positions below are global accessibility points, not backing pixels.
/// Keep NSScreen.screens order intact so "display 1" always means the menu-bar display.
struct WindowDisplay: Equatable, Sendable {
    let bounds: CGRect
    let workArea: CGRect

    init(cocoaBounds: CGRect, visible: CGRect, primaryTop: CGFloat) {
        func convert(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX, y: primaryTop - rect.maxY, width: rect.width, height: rect.height)
        }
        bounds = convert(cocoaBounds)
        workArea = convert(visible)
    }

    @MainActor static func current() -> [WindowDisplay] {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return [] }
        return screens.map {
            WindowDisplay(cocoaBounds: $0.frame, visible: $0.visibleFrame, primaryTop: primary.frame.maxY)
        }
    }

    @MainActor static func currentDisplayGeometries() -> [DisplayGeometry] {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return [] }
        let primaryTop = primary.frame.maxY
        return screens.compactMap { screen in
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else {
                return nil
            }
            let axY = primaryTop - screen.frame.maxY
            return DisplayGeometry(
                id: id,
                widthPt: Double(screen.frame.width),
                heightPt: Double(screen.frame.height),
                scale: Double(screen.backingScaleFactor),
                originX: Double(screen.frame.minX),
                originY: Double(axY)
            )
        }
    }

    static func destination(_ request: String, window: CGRect, displays: [Self]) -> CGRect? {
        guard !window.isEmpty, !displays.isEmpty else { return nil }
        let words = request.lowercased().split(separator: " ").map(String.init)
        if words.first == "frame" {
            guard words.count == 5, let x = Int(words[1]), let y = Int(words[2]),
                  let width = Int(words[3]), let height = Int(words[4]),
                  width >= 160, height >= 100 else { return nil }
            let frame = CGRect(x: x, y: y, width: width, height: height)
            return displays.contains { $0.workArea.contains(frame) } ? frame : nil
        }

        var placement = words
        let destination: Self
        if words.count >= 4 && words.suffix(3).prefix(2).elementsEqual(["on", "display"]) {
            guard let index = Int(words[words.count - 1]), index > 0, index <= displays.count else { return nil }
            destination = displays[index - 1]
            placement.removeLast(3)
        } else {
            let center = CGPoint(x: window.midX, y: window.midY)
            guard let current = displays.first(where: { $0.bounds.contains(center) }) else { return nil }
            destination = current
        }
        guard !destination.workArea.isEmpty else { return nil }
        return WindowPlacement.destination(position: placement.joined(separator: " "), window: window,
                                           workArea: destination.workArea)
    }

    /// Requiring the old display and work area to remain present avoids restoring
    /// onto a disconnected monitor or under a relocated menu bar.
    static func canRestore(_ frame: CGRect, displays: [Self]) -> Bool {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        return displays.contains {
            $0.bounds.contains(center) && frame.minY >= $0.workArea.minY - 2 &&
            frame.minY + 24 <= $0.workArea.maxY
        }
    }
}
