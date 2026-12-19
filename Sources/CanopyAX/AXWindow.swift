import AppKit
import ApplicationServices
import CanopyCore

private enum ScopeError: LocalizedError {
    case permission, focus, malformed, changed, uncertain

    var errorDescription: String? {
        switch self {
        case .permission: "Enable Accessibility for Canopy in System Settings."
        case .focus: "Keep the original Field Notes window in front and dismiss any dialogs."
        case .malformed: "Could not identify the Field Notes controls."
        case .changed: "The note or window changed. Select it again."
        case .uncertain: "The app did not confirm the press. Inspect the selected note."
        }
    }
}

/// Multi-display descriptor in global accessibility points for CanopyAX geometry verification.
public struct AXDisplayDescriptor: Equatable, Sendable {
    public let id: UInt32
    public let bounds: CGRect
    public let workArea: CGRect
    public let primaryTop: CGFloat
    public let scale: CGFloat
    public let isPrimary: Bool
    public let notchTopInset: CGFloat
    public let isFullScreenSpace: Bool
    public let spaceID: UInt64?

    public init(
        id: UInt32,
        cocoaBounds: CGRect,
        cocoaVisibleFrame: CGRect,
        primaryTop: CGFloat,
        scale: CGFloat = 1.0,
        isPrimary: Bool? = nil,
        notchTopInset: CGFloat = 0,
        isFullScreenSpace: Bool = false,
        spaceID: UInt64? = nil
    ) {
        func convert(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX, y: primaryTop - rect.maxY, width: rect.width, height: rect.height)
        }
        let axBounds = convert(cocoaBounds)
        var axWork = convert(cocoaVisibleFrame)
        let clampedNotch = max(0, notchTopInset)
        if clampedNotch > 0 {
            let safeTop = axBounds.minY + clampedNotch
            if axWork.minY < safeTop {
                let delta = safeTop - axWork.minY
                axWork = CGRect(x: axWork.minX, y: safeTop, width: axWork.width, height: max(0, axWork.height - delta))
            }
        }
        self.id = id
        self.bounds = axBounds
        self.workArea = axWork
        self.primaryTop = primaryTop
        self.scale = scale > 0 ? scale : 1.0
        self.isPrimary = isPrimary ?? (cocoaBounds.origin == .zero)
        self.notchTopInset = clampedNotch
        self.isFullScreenSpace = isFullScreenSpace
        self.spaceID = spaceID
    }

    public func cocoaToAX(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: primaryTop - rect.maxY, width: rect.width, height: rect.height)
    }

    public func axToCocoa(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: primaryTop - rect.maxY, width: rect.width, height: rect.height)
    }

    public func axToBackingPixels(_ axRect: CGRect) -> CGRect {
        CGRect(
            x: (axRect.minX - bounds.minX) * scale,
            y: (axRect.minY - bounds.minY) * scale,
            width: axRect.width * scale,
            height: axRect.height * scale
        )
    }

    public func backingPixelsToAX(_ pixelRect: CGRect) -> CGRect {
        CGRect(
            x: bounds.minX + pixelRect.minX / scale,
            y: bounds.minY + pixelRect.minY / scale,
            width: pixelRect.width / scale,
            height: pixelRect.height / scale
        )
    }

    @MainActor public static func current() -> [AXDisplayDescriptor] {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return [] }
        let top = primary.frame.maxY
        return screens.enumerated().map { index, screen in
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            return AXDisplayDescriptor(
                id: id,
                cocoaBounds: screen.frame,
                cocoaVisibleFrame: screen.visibleFrame,
                primaryTop: top,
                scale: screen.backingScaleFactor,
                isPrimary: index == 0 || screen == primary,
                notchTopInset: screen.safeAreaInsets.top
            )
        }
    }
}

public enum AXWindowFrameStep: Equatable, Sendable {
    case resize(CGSize)
    case move(CGPoint)
}

public enum AXWindowPlacementOutcome: Equatable, Sendable {
    case verified(actual: CGRect, displayID: UInt32)
    case partial(actual: CGRect, displayID: UInt32, reason: String)
    case rejected(reason: String)
}

