import AppKit
import CoreGraphics
import CryptoKit
import Foundation

/// Safe-area insets (menu bar, Dock, notch, and auxiliary top areas) in global accessibility points.
public struct DisplaySafeAreaInsets: Equatable, Sendable, Codable {
    public let top: CGFloat
    public let left: CGFloat
    public let bottom: CGFloat
    public let right: CGFloat
    public let auxiliaryTopLeft: CGRect
    public let auxiliaryTopRight: CGRect
    public let hasNotch: Bool

    public init(
        top: CGFloat = 0,
        left: CGFloat = 0,
        bottom: CGFloat = 0,
        right: CGFloat = 0,
        auxiliaryTopLeft: CGRect = .zero,
        auxiliaryTopRight: CGRect = .zero,
        hasNotch: Bool = false
    ) {
        self.top = max(0, top)
        self.left = max(0, left)
        self.bottom = max(0, bottom)
        self.right = max(0, right)
        self.auxiliaryTopLeft = auxiliaryTopLeft
        self.auxiliaryTopRight = auxiliaryTopRight
        self.hasNotch = hasNotch
    }
}

/// Active Space context for a physical display.
public struct DisplaySpaceContext: Equatable, Sendable, Codable {
    public let spaceID: UInt64
    public let isActiveSpace: Bool
    public let isFullScreenSpace: Bool
    public let label: String?

    public init(
        spaceID: UInt64,
        isActiveSpace: Bool = true,
        isFullScreenSpace: Bool = false,
        label: String? = nil
    ) {
        self.spaceID = spaceID
        self.isActiveSpace = isActiveSpace
        self.isFullScreenSpace = isFullScreenSpace
        self.label = label
    }
}

/// Result of resolving a monitor selector or target display. Ambiguous or missing targets
/// never fall back silently to the primary display.
public enum DisplayResolution: Equatable, Sendable {
    case resolved(WindowDisplay, index: Int)
    case ambiguous(String)
    case unavailable(String)

    public var display: WindowDisplay? {
        if case .resolved(let display, _) = self { return display }
        return nil
    }
}

