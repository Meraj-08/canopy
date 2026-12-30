import AppKit

public enum AgentCursorState: String, CaseIterable, Codable, Sendable, Equatable {
    case hidden
    case moving
    case click
    case drag
    case scroll
    case type

    public var isActive: Bool { self != .hidden }

    public var badgeText: String? {
        switch self {
        case .hidden, .moving: nil
        case .click: "Click"
        case .drag: "Drag"
        case .scroll: "Scroll"
        case .type: "Type"
        }
    }

    public var symbolName: String {
        switch self {
        case .hidden: "cursorarrow"
        case .moving: "cursorarrow"
        case .click: "cursorarrow.click"
        case .drag: "hand.draw"
        case .scroll: "arrow.up.arrow.down"
        case .type: "character.cursor.ibeam"
        }
    }
}

/// Pure deterministic state machine for the Drive agent cursor overlay.
/// Enforces Guide-mode non-acting, visibility preferences, and instant dismissal
/// on Stop, double-Esc, or user mouse/keyboard takeover.
public struct AgentCursorLifecycle: Equatable, Sendable {
    public enum DismissReason: String, Equatable, Sendable {
        case stopped
        case doubleEscape
        case takeover
        case disabled
        case screenChanged
        case invalidTarget
        case guideMode
        case hidden
    }

    public private(set) var isEnabled: Bool
    public private(set) var state: AgentCursorState = .hidden
    public private(set) var placement: CursorPlacement?
    public private(set) var label: String?
    public private(set) var generation: UInt64 = 0
    public private(set) var lastDismissReason: DismissReason?

    public var isVisible: Bool {
        isEnabled && state.isActive && placement != nil
    }

    public init(isEnabled: Bool = true) {
        self.isEnabled = isEnabled
    }

    public mutating func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if !enabled {
            dismiss(.disabled)
        }
    }

    @discardableResult
    public mutating func show(
        axFrame: CGRect,
        screens: [CGRect],
        action: AgentCursorState = .click,
        modeIsDrive: Bool = true,
        label: String
    ) -> Bool {
        guard isEnabled else {
            dismiss(.disabled)
            return false
        }
        guard modeIsDrive else {
            dismiss(.guideMode)
            return false
        }
        guard action.isActive else {
            dismiss(.hidden)
            return false
        }
        guard let resolved = CursorPlacement.resolve(axFrame: axFrame, screens: screens) else {
            dismiss(.invalidTarget)
            return false
        }
        placement = resolved
        state = action
        self.label = label
        lastDismissReason = nil
        generation &+= 1
        return true
    }

    @discardableResult
    public mutating func show(
        axPoint: CGPoint,
        screens: [CGRect],
        action: AgentCursorState = .click,
        modeIsDrive: Bool = true,
        label: String
    ) -> Bool {
        guard axPoint.x.isFinite, axPoint.y.isFinite else {
            dismiss(.invalidTarget)
            return false
        }
        let target = CGRect(x: axPoint.x - 1, y: axPoint.y - 1, width: 2, height: 2)
        return show(axFrame: target, screens: screens, action: action, modeIsDrive: modeIsDrive, label: label)
    }

    public mutating func dismiss(_ reason: DismissReason) {
        state = .hidden
        placement = nil
        label = nil
        lastDismissReason = reason
        generation &+= 1
    }
}

public struct CursorPlacement: Equatable, Sendable {
    public let frame: CGRect
    public let tip: CGPoint

    public init(frame: CGRect, tip: CGPoint) {
        self.frame = frame
        self.tip = tip
    }

    func interpolated(to destination: Self, progress: CGFloat) -> Self {
        if progress == 0 { return self }
        if progress == 1 { return destination }

        func mixCoordinate(_ start: CGFloat, _ end: CGFloat) -> CGFloat {
            let delta = end - start
            if delta.isFinite { return start + progress * delta }
            // Opposite finite endpoints can overflow when subtracted.
            return (1 - progress) * start + progress * end
        }

        func mix(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
            CGPoint(x: mixCoordinate(a.x, b.x), y: mixCoordinate(a.y, b.y))
        }
        return Self(
            frame: CGRect(origin: mix(frame.origin, destination.frame.origin), size: destination.frame.size),
            tip: mix(tip, destination.tip))
    }