/// Pure multi-display geometry and independent post-move verification helpers for CanopyAX.
public enum AXWindowGeometry {
    public static func matches(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 2.0) -> Bool {
        abs(a.minX - b.minX) <= tolerance &&
        abs(a.minY - b.minY) <= tolerance &&
        abs(a.width - b.width) <= tolerance &&
        abs(a.height - b.height) <= tolerance
    }

    public static func transitionSteps(from current: CGRect, to destination: CGRect) -> [AXWindowFrameStep] {
        let intermediate = CGSize(width: min(current.width, destination.width),
                                  height: min(current.height, destination.height))
        var steps: [AXWindowFrameStep] = []
        if intermediate != current.size { steps.append(.resize(intermediate)) }
        steps.append(.move(destination.origin))
        if intermediate != destination.size {
            steps.append(.resize(destination.size))
            steps.append(.move(destination.origin))
        }
        return steps
    }

    public static func containingDisplay(for frame: CGRect, in displays: [AXDisplayDescriptor]) -> AXDisplayDescriptor? {
        guard !displays.isEmpty, !frame.isEmpty, !frame.isNull, !frame.isInfinite,
              frame.midX.isFinite, frame.midY.isFinite else { return nil }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let centerMatches = displays.filter { $0.bounds.contains(center) }
        if centerMatches.count == 1 { return centerMatches.first }
        if centerMatches.count > 1 { return nil }

        let overlaps = displays.compactMap { display -> (AXDisplayDescriptor, CGFloat)? in
            let rect = display.bounds.intersection(frame)
            guard !rect.isEmpty else { return nil }
            return (display, rect.width * rect.height)
        }.sorted { $0.1 > $1.1 }
        guard let best = overlaps.first else { return nil }
        if overlaps.count >= 2 && abs(overlaps[0].1 - overlaps[1].1) <= max(16.0, overlaps[0].1 * 0.05) {
            return nil
        }
        return best.0
    }

    /// Resolves monitor-relative selectors (`primary`, `secondary`, `middle monitor`, `display N`)
    /// with zero automatic display fallback on ambiguous or unavailable targets.
    public static func resolveMonitor(
        _ selector: String,
        windowFrame: CGRect,
        in displays: [AXDisplayDescriptor],
        requiredSpaceID: UInt64? = nil
    ) -> AXDisplayDescriptor? {
        guard !displays.isEmpty else { return nil }
        let normalized = selector.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")

        let candidate: AXDisplayDescriptor?
        if normalized.isEmpty {
            candidate = containingDisplay(for: windowFrame, in: displays)
        } else {
            let words = normalized.split(separator: " ").map(String.init)
            if words.count == 2, words[0] == "display",
               let index = Int(words[1]), String(index) == words[1],
               index >= 1, index <= displays.count {
                candidate = displays[index - 1]
            } else {
                switch normalized {
                case "primary", "primary display", "primary monitor", "main", "main display", "main monitor":
                    let matches = displays.filter(\.isPrimary)
                    candidate = matches.count == 1 ? matches.first : nil
                case "secondary", "secondary display", "secondary monitor":
                    let matches = displays.filter { !$0.isPrimary }
                    candidate = matches.count == 1 ? matches.first : nil
                case "middle", "middle display", "middle monitor", "center display", "center monitor":
                    candidate = resolveMiddleDisplay(in: displays)
                default:
                    candidate = nil
                }
            }
        }
        guard let target = candidate, !target.workArea.isEmpty, !target.isFullScreenSpace else { return nil }
        if let requiredSpaceID, target.spaceID != requiredSpaceID { return nil }
        return target
    }

    private static func resolveMiddleDisplay(in displays: [AXDisplayDescriptor]) -> AXDisplayDescriptor? {
        guard displays.count >= 3, !displays.count.isMultiple(of: 2) else { return nil }
        let byX = displays.sorted { $0.bounds.midX < $1.bounds.midX }
        let byY = displays.sorted { $0.bounds.midY < $1.bounds.midY }
        let horizontal = isAxisOrdered(byX.map(\.bounds), horizontal: true)
        let vertical = isAxisOrdered(byY.map(\.bounds), horizontal: false)
        if horizontal && !vertical { return byX[byX.count / 2] }
        if vertical && !horizontal { return byY[byY.count / 2] }
        if horizontal && vertical && byX[byX.count / 2] == byY[byY.count / 2] {
            return byX[byX.count / 2]
        }
        return nil
    }