/// Single pure coordinate-transform engine across AppKit Cocoa points, Accessibility/CG global points,
/// display-local points, mixed-DPI backing pixels, rotations, and cropped capture regions.
public enum DisplayCoordinateTransform {
    public static func cocoaToAX(_ rect: CGRect, primaryTop: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryTop - rect.maxY, width: rect.width, height: rect.height)
    }

    public static func axToCocoa(_ rect: CGRect, primaryTop: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryTop - rect.maxY, width: rect.width, height: rect.height)
    }

    public static func cocoaPointToAX(_ point: CGPoint, primaryTop: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryTop - point.y)
    }

    public static func axPointToCocoa(_ point: CGPoint, primaryTop: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryTop - point.y)
    }

    public static func axPointToDisplayLocal(_ point: CGPoint, displayBounds: CGRect) -> CGPoint {
        CGPoint(x: point.x - displayBounds.minX, y: point.y - displayBounds.minY)
    }

    public static func displayLocalPointToAX(_ point: CGPoint, displayBounds: CGRect) -> CGPoint {
        CGPoint(x: displayBounds.minX + point.x, y: displayBounds.minY + point.y)
    }

    public static func axToDisplayLocal(_ rect: CGRect, displayBounds: CGRect) -> CGRect {
        CGRect(
            x: rect.minX - displayBounds.minX,
            y: rect.minY - displayBounds.minY,
            width: rect.width,
            height: rect.height
        )
    }

    public static func displayLocalToAX(_ rect: CGRect, displayBounds: CGRect) -> CGRect {
        CGRect(
            x: displayBounds.minX + rect.minX,
            y: displayBounds.minY + rect.minY,
            width: rect.width,
            height: rect.height
        )
    }

    public static func normalizedRotation(_ degrees: Int) -> Int {
        let mod = ((degrees % 360) + 360) % 360
        switch mod {
        case 0, 90, 180, 270: return mod
        default: return 0
        }
    }

    /// Converts a display-local point in logical points into unrotated/raw backing pixels,
    /// respecting scale and clockwise display rotation (0, 90, 180, 270).
    public static func displayLocalPointToBackingPixel(
        _ point: CGPoint,
        displaySizePt: CGSize,
        scale: CGFloat,
        rotationDegrees: Int = 0
    ) -> CGPoint {
        let s = scale > 0 ? scale : 1.0
        switch normalizedRotation(rotationDegrees) {
        case 90:
            return CGPoint(x: (displaySizePt.height - point.y) * s, y: point.x * s)
        case 180:
            return CGPoint(x: (displaySizePt.width - point.x) * s, y: (displaySizePt.height - point.y) * s)
        case 270:
            return CGPoint(x: point.y * s, y: (displaySizePt.width - point.x) * s)
        default:
            return CGPoint(x: point.x * s, y: point.y * s)
        }
    }

    public static func backingPixelPointToDisplayLocal(
        _ pixel: CGPoint,
        displaySizePt: CGSize,
        scale: CGFloat,
        rotationDegrees: Int = 0
    ) -> CGPoint {
        let s = scale > 0 ? scale : 1.0
        switch normalizedRotation(rotationDegrees) {
        case 90:
            return CGPoint(x: pixel.y / s, y: displaySizePt.height - pixel.x / s)
        case 180:
            return CGPoint(x: displaySizePt.width - pixel.x / s, y: displaySizePt.height - pixel.y / s)
        case 270:
            return CGPoint(x: displaySizePt.width - pixel.y / s, y: pixel.x / s)
        default:
            return CGPoint(x: pixel.x / s, y: pixel.y / s)
        }
    }

    public static func axRectToBackingPixels(
        _ axRect: CGRect,
        displayBounds: CGRect,
        scale: CGFloat,
        rotationDegrees: Int = 0,
        cropOriginPx: CGPoint = .zero
    ) -> CGRect {
        let local = axToDisplayLocal(axRect, displayBounds: displayBounds)
        let p1 = displayLocalPointToBackingPixel(
            CGPoint(x: local.minX, y: local.minY),
            displaySizePt: displayBounds.size,
            scale: scale,
            rotationDegrees: rotationDegrees
        )
        let p2 = displayLocalPointToBackingPixel(
            CGPoint(x: local.maxX, y: local.maxY),
            displaySizePt: displayBounds.size,
            scale: scale,
            rotationDegrees: rotationDegrees
        )
        return CGRect(
            x: min(p1.x, p2.x) - cropOriginPx.x,
            y: min(p1.y, p2.y) - cropOriginPx.y,
            width: abs(p2.x - p1.x),
            height: abs(p2.y - p1.y)
        )
    }

    public static func backingPixelsToAXRect(
        _ pixelRect: CGRect,
        displayBounds: CGRect,
        scale: CGFloat,
        rotationDegrees: Int = 0,
        cropOriginPx: CGPoint = .zero
    ) -> CGRect {
        let adjusted = CGRect(
            x: pixelRect.minX + cropOriginPx.x,
            y: pixelRect.minY + cropOriginPx.y,
            width: pixelRect.width,
            height: pixelRect.height
        )
        let l1 = backingPixelPointToDisplayLocal(
            CGPoint(x: adjusted.minX, y: adjusted.minY),
            displaySizePt: displayBounds.size,
            scale: scale,
            rotationDegrees: rotationDegrees
        )
        let l2 = backingPixelPointToDisplayLocal(
            CGPoint(x: adjusted.maxX, y: adjusted.maxY),
            displaySizePt: displayBounds.size,
            scale: scale,
            rotationDegrees: rotationDegrees
        )
        let local = CGRect(
            x: min(l1.x, l2.x),
            y: min(l1.y, l2.y),
            width: abs(l2.x - l1.x),
            height: abs(l2.y - l1.y)
        )
        return displayLocalToAX(local, displayBounds: displayBounds)
    }

    public static func axPointToBackingPixel(
        _ axPoint: CGPoint,
        displayBounds: CGRect,
        scale: CGFloat,
        rotationDegrees: Int = 0,
        cropOriginPx: CGPoint = .zero
    ) -> CGPoint {
        let local = axPointToDisplayLocal(axPoint, displayBounds: displayBounds)
        let raw = displayLocalPointToBackingPixel(
            local,
            displaySizePt: displayBounds.size,
            scale: scale,
            rotationDegrees: rotationDegrees
        )
        return CGPoint(x: raw.x - cropOriginPx.x, y: raw.y - cropOriginPx.y)
    }

    public static func backingPixelToAXPoint(
        _ pixelPoint: CGPoint,
        displayBounds: CGRect,
        scale: CGFloat,
        rotationDegrees: Int = 0,
        cropOriginPx: CGPoint = .zero
    ) -> CGPoint {
        let adjusted = CGPoint(x: pixelPoint.x + cropOriginPx.x, y: pixelPoint.y + cropOriginPx.y)
        let local = backingPixelPointToDisplayLocal(
            adjusted,
            displaySizePt: displayBounds.size,
            scale: scale,
            rotationDegrees: rotationDegrees
        )
        return displayLocalPointToAX(local, displayBounds: displayBounds)
    }

    /// Maps normalized `[0, 1]` coordinates onto a specific display's global AX point space,
    /// optionally clamping inside its safe `workArea` (respecting menu bar, Dock, and notch).
    public static func normalizedToAXPoint(
        nx: Double,
        ny: Double,
        on display: WindowDisplay,
        withinWorkArea: Bool = true
    ) -> CGPoint? {
        guard nx.isFinite, ny.isFinite, (0.0...1.0).contains(nx), (0.0...1.0).contains(ny) else {
            return nil
        }
        let area = withinWorkArea ? display.workArea : display.bounds
        guard !area.isEmpty, area.width > 0, area.height > 0 else { return nil }
        return CGPoint(
            x: area.minX + CGFloat(nx) * area.width,
            y: area.minY + CGFloat(ny) * area.height
        )
    }

    /// Converts an image pixel inside a captured display or window image directly into global AX points
    /// and verifies containment inside both the window bounds and target display bounds.
    public static func imagePixelToAXPoint(
        _ pixelPoint: CGPoint,
        imageSizePx: CGSize,
        windowBounds: CGRect,
        display: WindowDisplay,
        windowCrop: CGRect? = nil,
        imageContent: CGRect? = nil
    ) -> CGPoint? {
        let scope = WindowCaptureScope(
            pid: 1,
            bundle: "canopy.transform",
            windowID: 1,
            bounds: windowBounds,
            display: display.displayGeometry
        )
        guard let point = scope.axPoint(
            fromImagePixel: pixelPoint,
            imageSizePx: imageSizePx,
            windowCrop: windowCrop,
            imageContent: imageContent
        ) else {
            return nil
        }
        guard display.bounds.contains(point) else { return nil }
        return point
    }

    /// Snaps a point-space rect onto the destination display's physical backing-pixel grid.
    public static func pixelSnap(_ axRect: CGRect, displayBounds: CGRect, scale: CGFloat) -> CGRect {
        let s = scale > 0 ? scale : 1.0
        func snap(_ v: CGFloat) -> CGFloat { (v * s).rounded() / s }
        let localX = snap(axRect.minX - displayBounds.minX)
        let localY = snap(axRect.minY - displayBounds.minY)
        // Adjacent tiles must share the same rounded edge on odd-sized work areas.
        let w = snap(axRect.maxX - displayBounds.minX) - localX
        let h = snap(axRect.maxY - displayBounds.minY) - localY
        return CGRect(x: displayBounds.minX + localX, y: displayBounds.minY + localY, width: w, height: h)
    }

    /// Converts a pixel coordinate rectangle on `source` into global AX points, then maps its
    /// relative work-area position onto `destination` (for mixed-DPI display migration).
    public static func mapBackingPixelRect(
        _ sourcePixelRect: CGRect,
        from source: WindowDisplay,
        to destination: WindowDisplay,
        sourceCropOriginPx: CGPoint = .zero
    ) -> CGRect {
        let sourceAX = backingPixelsToAXRect(
            sourcePixelRect,
            displayBounds: source.bounds,
            scale: source.scale,
            rotationDegrees: source.rotationDegrees,
            cropOriginPx: sourceCropOriginPx
        )
        guard !source.workArea.isEmpty, !destination.workArea.isEmpty else { return sourceAX }
        let rx = (sourceAX.minX - source.workArea.minX) / source.workArea.width
        let ry = (sourceAX.minY - source.workArea.minY) / source.workArea.height
        let rw = min(1.0, sourceAX.width / source.workArea.width)
        let rh = min(1.0, sourceAX.height / source.workArea.height)
        let mapped = CGRect(
            x: destination.workArea.minX + rx * destination.workArea.width,
            y: destination.workArea.minY + ry * destination.workArea.height,
            width: rw * destination.workArea.width,
            height: rh * destination.workArea.height
        )
        return pixelSnap(mapped, displayBounds: destination.bounds, scale: destination.scale)
    }
}