    // Both systems use logical points. Only the primary screen defines the Y flip.
    public static func resolve(axFrame: CGRect, screens: [CGRect]) -> Self? {
        guard let primary = screens.first, !axFrame.isInfinite, axFrame.size.width > 0, axFrame.size.height > 0,
              axFrame.midX.isFinite, axFrame.midY.isFinite else { return nil }
        let target = CGRect(x: axFrame.minX, y: primary.maxY - axFrame.maxY,
                            width: axFrame.width, height: axFrame.height)
        let visible = screens.map { $0.intersection(target) }.filter { !$0.isEmpty }
        guard let region = visible.max(by: { $0.width * $0.height < $1.width * $1.height }),
              let screen = screens.first(where: { $0.contains(region) }) else { return nil }
        let center = CGPoint(x: region.midX, y: region.midY)
        let size = CGSize(width: 100, height: 100)
        guard screen.width >= size.width, screen.height >= size.height else { return nil }
        let frame = CGRect(
            x: min(max(center.x - size.width / 2, screen.minX), screen.maxX - size.width),
            y: min(max(center.y - size.height / 2, screen.minY), screen.maxY - size.height),
            width: size.width, height: size.height)
        return Self(frame: frame, tip: CGPoint(x: center.x - frame.minX, y: center.y - frame.minY))
    }

    public static func resolve(axPoint: CGPoint, screens: [CGRect]) -> Self? {
        guard axPoint.x.isFinite, axPoint.y.isFinite else { return nil }
        return resolve(axFrame: CGRect(x: axPoint.x - 1, y: axPoint.y - 1, width: 2, height: 2), screens: screens)
    }
}

struct CursorRetreat {
    let start: CursorPlacement
    let end: CursorPlacement

    init?(start: CursorPlacement, cloud: CGPoint, screens: [CGRect]) {
        guard let primary = screens.first, cloud.x.isFinite, cloud.y.isFinite,
              let screen = screens.first(where: { $0.contains(start.frame) && $0.contains(cloud) }),
              let end = CursorPlacement.resolve(axPoint: .init(x: cloud.x, y: primary.maxY - cloud.y),
                                                screens: screens), screen.contains(end.frame) else { return nil }
        self.start = start
        self.end = end
    }
}

@MainActor
private final class ClickThroughCursorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class PointerView: NSView {
    var tip = CGPoint.zero
    var arrival: CGFloat = 1
    var cursorState: AgentCursorState = .click

    private func accentGradient(for state: AgentCursorState) -> NSGradient? {
        switch state {
        case .drag:
            return NSGradient(colors: [
                NSColor(srgbRed: 0.98, green: 0.65, blue: 0.12, alpha: 1),
                NSColor(srgbRed: 0.90, green: 0.45, blue: 0.04, alpha: 1),
                NSColor(srgbRed: 0.62, green: 0.25, blue: 0.02, alpha: 1)
            ])
        case .scroll:
            return NSGradient(colors: [
                NSColor(srgbRed: 0.08, green: 0.78, blue: 0.72, alpha: 1),
                NSColor(srgbRed: 0.02, green: 0.56, blue: 0.56, alpha: 1),
                NSColor(srgbRed: 0.01, green: 0.34, blue: 0.38, alpha: 1)
            ])
        case .type:
            return NSGradient(colors: [
                NSColor(srgbRed: 0.55, green: 0.42, blue: 0.98, alpha: 1),
                NSColor(srgbRed: 0.38, green: 0.24, blue: 0.88, alpha: 1),
                NSColor(srgbRed: 0.22, green: 0.11, blue: 0.62, alpha: 1)
            ])
        default:
            return NSGradient(colors: [
                NSColor(srgbRed: 0.06, green: 0.56, blue: 0.97, alpha: 1),
                NSColor(srgbRed: 0.01, green: 0.38, blue: 0.89, alpha: 1),
                NSColor(srgbRed: 0.01, green: 0.19, blue: 0.58, alpha: 1)
            ])
        }
    }

    private func badgeColor(for state: AgentCursorState) -> NSColor {
        switch state {
        case .drag: NSColor(srgbRed: 0.85, green: 0.42, blue: 0.04, alpha: 0.92)
        case .scroll: NSColor(srgbRed: 0.02, green: 0.52, blue: 0.52, alpha: 0.92)
        case .type: NSColor(srgbRed: 0.34, green: 0.20, blue: 0.82, alpha: 0.92)
        default: NSColor(srgbRed: 0.02, green: 0.38, blue: 0.86, alpha: 0.92)
        }
    }