    private static func isAxisOrdered(_ rects: [CGRect], horizontal: Bool) -> Bool {
        guard rects.count >= 2 else { return true }
        for i in 0..<(rects.count - 1) {
            let a = rects[i], b = rects[i + 1]
            let delta = horizontal ? (b.midX - a.midX) : (b.midY - a.midY)
            if delta <= 10 { return false }
            let cross = horizontal ? (min(a.maxY, b.maxY) - max(a.minY, b.minY))
                                   : (min(a.maxX, b.maxX) - max(a.minX, b.minX))
            let axis = horizontal ? (min(a.maxX, b.maxX) - max(a.minX, b.minX))
                                  : (min(a.maxY, b.maxY) - max(a.minY, b.minY))
            let span = horizontal ? min(a.width, b.width) : min(a.height, b.height)
            if axis > span * 0.25 && cross <= 0 { return false }
        }
        return true
    }

    public static func targetFrame(position: String, in display: AXDisplayDescriptor, currentFrame: CGRect) -> CGRect? {
        let work = display.workArea
        guard !work.isEmpty, !display.isFullScreenSpace else { return nil }
        let normalized = position.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        switch normalized {
        case "left", "left half":
            return CGRect(x: work.minX, y: work.minY, width: work.width / 2, height: work.height)
        case "right", "right half":
            return CGRect(x: work.midX, y: work.minY, width: work.width / 2, height: work.height)
        case "top half":
            return CGRect(x: work.minX, y: work.minY, width: work.width, height: work.height / 2)
        case "bottom half":
            return CGRect(x: work.minX, y: work.midY, width: work.width, height: work.height / 2)
        case "center":
            let w = min(currentFrame.width, work.width)
            let h = min(currentFrame.height, work.height)
            return CGRect(x: work.midX - w / 2, y: work.midY - h / 2, width: w, height: h)
        case "maximize":
            return work
        default:
            return nil
        }
    }

    public static func verifyMovedFrame(
        requested: CGRect,
        actual: CGRect,
        original: CGRect,
        targetDisplay: AXDisplayDescriptor,
        displays: [AXDisplayDescriptor],
        tolerance: CGFloat = 2.0
    ) -> AXWindowPlacementOutcome {
        guard !actual.isEmpty, !actual.isNull, !actual.isInfinite,
              actual.minX.isFinite, actual.minY.isFinite, actual.width > 0, actual.height > 0 else {
            return .rejected(reason: "Invalid post-move window frame.")
        }
        guard !targetDisplay.isFullScreenSpace else {
            return .rejected(reason: "Target display is hosting a full-screen Space.")
        }
        guard let actualDisplay = containingDisplay(for: actual, in: displays),
              actualDisplay.id == targetDisplay.id, actualDisplay.bounds == targetDisplay.bounds else {
            return .rejected(reason: "Post-move window landed off the intended target display.")
        }
        let work = targetDisplay.workArea
        guard actual.minY >= work.minY - tolerance else {
            return .rejected(reason: "Post-move window overlaps menu bar or notch.")
        }
        guard actual.minX >= work.minX - tolerance,
              actual.maxX <= work.maxX + tolerance,
              actual.maxY <= work.maxY + tolerance else {
            return matches(actual, original, tolerance: tolerance)
                ? .rejected(reason: "Post-move window remained out of bounds.")
                : .partial(actual: actual, displayID: targetDisplay.id, reason: "Window moved onto target display but exceeded workArea.")
        }
        if matches(actual, requested, tolerance: tolerance) {
            return .verified(actual: actual, displayID: targetDisplay.id)
        }
        if !matches(actual, original, tolerance: tolerance) {
            return .partial(actual: actual, displayID: targetDisplay.id, reason: "Window moved within target display but constraints prevented exact size/origin.")
        }
        return .rejected(reason: "Window did not move from original frame.")
    }
}