/// All positions below are global accessibility points, not backing pixels.
/// Keep NSScreen.screens order intact so "display 1" always means the menu-bar display.
public struct WindowDisplay: Equatable, Sendable {
    public let id: UInt32
    public let bounds: CGRect
    public let workArea: CGRect
    public let cocoaBounds: CGRect
    public let cocoaVisibleFrame: CGRect
    public let primaryTop: CGFloat
    public let scale: CGFloat
    public let rotationDegrees: Int
    public let isPrimary: Bool
    public let safeAreaInsets: DisplaySafeAreaInsets
    public let activeSpace: DisplaySpaceContext?

    public init(
        cocoaBounds: CGRect,
        visible: CGRect,
        primaryTop: CGFloat,
        id: UInt32 = 0,
        scale: CGFloat = 1.0,
        rotationDegrees: Int = 0,
        isPrimary: Bool? = nil,
        notchTopInset: CGFloat = 0,
        auxiliaryTopLeft: CGRect = .zero,
        auxiliaryTopRight: CGRect = .zero,
        activeSpace: DisplaySpaceContext? = nil
    ) {
        let convertedBounds = DisplayCoordinateTransform.cocoaToAX(cocoaBounds, primaryTop: primaryTop)
        var convertedWork = DisplayCoordinateTransform.cocoaToAX(visible, primaryTop: primaryTop)
        let effectiveNotchTop = max(0, notchTopInset)
        if effectiveNotchTop > 0 {
            let safeMinY = convertedBounds.minY + effectiveNotchTop
            if convertedWork.minY < safeMinY {
                let delta = safeMinY - convertedWork.minY
                convertedWork = CGRect(
                    x: convertedWork.minX,
                    y: safeMinY,
                    width: convertedWork.width,
                    height: max(0, convertedWork.height - delta)
                )
            }
        }
        self.id = id
        self.bounds = convertedBounds
        self.workArea = convertedWork
        self.cocoaBounds = cocoaBounds
        self.cocoaVisibleFrame = visible
        self.primaryTop = primaryTop
        self.scale = scale > 0 ? scale : 1.0
        self.rotationDegrees = DisplayCoordinateTransform.normalizedRotation(rotationDegrees)
        self.isPrimary = isPrimary ?? (cocoaBounds.origin == .zero)
        let auxLeftAX = auxiliaryTopLeft.isEmpty ? .zero : DisplayCoordinateTransform.cocoaToAX(auxiliaryTopLeft, primaryTop: primaryTop)
        let auxRightAX = auxiliaryTopRight.isEmpty ? .zero : DisplayCoordinateTransform.cocoaToAX(auxiliaryTopRight, primaryTop: primaryTop)
        self.safeAreaInsets = DisplaySafeAreaInsets(
            top: max(0, convertedWork.minY - convertedBounds.minY),
            left: max(0, convertedWork.minX - convertedBounds.minX),
            bottom: max(0, convertedBounds.maxY - convertedWork.maxY),
            right: max(0, convertedBounds.maxX - convertedWork.maxX),
            auxiliaryTopLeft: auxLeftAX,
            auxiliaryTopRight: auxRightAX,
            hasNotch: effectiveNotchTop > 0 || !auxiliaryTopLeft.isEmpty || !auxiliaryTopRight.isEmpty
        )
        self.activeSpace = activeSpace
    }