    private func glow(_ color: NSColor, at center: CGPoint, radius: CGFloat) {
        let fade = NSGradient(colors: [
            color.withAlphaComponent(0.48), color.withAlphaComponent(0.20),
            color.withAlphaComponent(0)
        ])
        fade?.draw(fromCenter: center, radius: 0, toCenter: center, radius: radius, options: [])
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, cursorState.isActive else { return }
        context.clear(dirtyRect)

        // State-specific ring / ripple centered at the exact action tip.
        if cursorState == .click || cursorState == .drag {
            context.saveGState()
            let rippleRadius: CGFloat = cursorState == .click ? 8 + arrival * 14 : 11
            let rippleAlpha: CGFloat = cursorState == .click ? max(0.15, (1 - arrival) * 0.85) : 0.72
            let ringColor = badgeColor(for: cursorState).withAlphaComponent(rippleAlpha)
            let ring = NSBezierPath(ovalIn: CGRect(
                x: tip.x - rippleRadius, y: tip.y - rippleRadius,
                width: rippleRadius * 2, height: rippleRadius * 2
            ))
            ring.lineWidth = cursorState == .drag ? 2.5 : 2.0
            ringColor.setStroke()
            ring.stroke()
            context.restoreGState()
        }

        context.saveGState()
        let flipX: CGFloat = tip.x > bounds.width - 48 ? -1 : 1
        let flipY: CGFloat = tip.y < 48 ? 1 : -1
        context.translateBy(x: tip.x, y: tip.y)
        context.scaleBy(x: flipX, y: flipY)
        let scale = 1 - 0.20 * pow(1 - arrival, 3) + 0.06 * sin(arrival * .pi * 2) * (1 - arrival)
        context.scaleBy(x: scale, y: scale)

        let primaryGlow = badgeColor(for: cursorState)
        glow(primaryGlow, at: CGPoint(x: 10, y: 18), radius: 21)
        glow(primaryGlow.withAlphaComponent(0.75), at: CGPoint(x: 14, y: 6), radius: 22)

        if cursorState == .type {
            // Compact I-beam caret for text input states.
            let strokeColor = NSColor.white
            let caret = NSBezierPath()
            caret.move(to: CGPoint(x: 0, y: 0))
            caret.line(to: CGPoint(x: 0, y: 22))
            caret.move(to: CGPoint(x: -5, y: 0))
            caret.line(to: CGPoint(x: 5, y: 0))
            caret.move(to: CGPoint(x: -5, y: 22))
            caret.line(to: CGPoint(x: 5, y: 22))
            caret.lineWidth = 4.5
            caret.lineCapStyle = .round
            primaryGlow.setStroke()
            caret.stroke()
            caret.lineWidth = 2.0
            strokeColor.setStroke()
            caret.stroke()
        } else {
            // Reference silhouette in a 102 × 106 design grid. Anchor the upper-left
            // tangent to the target, keeping the large rounded nose around the hit point.
            context.scaleBy(x: 0.27, y: 0.2335)
            context.translateBy(x: -6, y: -6)
            let path = NSBezierPath()
            path.move(to: CGPoint(x: 1, y: 29))
            path.curve(to: CGPoint(x: 30, y: 1), controlPoint1: CGPoint(x: -5, y: 10),
                       controlPoint2: CGPoint(x: 10, y: -5))
            path.line(to: CGPoint(x: 86, y: 21))
            path.curve(to: CGPoint(x: 87, y: 62), controlPoint1: CGPoint(x: 107, y: 28),
                       controlPoint2: CGPoint(x: 108, y: 56))
            path.line(to: CGPoint(x: 72, y: 66))
            path.curve(to: CGPoint(x: 63, y: 76), controlPoint1: CGPoint(x: 66, y: 67),
                       controlPoint2: CGPoint(x: 64, y: 70))
            path.line(to: CGPoint(x: 60, y: 91))
            path.curve(to: CGPoint(x: 21, y: 92), controlPoint1: CGPoint(x: 56, y: 111),
                       controlPoint2: CGPoint(x: 27, y: 111))
            path.close()
            accentGradient(for: cursorState)?.draw(in: path, angle: 105)
        }
        context.restoreGState()

        if let text = cursorState.badgeText {
            drawBadge(text: text, color: badgeColor(for: cursorState), flipX: flipX, flipY: flipY)
        }
    }