/// A single foreground fixture binding. All AX calls after initialization run
/// under the same lock. Keep construction and use off the main thread.
public final class AXWindow: WindowDriver, @unchecked Sendable {
    private let lock = NSLock()
    private let process: NSRunningApplication
    private let app: AXUIElement
    private let window: AXUIElement
    private let token = UUID().uuidString
    private var observedWindowFrame: CGRect?

    public init(pid: Int32) throws {
        guard AXIsProcessTrusted() else { throw ScopeError.permission }
        guard let process = NSRunningApplication(processIdentifier: pid),
              process.bundleIdentifier == "dev.canopy.FieldNotes",
              process.isActive else { throw ScopeError.focus }
        self.process = process
        app = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(app, 0.4) == .success else { throw ScopeError.focus }
        window = try app.focusedWindow()
        try validateFocus()
    }

    private func validateFocus() throws {
        guard !process.isTerminated, process.isActive,
              process == NSRunningApplication(processIdentifier: process.processIdentifier),
              try window.value(kAXModalAttribute) as? Bool == false,
              try window.value(kAXMinimizedAttribute) as? Bool == false,
              try window.value("AXFullScreen") as? Bool != true,
              try window.value(kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
              CFEqual(try app.focusedWindow(), window),
              try app.value(kAXFrontmostAttribute) as? Bool == true else { throw ScopeError.focus }
    }

    public func currentWindowFrame() throws -> CGRect {
        try lock.withLock {
            try validateFocus()
            return try window.frame()
        }
    }

    public func observe() throws -> Snapshot {
        try lock.withLock {
            let result = try read()
            observedWindowFrame = result.windowFrame
            return result.snapshot
        }
    }

    public func press(_ target: Target, in snapshot: Snapshot, permit: DispatchPermit) throws {
        try lock.withLock {
            guard !permit.isCancelled else { throw CancellationError() }
            let current = try read()
            if let priorFrame = observedWindowFrame,
               !AXWindowGeometry.matches(priorFrame, current.windowFrame) {
                throw ScopeError.changed
            }
            guard current.snapshot == snapshot, snapshot.targets.contains(target),
                  ["note.atlas", "note.birch", "note.harbor"].contains(target.id),
                  target.id == "note." + target.title.lowercased(),
                  snapshot.targets.filter({ $0.title.lowercased() == target.title.lowercased() }).count == 1,
                  let control = current.buttons[target.id],
                  try control.value(kAXEnabledAttribute) as? Bool == true,
                  try control.frame() == target.frame else { throw ScopeError.changed }
            try validateFocus()
            try Task.checkCancellation()
            guard permit.consume() else { throw CancellationError() }
            guard AXUIElementPerformAction(control, kAXPressAction as CFString) == .success else {
                throw ScopeError.uncertain
            }
        }
    }

    public func moveAndVerify(
        to destination: CGRect,
        targetDisplay: AXDisplayDescriptor,
        displays: [AXDisplayDescriptor],
        permit: DispatchPermit,
        tolerance: CGFloat = 2.0
    ) throws -> AXWindowPlacementOutcome {
        try lock.withLock {
            guard !permit.isCancelled else { throw CancellationError() }
            try validateFocus()
            let original = try window.frame()
            guard targetDisplay.workArea.contains(destination) ||
                    AXWindowGeometry.matches(destination, targetDisplay.workArea, tolerance: tolerance) else {
                return .rejected(reason: "Requested frame lies outside target display safe workArea.")
            }
            let canMove = try window.isSettable(kAXPositionAttribute)
            let canResize = original.size == destination.size ? true : try window.isSettable(kAXSizeAttribute)
            guard canMove, canResize else {
                return .rejected(reason: "Window does not support moving or resizing.")
            }
            try Task.checkCancellation()
            guard permit.consume() else { throw CancellationError() }
            for step in AXWindowGeometry.transitionSteps(from: original, to: destination) {
                switch step {
                case .resize(let size):
                    try window.setSize(size)
                case .move(let origin):
                    try window.setPosition(origin)
                }
            }
            let actual = try window.frame()
            observedWindowFrame = actual
            return AXWindowGeometry.verifyMovedFrame(
                requested: destination,
                actual: actual,
                original: original,
                targetDisplay: targetDisplay,
                displays: displays,
                tolerance: tolerance
            )
        }
    }

    private func read() throws -> (snapshot: Snapshot, buttons: [String: AXUIElement], windowFrame: CGRect) {
        try validateFocus()
        let winFrame = try window.frame()
        var stack = [window]
        var remaining = 300
        var buttons = [String: AXUIElement]()
        var targets = [Target]()
        var selection = [String: String]()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while let element = stack.popLast() {
            try Task.checkCancellation()
            guard remaining > 0, ContinuousClock.now < deadline else { throw ScopeError.malformed }
            remaining -= 1
            let role = try element.value(kAXRoleAttribute) as? String
            guard role != kAXSheetRole else { throw ScopeError.focus }
            if role == kAXButtonRole || role == kAXStaticTextRole {
                guard let id = try element.value(kAXIdentifierAttribute) as? String else { continue }
                if role == kAXButtonRole && id.hasPrefix("note.") {
                    guard buttons[id] == nil,
                          let title = try element.value(kAXTitleAttribute) as? String,
                          try element.value(kAXEnabledAttribute) as? Bool == true else { throw ScopeError.malformed }
                    buttons[id] = element
                    targets.append(Target(id: id, title: title, frame: try element.frame()))
                } else if role == kAXStaticTextRole && (id == "selected.id" || id == "selected.title") {
                    guard selection[id] == nil,
                          let text = try element.value(kAXValueAttribute) as? String else { throw ScopeError.malformed }
                    selection[id] = text
                }
            } else if let children = try element.value(kAXChildrenAttribute) as? [AXUIElement] {
                guard children.count + stack.count <= remaining else { throw ScopeError.malformed }
                stack.append(contentsOf: children)
            }
        }
        guard let id = selection["selected.id"], let title = selection["selected.title"],
              !targets.isEmpty else { throw ScopeError.malformed }
        try validateFocus()
        return (Snapshot(window: token, targets: targets.sorted { $0.id < $1.id },
                         selectedID: id, selectedTitle: title), buttons, winFrame)
    }
}

private extension AXUIElement {
    func value(_ name: String) throws -> CFTypeRef? {
        var result: CFTypeRef?
        switch AXUIElementCopyAttributeValue(self, name as CFString, &result) {
        case .success: return result
        case .attributeUnsupported, .noValue: return nil
        case .apiDisabled: throw ScopeError.permission
        default: throw ScopeError.changed
        }
    }