    public var displayGeometry: DisplayGeometry {
        DisplayGeometry(
            id: id,
            widthPt: Double(bounds.width),
            heightPt: Double(bounds.height),
            scale: Double(scale),
            originX: Double(bounds.minX),
            originY: Double(bounds.minY)
        )
    }

    public func axToCocoa(_ rect: CGRect) -> CGRect {
        DisplayCoordinateTransform.axToCocoa(rect, primaryTop: primaryTop)
    }

    public func axToDisplayLocal(_ rect: CGRect) -> CGRect {
        DisplayCoordinateTransform.axToDisplayLocal(rect, displayBounds: bounds)
    }

    public func axToBackingPixels(_ rect: CGRect, cropOriginPx: CGPoint = .zero) -> CGRect {
        DisplayCoordinateTransform.axRectToBackingPixels(
            rect,
            displayBounds: bounds,
            scale: scale,
            rotationDegrees: rotationDegrees,
            cropOriginPx: cropOriginPx
        )
    }

    public func backingPixelsToAX(_ pixelRect: CGRect, cropOriginPx: CGPoint = .zero) -> CGRect {
        DisplayCoordinateTransform.backingPixelsToAXRect(
            pixelRect,
            displayBounds: bounds,
            scale: scale,
            rotationDegrees: rotationDegrees,
            cropOriginPx: cropOriginPx
        )
    }