    private func drawBadge(text: String, color: NSColor, flipX: CGFloat, flipY: CGFloat) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let labelSize = (text as NSString).size(withAttributes: attrs)
        let padX: CGFloat = 5
        let padY: CGFloat = 2
        let pillSize = CGSize(width: labelSize.width + padX * 2, height: labelSize.height + padY * 2)
        let offsetX: CGFloat = flipX > 0 ? 12 : -(pillSize.width + 8)
        let offsetY: CGFloat = flipY < 0 ? -(pillSize.height + 10) : 14
        let origin = CGPoint(
            x: min(max(tip.x + offsetX, 2), bounds.width - pillSize.width - 2),
            y: min(max(tip.y + offsetY, 2), bounds.height - pillSize.height - 2)
        )
        let pillRect = CGRect(origin: origin, size: pillSize)
        let pill = NSBezierPath(roundedRect: pillRect, xRadius: pillSize.height / 2, yRadius: pillSize.height / 2)
        color.setFill()
        pill.fill()
        NSColor.white.withAlphaComponent(0.32).setStroke()
        pill.lineWidth = 0.75
        pill.stroke()
        (text as NSString).draw(at: CGPoint(x: origin.x + padX, y: origin.y + padY), withAttributes: attrs)
    }
}

@MainActor
public final class CursorOverlay {
    private let panel: ClickThroughCursorPanel
    private let pointer = PointerView()
    private var motion: Task<Void, Never>?
    public private(set) var lifecycle = AgentCursorLifecycle()
    // Logical visibility ends synchronously. A retreating panel owns no action.
    public var isVisible: Bool { lifecycle.isVisible && presented }
    package var displays: () -> [CGRect] = { NSScreen.screens.map(\.frame) }
    package var reduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    package var renderOffscreen: ((CursorPlacement?, CGFloat) -> Void)?
    private var placement: CursorPlacement?
    private var presented: Bool { renderOffscreen == nil ? panel.isVisible : placement != nil }
    package private(set) var isWithdrawing = false
    package var cloudCenter: (() -> CGPoint?)?
    package var withdrawalTarget: (() -> (@MainActor () -> Bool)?)?
    package var passiveWindowID: UInt32? {
        guard isVisible, currentState == .moving, panel.isVisible, isClickThroughAndNonActivating, panel.windowNumber > 0 else { return nil }
        return UInt32(exactly: panel.windowNumber)
    }
    public var currentState: AgentCursorState { lifecycle.state }
    public var motionEnabled = true
    public var stepDurationMs: UInt64 = 12
    public var arrivalDurationSeconds: Double = 0.38

    public var isClickThroughAndNonActivating: Bool {
        panel.ignoresMouseEvents
            && panel.styleMask.contains(.nonactivatingPanel)
            && !panel.canBecomeKey
            && !panel.canBecomeMain
            && !panel.hidesOnDeactivate
    }