    func focusedWindow() throws -> AXUIElement {
        guard let raw = try value(kAXFocusedWindowAttribute),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { throw ScopeError.focus }
        return raw as! AXUIElement
    }

    func isSettable(_ name: String) throws -> Bool {
        var settable = DarwinBoolean(false)
        switch AXUIElementIsAttributeSettable(self, name as CFString, &settable) {
        case .success: return settable.boolValue
        case .attributeUnsupported, .noValue: return false
        case .apiDisabled: throw ScopeError.permission
        default: throw ScopeError.changed
        }
    }

    func setPosition(_ point: CGPoint) throws {
        var pt = point
        guard let val = AXValueCreate(.cgPoint, &pt),
              AXUIElementSetAttributeValue(self, kAXPositionAttribute as CFString, val) == .success else {
            throw ScopeError.uncertain
        }
    }

    func setSize(_ size: CGSize) throws {
        var sz = size
        guard let val = AXValueCreate(.cgSize, &sz),
              AXUIElementSetAttributeValue(self, kAXSizeAttribute as CFString, val) == .success else {
            throw ScopeError.uncertain
        }
    }

    func frame() throws -> CGRect {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let p = try value(kAXPositionAttribute), let s = try value(kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID(),
              AXValueGetValue(p as! AXValue, .cgPoint, &origin),
              AXValueGetValue(s as! AXValue, .cgSize, &size),
              origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { throw ScopeError.malformed }
        return CGRect(origin: origin, size: size)
    }
}