    public func axPointToBackingPixel(_ point: CGPoint, cropOriginPx: CGPoint = .zero) -> CGPoint {
        DisplayCoordinateTransform.axPointToBackingPixel(
            point,
            displayBounds: bounds,
            scale: scale,
            rotationDegrees: rotationDegrees,
            cropOriginPx: cropOriginPx
        )
    }

    public func backingPixelToAXPoint(_ pixel: CGPoint, cropOriginPx: CGPoint = .zero) -> CGPoint {
        DisplayCoordinateTransform.backingPixelToAXPoint(
            pixel,
            displayBounds: bounds,
            scale: scale,
            rotationDegrees: rotationDegrees,
            cropOriginPx: cropOriginPx
        )
    }

    /// Returns true if `point` lies inside this display's bounds and outside any hardware notch cutout.
    public func containsPointSafely(_ point: CGPoint) -> Bool {
        guard point.x.isFinite, point.y.isFinite, bounds.contains(point) else { return false }
        guard safeAreaInsets.hasNotch, safeAreaInsets.top > 0 else { return true }
        let topBandMaxY = bounds.minY + safeAreaInsets.top
        if point.y < topBandMaxY {
            // Inside the top notch band: allow only the left/right auxiliary menu areas when known,
            // otherwise exclude the top notch band entirely.
            if !safeAreaInsets.auxiliaryTopLeft.isEmpty || !safeAreaInsets.auxiliaryTopRight.isEmpty {
                return safeAreaInsets.auxiliaryTopLeft.contains(point) || safeAreaInsets.auxiliaryTopRight.contains(point)
            }
            return false
        }
        return true
    }

    /// Resolves the single display matching `id`, never falling back to primary.
    public static func resolveDisplay(id: UInt32, in displays: [Self]) -> DisplayResolution {
        guard id != 0 else { return .unavailable("Display ID must be non-zero.") }
        let matches = displays.enumerated().filter { $0.element.id == id }
        if matches.count == 1, let match = matches.first {
            return .resolved(match.element, index: match.offset)
        }
        if matches.count > 1 {
            return .ambiguous("Multiple displays share display ID \(id).")
        }
        return .unavailable("Display ID \(id) is not connected.")
    }

    /// Resolves the single display containing a global AX point, never falling back to primary.
    public static func resolveDisplay(atAXPoint point: CGPoint, in displays: [Self]) -> DisplayResolution {
        guard !displays.isEmpty else { return .unavailable("No displays available.") }
        guard point.x.isFinite, point.y.isFinite else {
            return .unavailable("Point coordinates must be finite.")
        }
        let matches = displays.enumerated().filter { $0.element.bounds.contains(point) }
        if matches.count == 1, let match = matches.first {
            return .resolved(match.element, index: match.offset)
        }
        if matches.count > 1 {
            return .ambiguous("Point falls inside multiple overlapping displays.")
        }
        return .unavailable("Point does not lie on any connected display.")
    }

    /// Stable, deterministic hash across display IDs, bounds, workAreas, scales, rotations, and Spaces.
    public static func topologyRevision(for displays: [Self]) -> UInt64 {
        var payload = Data("canopy.topology.v1\n".utf8)
        for d in displays {
            let line = "\(d.id)|\(d.bounds.minX),\(d.bounds.minY),\(d.bounds.width),\(d.bounds.height)|"
                + "\(d.workArea.minX),\(d.workArea.minY),\(d.workArea.width),\(d.workArea.height)|"
                + "\(d.scale)|\(d.rotationDegrees)|\(d.isPrimary)|"
                + "\(d.activeSpace?.spaceID ?? 0)|\(d.activeSpace?.isFullScreenSpace ?? false)\n"
            payload.append(contentsOf: line.utf8)
        }
        let digest = SHA256.hash(data: payload)
        var value: UInt64 = 0
        for byte in digest.prefix(8) {
            value = (value << 8) | UInt64(byte)
        }
        return value
    }