    public init() {
        panel = ClickThroughCursorPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.animationBehavior = .none
        panel.contentView = pointer
        panel.setAccessibilityElement(false)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    public func setCursorVisible(_ visible: Bool) {
        lifecycle.setEnabled(visible)
        if !visible {
            cancelAndOrderOut()
        }
    }

    public func show(axFrame: CGRect, label: String) {
        show(axFrame: axFrame, action: .click, modeIsDrive: true, label: label)
    }

    public func show(axPoint: CGPoint, action: AgentCursorState, modeIsDrive: Bool, label: String) {
        guard axPoint.x.isFinite, axPoint.y.isFinite else {
            dismiss(.invalidTarget)
            return
        }
        show(axFrame: CGRect(x: axPoint.x - 1, y: axPoint.y - 1, width: 2, height: 2),
             action: action, modeIsDrive: modeIsDrive, label: label)
    }

    public func show(axFrame: CGRect, action: AgentCursorState, modeIsDrive: Bool, label: String) {
        if isWithdrawing { cancelAndOrderOut() }
        motion?.cancel()
        let screens = displays()
        guard lifecycle.show(axFrame: axFrame, screens: screens, action: action, modeIsDrive: modeIsDrive, label: label),
              let placement = lifecycle.placement else {
            cancelAndOrderOut()
            return
        }
        let previous = self.placement?.frame ?? panel.frame
        let canMove = motionEnabled && !reduceMotion()
        let animate = presented && canMove
            && screens.contains { $0.contains(previous) && $0.contains(placement.frame) }
        let oldTip = pointer.tip
        let activeGeneration = lifecycle.generation
        pointer.cursorState = action
        pointer.setAccessibilityLabel(label)
        pointer.arrival = 1
        guard animate else {
            present(placement)
            if renderOffscreen == nil { panel.orderFrontRegardless() }
            if canMove { startArrival(generation: activeGeneration) }
            return
        }
        let start = CursorPlacement(frame: previous, tip: oldTip)
        let stepMs = max(4, stepDurationMs)
        motion = Task { [weak self] in
            for step in 1...10 {
                guard !Task.isCancelled, let self, self.lifecycle.generation == activeGeneration else { return }
                let t = CGFloat(step) / 10
                let progress = t * t * (3 - 2 * t)
                self.present(start.interpolated(to: placement, progress: progress))
                try? await Task.sleep(for: .milliseconds(stepMs))
            }
            guard !Task.isCancelled, let self, self.lifecycle.generation == activeGeneration else { return }
            self.startArrival(generation: activeGeneration)
        }
    }

    /// Follow only native points already posted by the drawing driver.
    package func followStroke(at point: CGPoint) {
        guard lifecycle.show(axPoint: point, screens: displays(),
                             action: .moving, label: "Drawing"), let placement = lifecycle.placement else {
            cancelAndOrderOut()
            return
        }
        motion?.cancel()
        motion = nil
        isWithdrawing = false
        panel.alphaValue = 1
        pointer.cursorState = .moving
        pointer.arrival = 1
        pointer.setAccessibilityLabel("Drawing")
        present(placement)
        if renderOffscreen == nil && !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func startArrival(generation activeGeneration: UInt64) {
        let duration = max(0.05, arrivalDurationSeconds)
        pointer.arrival = 0
        pointer.needsDisplay = true
        motion = Task { [weak self] in
            let start = ContinuousClock.now
            while !Task.isCancelled, let self, self.lifecycle.generation == activeGeneration {
                let time = start.duration(to: .now).components
                let elapsed = Double(time.seconds) + Double(time.attoseconds) / 1e18
                pointer.arrival = min(1, elapsed / duration)
                pointer.needsDisplay = true
                if pointer.arrival >= 1 { return }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private func present(_ placement: CursorPlacement) {
        pointer.tip = placement.tip
        pointer.needsDisplay = true
        self.placement = placement
        if let renderOffscreen { renderOffscreen(placement, panel.alphaValue) }
        else { panel.setFrame(placement.frame, display: true) }
    }

    private func cancelAndOrderOut() {
        motion?.cancel()
        motion = nil
        pointer.cursorState = .hidden
        placement = nil
        if let renderOffscreen { renderOffscreen(nil, 0) }
        else { panel.orderOut(nil) }
        panel.alphaValue = 1
        isWithdrawing = false
        pointer.setAccessibilityLabel(nil)
    }

    @objc private func screenChanged(_ note: Notification) { dismiss(.screenChanged) }

    public func dismiss(_ reason: AgentCursorLifecycle.DismissReason) {
        let retreat = reason == .takeover && isVisible
        lifecycle.dismiss(reason)
        guard retreat, motionEnabled, !reduceMotion(), let placement,
              let stillOnTarget = withdrawalTarget?(), stillOnTarget(), let cloud = cloudCenter?(),
              let path = CursorRetreat(start: placement,
                                       cloud: cloud, screens: displays()) else {
            cancelAndOrderOut()
            return
        }
        motion?.cancel()
        isWithdrawing = true
        pointer.cursorState = .moving
        pointer.setAccessibilityLabel(nil)
        let generation = lifecycle.generation
        let start = ContinuousClock.now
        motion = Task { [weak self] in
            while !Task.isCancelled, let self, self.lifecycle.generation == generation {
                guard self.motionEnabled, self.presented, !self.reduceMotion(),
                      self.cloudCenter?() == cloud, stillOnTarget() else {
                    self.cancelAndOrderOut()
                    return
                }
                // A foreground lookup can take longer than the remaining fade.
                let elapsed = start.duration(to: .now).components
                let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                guard seconds < 0.16 else {
                    self.cancelAndOrderOut()
                    return
                }
                let t = CGFloat(seconds / 0.16)
                self.panel.alphaValue = 1 - t
                self.present(path.start.interpolated(to: path.end, progress: t * (2 - t)))
                try? await Task.sleep(for: .milliseconds(12))
            }
        }
    }

    public func hide() {
        dismiss(.hidden)
    }
}
