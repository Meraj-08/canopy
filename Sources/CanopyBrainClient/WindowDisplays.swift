import AppKit

/// All positions below are global accessibility points, not backing pixels.
/// Keep NSScreen.screens order intact so "display 1" always means the menu-bar display.
struct WindowDisplay: Equatable, Sendable {
    let id: CGDirectDisplayID
    let bounds: CGRect
    let workArea: CGRect

    init(id: CGDirectDisplayID, cocoaBounds: CGRect, visible: CGRect, primaryTop: CGFloat) {
        func convert(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX, y: primaryTop - rect.maxY, width: rect.width, height: rect.height)
        }
        self.id = id
        bounds = convert(cocoaBounds)
        workArea = convert(visible)
    }

    @MainActor static func current() -> [WindowDisplay] {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return [] }
        var displays: [Self] = []
        for screen in screens {
            // Never skip a screen and silently renumber subsequent destinations.
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  number.uint32Value != kCGNullDirectDisplay else { return [] }
            displays.append(Self(id: number.uint32Value, cocoaBounds: screen.frame,
                                 visible: screen.visibleFrame, primaryTop: primary.frame.maxY))
        }
        return displays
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

    static func containing(_ frame: CGRect, displays: [Self]) -> Self? {
        guard frame.size.width > 0, frame.size.height > 0, !frame.isInfinite,
              frame.minX.isFinite, frame.minY.isFinite, frame.maxX.isFinite, frame.maxY.isFinite
        else { return nil }
        let candidates = displays.filter { $0.workArea.contains(frame) }
        return candidates.count == 1 ? candidates.first : nil
    }

    static func canRestore(_ frame: CGRect, on id: CGDirectDisplayID, displays: [Self]) -> Bool {
        containing(frame, displays: displays)?.id == id
    }
}