    @MainActor public static func current() -> [WindowDisplay] {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return [] }
        let primaryTop = primary.frame.maxY
        return screens.enumerated().map { index, screen in
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            let rotation = id != 0 ? Int(CGDisplayRotation(id).rounded()) : 0
            let notchTop = screen.safeAreaInsets.top
            let auxLeft = screen.auxiliaryTopLeftArea ?? .zero
            let auxRight = screen.auxiliaryTopRightArea ?? .zero
            return WindowDisplay(
                cocoaBounds: screen.frame,
                visible: screen.visibleFrame,
                primaryTop: primaryTop,
                id: id,
                scale: screen.backingScaleFactor,
                rotationDegrees: rotation,
                isPrimary: index == 0 || screen == primary,
                notchTopInset: notchTop,
                auxiliaryTopLeft: auxLeft,
                auxiliaryTopRight: auxRight
            )
        }
    }

    @MainActor public static func currentDisplayGeometries() -> [DisplayGeometry] {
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

    /// For an unconstrained move, prefer another usable display. Explicit
    /// display selectors must still resolve exactly, without fallback.
    func workAreaPreferringAnotherDisplay(in displays: [Self], minimum: CGSize) -> CGRect? {
        func fits(_ display: Self) -> Bool {
            display.activeSpace?.isFullScreenSpace != true &&
                display.workArea.width >= minimum.width && display.workArea.height >= minimum.height
        }
        if let other = displays.first(where: { $0 != self && fits($0) }) { return other.workArea }
        return displays.contains(self) && fits(self) ? workArea : nil
    }

    /// Resolves the single unambiguous display containing a window frame, never falling back to primary.
    public static func resolveDisplay(containing window: CGRect, in displays: [Self]) -> DisplayResolution {
        guard !displays.isEmpty else {
            return .unavailable("No displays available.")
        }
        guard !window.isEmpty, !window.isNull, !window.isInfinite,
              window.midX.isFinite, window.midY.isFinite else {
            return .unavailable("Window bounds are invalid or empty.")
        }
        let center = CGPoint(x: window.midX, y: window.midY)
        let centerMatches = displays.enumerated().filter { $0.element.bounds.contains(center) }
        if centerMatches.count == 1, let match = centerMatches.first {
            return .resolved(match.element, index: match.offset)
        }
        if centerMatches.count > 1 {
            return .ambiguous("Window center falls inside multiple overlapping displays.")
        }
        // If center is slightly outside (e.g. off edge), evaluate intersection areas without guessing ties.
        var intersections: [(index: Int, display: Self, area: CGFloat)] = []
        for (index, display) in displays.enumerated() {
            let overlap = display.bounds.intersection(window)
            if !overlap.isEmpty {
                intersections.append((index, display, overlap.width * overlap.height))
            }
        }
        guard !intersections.isEmpty else {
            return .unavailable("Window does not intersect any known display.")
        }
        let sorted = intersections.sorted { $0.area > $1.area }
        if sorted.count >= 2 && abs(sorted[0].area - sorted[1].area) <= max(16.0, sorted[0].area * 0.05) {
            return .ambiguous("Window spans multiple displays nearly equally.")
        }
        return .resolved(sorted[0].display, index: sorted[0].index)
    }

    /// Resolves an explicit monitor selector ("display 2", "primary", "secondary", "middle monitor",
    /// "left monitor", "right monitor") with strict ambiguity detection and zero primary fallback.
    public static func resolveSelector(
        _ selector: String,
        window: CGRect,
        displays: [Self],
        requiredSpaceID: UInt64? = nil
    ) -> DisplayResolution {
        guard !displays.isEmpty else {
            return .unavailable("No displays available.")
        }
        let normalized = selector.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")

        let resolved: DisplayResolution
        if normalized.isEmpty {
            resolved = resolveDisplay(containing: window, in: displays)
        } else {
            let words = normalized.split(separator: " ").map(String.init)
            if words.count == 2 && words[0] == "display" {
                guard let index = Int(words[1]), String(index) == words[1],
                      index >= 1, index <= displays.count else {
                    return .unavailable("Display index '\(selector)' is out of range or malformed.")
                }
                resolved = .resolved(displays[index - 1], index: index - 1)
            } else {
                switch normalized {
                case "primary", "primary display", "primary monitor", "main", "main display", "main monitor":
                    let primaries = displays.enumerated().filter { $0.element.isPrimary }
                    if primaries.count == 1, let match = primaries.first {
                        resolved = .resolved(match.element, index: match.offset)
                    } else if primaries.isEmpty {
                        resolved = .unavailable("No primary display could be uniquely identified.")
                    } else {
                        resolved = .ambiguous("Multiple displays are marked as primary.")
                    }

                case "secondary", "secondary display", "secondary monitor":
                    let secondaries = displays.enumerated().filter { !$0.element.isPrimary }
                    if secondaries.count == 1, let match = secondaries.first {
                        resolved = .resolved(match.element, index: match.offset)
                    } else if secondaries.isEmpty {
                        resolved = .unavailable("No secondary display is connected.")
                    } else {
                        resolved = .ambiguous("Multiple secondary displays exist; specify an explicit display.")
                    }

                case "middle", "middle display", "middle monitor", "center display", "center monitor":
                    resolved = resolveMiddleDisplay(in: displays)

                case "left display", "left monitor", "leftmost display", "leftmost monitor":
                    resolved = resolveEdgeDisplay(in: displays, leftmost: true)

                case "right display", "right monitor", "rightmost display", "rightmost monitor":
                    resolved = resolveEdgeDisplay(in: displays, leftmost: false)

                default:
                    return .unavailable("Unrecognized monitor selector '\(selector)'.")
                }
            }
        }

        guard case .resolved(let target, let index) = resolved else {
            return resolved
        }
        if target.workArea.isEmpty {
            return .unavailable("Target display \(index + 1) has an empty work area.")
        }
        if let space = target.activeSpace {
            if space.isFullScreenSpace {
                return .unavailable("Target display \(index + 1) is hosting a full-screen Space.")
            }
            if let requiredSpaceID, space.spaceID != requiredSpaceID {
                return .unavailable("Target display \(index + 1) is on Space \(space.spaceID), expected \(requiredSpaceID).")
            }
        } else if requiredSpaceID != nil {
            return .unavailable("Space identity unavailable on target display \(index + 1).")
        }
        return .resolved(target, index: index)
    }

    private static func resolveMiddleDisplay(in displays: [Self]) -> DisplayResolution {
        guard displays.count >= 3 else {
            return .unavailable("At least three displays are needed to identify a middle monitor.")
        }
        guard !displays.count.isMultiple(of: 2) else {
            return .ambiguous("An even number of displays (\(displays.count)) has no unique middle monitor.")
        }
        let indexed = displays.enumerated().map { (index: $0.offset, display: $0.element) }
        let byX = indexed.sorted { $0.display.bounds.midX < $1.display.bounds.midX }
        let byY = indexed.sorted { $0.display.bounds.midY < $1.display.bounds.midY }

        let strictlyHorizontal = isStrictlyOrderedAlongAxis(byX.map(\.display.bounds), horizontal: true)
        let strictlyVertical = isStrictlyOrderedAlongAxis(byY.map(\.display.bounds), horizontal: false)

        if strictlyHorizontal && !strictlyVertical {
            let mid = byX[byX.count / 2]
            return .resolved(mid.display, index: mid.index)
        }
        if strictlyVertical && !strictlyHorizontal {
            let mid = byY[byY.count / 2]
            return .resolved(mid.display, index: mid.index)
        }
        if strictlyHorizontal && strictlyVertical {
            let midX = byX[byX.count / 2]
            let midY = byY[byY.count / 2]
            if midX.index == midY.index {
                return .resolved(midX.display, index: midX.index)
            }
        }
        return .ambiguous("Display arrangement is ambiguous for 'middle monitor'.")
    }

    private static func resolveEdgeDisplay(in displays: [Self], leftmost: Bool) -> DisplayResolution {
        guard displays.count >= 2 else {
            return .unavailable("At least two displays are needed to resolve left/right monitor.")
        }
        let indexed = displays.enumerated().map { (index: $0.offset, display: $0.element) }
        let sorted = indexed.sorted {
            leftmost ? ($0.display.bounds.midX < $1.display.bounds.midX)
                     : ($0.display.bounds.midX > $1.display.bounds.midX)
        }
        guard sorted.count >= 2,
              abs(sorted[0].display.bounds.midX - sorted[1].display.bounds.midX) > 10 else {
            return .ambiguous("Multiple displays share the edge horizontal position.")
        }
        return .resolved(sorted[0].display, index: sorted[0].index)
    }

    /// Checks that sorted display bounds progress monotonically without stacked overlap on the primary axis.
    private static func isStrictlyOrderedAlongAxis(_ rects: [CGRect], horizontal: Bool) -> Bool {
        guard rects.count >= 2 else { return true }
        for i in 0..<(rects.count - 1) {
            let a = rects[i]
            let b = rects[i + 1]
            let centerDelta = horizontal ? (b.midX - a.midX) : (b.midY - a.midY)
            if centerDelta <= 10 { return false }
            let crossOverlap = horizontal
                ? min(a.maxY, b.maxY) - max(a.minY, b.minY)
                : min(a.maxX, b.maxX) - max(a.minX, b.minX)
            let axisOverlap = horizontal
                ? min(a.maxX, b.maxX) - max(a.minX, b.minX)
                : min(a.maxY, b.maxY) - max(a.minY, b.minY)
            let minSpan = horizontal ? min(a.width, b.width) : min(a.height, b.height)
            // Stacked displays (overlap along the axis with no orthogonal intersection) are 2D/ambiguous.
            if axisOverlap > minSpan * 0.25 && crossOverlap <= 0 {
                return false
            }
        }
        return true
    }

    public struct ResolvedDestination: Equatable, Sendable {
        public let frame: CGRect
        public let display: WindowDisplay
        public let displayIndex: Int
    }

    public static func resolveDestination(
        _ request: String,
        window: CGRect,
        displays: [Self],
        requiredSpaceID: UInt64? = nil,
        pixelAligned: Bool = false
    ) -> ResolvedDestination? {
        guard !window.isEmpty, !window.isNull, !window.isInfinite, !displays.isEmpty else { return nil }
        let words = request.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return nil }

        if words.first == "frame" {
            guard words.count == 5, let x = Int(words[1]), let y = Int(words[2]),
                  let width = Int(words[3]), let height = Int(words[4]),
                  width >= 160, height >= 100 else { return nil }
            let frame = CGRect(x: x, y: y, width: width, height: height)
            let matching = displays.enumerated().filter { _, display in
                guard display.activeSpace?.isFullScreenSpace != true else { return false }
                if let requiredSpaceID, display.activeSpace?.spaceID != requiredSpaceID { return false }
                return display.workArea.contains(frame)
            }
            guard matching.count == 1, let match = matching.first else { return nil }
            return ResolvedDestination(frame: frame, display: match.element, displayIndex: match.offset)
        }

        let positionText: String
        let monitorSelector: String
        if let onIndex = words.firstIndex(of: "on") {
            guard onIndex > 0, onIndex + 1 < words.count,
                  !words[(onIndex + 1)...].contains("on") else { return nil }
            positionText = words[..<onIndex].joined(separator: " ")
            monitorSelector = words[(onIndex + 1)...].joined(separator: " ")
        } else {
            positionText = words.joined(separator: " ")
            monitorSelector = ""
        }

        guard case .resolved(let destination, let index) = resolveSelector(
            monitorSelector,
            window: window,
            displays: displays,
            requiredSpaceID: requiredSpaceID
        ) else { return nil }

        guard let frame = WindowPlacement.destination(
            position: positionText,
            window: window,
            workArea: destination.workArea
        ) else { return nil }

        let finalFrame: CGRect
        if pixelAligned {
            let snapped = DisplayCoordinateTransform.pixelSnap(frame, displayBounds: destination.bounds, scale: destination.scale)
            if destination.workArea.contains(snapped) {
                finalFrame = snapped
            } else if destination.workArea.contains(frame) {
                finalFrame = frame
            } else {
                return nil
            }
        } else {
            finalFrame = frame
        }
        return ResolvedDestination(frame: finalFrame, display: destination, displayIndex: index)
    }

    public static func destination(_ request: String, window: CGRect, displays: [Self]) -> CGRect? {
        resolveDestination(request, window: window, displays: displays)?.frame
    }

    /// Requiring the old display and work area to remain present avoids restoring
    /// onto a disconnected monitor or under a relocated menu bar.
    public static func canRestore(_ frame: CGRect, displays: [Self]) -> Bool {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        return displays.contains {
            $0.activeSpace?.isFullScreenSpace != true &&
            $0.bounds.contains(center) && frame.minY >= $0.workArea.minY - 2 &&
            frame.minY + 24 <= $0.workArea.maxY
        }
    }
}
