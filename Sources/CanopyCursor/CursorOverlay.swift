import AppKit

struct CursorPlacement: Equatable {
    let frame: CGRect
    let tip: CGPoint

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
    static func resolve(axFrame: CGRect, screens: [CGRect]) -> Self? {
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
}

@MainActor
private final class PointerView: NSView {
    var tip = CGPoint.zero
    var arrival: CGFloat = 1
    private let gradient = NSGradient(colors: [
        NSColor(srgbRed: 0.06, green: 0.56, blue: 0.97, alpha: 1),
        NSColor(srgbRed: 0.01, green: 0.38, blue: 0.89, alpha: 1),
        NSColor(srgbRed: 0.01, green: 0.19, blue: 0.58, alpha: 1)
    ])

    private func glow(_ color: NSColor, at center: CGPoint, radius: CGFloat) {
        let fade = NSGradient(colors: [
            color.withAlphaComponent(0.48), color.withAlphaComponent(0.20),
            color.withAlphaComponent(0)
        ])
        fade?.draw(fromCenter: center, radius: 0, toCenter: center, radius: radius, options: [])
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.clear(dirtyRect)
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: tip.x, y: tip.y)
        context.scaleBy(x: tip.x > bounds.width - 48 ? -1 : 1, y: tip.y < 48 ? 1 : -1)
        let scale = 1 - 0.20 * pow(1 - arrival, 3) + 0.06 * sin(arrival * .pi * 2) * (1 - arrival)
        context.scaleBy(x: scale, y: scale)
        glow(NSColor(srgbRed: 0.07, green: 0.47, blue: 1, alpha: 1),
             at: CGPoint(x: 10, y: 18), radius: 21)
        glow(NSColor(srgbRed: 0.32, green: 0.63, blue: 1, alpha: 1),
             at: CGPoint(x: 14, y: 6), radius: 22)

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
        gradient?.draw(in: path, angle: 105)
    }
}

@MainActor
public final class CursorOverlay {
    private let panel: NSPanel
    private let pointer = PointerView()
    private var motion: Task<Void, Never>?
    public var isVisible: Bool { panel.isVisible }
    public var motionEnabled = true

    public init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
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
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    public func show(axFrame: CGRect, label: String) {
        motion?.cancel()
        guard let placement = CursorPlacement.resolve(axFrame: axFrame, screens: NSScreen.screens.map(\.frame))
        else { hide(); return }
        let previous = panel.frame
        let canMove = motionEnabled && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let animate = panel.isVisible && canMove
            && NSScreen.screens.contains { $0.frame.contains(previous) && $0.frame.contains(placement.frame) }
        let oldTip = pointer.tip
        pointer.setAccessibilityLabel(label)
        pointer.arrival = 1
        guard animate else {
            present(placement)
            panel.orderFrontRegardless()
            if canMove { startArrival() }
            return
        }
        let start = CursorPlacement(frame: previous, tip: oldTip)
        motion = Task { [weak self] in
            for step in 1...10 {
                guard !Task.isCancelled else { return }
                let t = CGFloat(step) / 10
                let progress = t * t * (3 - 2 * t)
                self?.present(start.interpolated(to: placement, progress: progress))
                try? await Task.sleep(for: .milliseconds(12))
            }
            guard !Task.isCancelled else { return }
            self?.startArrival()
        }
    }

    private func startArrival() {
        pointer.arrival = 0
        pointer.needsDisplay = true
        motion = Task { [weak self] in
            let start = ContinuousClock.now
            while !Task.isCancelled, let self {
                let time = start.duration(to: .now).components
                let elapsed = Double(time.seconds) + Double(time.attoseconds) / 1e18
                pointer.arrival = min(1, elapsed / 0.38)
                pointer.needsDisplay = true
                if pointer.arrival >= 1 { return }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private func present(_ placement: CursorPlacement) {
        pointer.tip = placement.tip
        pointer.needsDisplay = true
        panel.setFrame(placement.frame, display: true)
    }

    @objc private func screenChanged(_ note: Notification) { hide() }

    public func hide() {
        motion?.cancel()
        motion = nil
        panel.orderOut(nil)
        pointer.setAccessibilityLabel(nil)
    }
}
