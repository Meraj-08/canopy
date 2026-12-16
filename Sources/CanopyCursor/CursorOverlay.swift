import AppKit

struct CursorPlacement: Equatable {
    let frame: CGRect
    let tip: CGPoint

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
    private let blue = NSColor(srgbRed: 0.07, green: 0.42, blue: 1, alpha: 1)
    private let gradient = NSGradient(colors: [
        NSColor(srgbRed: 0.27, green: 0.86, blue: 1, alpha: 1),
        NSColor(srgbRed: 0.03, green: 0.45, blue: 1, alpha: 1),
        NSColor(srgbRed: 0.32, green: 0.22, blue: 0.96, alpha: 1)
    ])

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.clear(dirtyRect)
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: tip.x, y: tip.y)
        // Reflect only when the arrow would otherwise leave the display.
        context.scaleBy(x: tip.x > bounds.width - 40 ? -1 : 1, y: tip.y < 40 ? 1 : -1)
        if arrival < 1 {
            let radius = 5 + 18 * (1 - pow(1 - arrival, 2))
            let ring = NSBezierPath(ovalIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2))
            blue.withAlphaComponent(0.55 * (1 - arrival)).setStroke()
            ring.lineWidth = 2 - arrival
            ring.stroke()
        }
        let scale = 1 - 0.20 * pow(1 - arrival, 3) + 0.06 * sin(arrival * .pi * 2) * (1 - arrival)
        context.scaleBy(x: scale, y: scale)

        // Rounded arrowhead. The concave shoulder and tip stay on the same diagonal.
        let path = NSBezierPath()
        path.move(to: CGPoint(x: 0.3, y: 2.6))
        path.curve(to: CGPoint(x: 2.6, y: 0.3), controlPoint1: CGPoint(x: -0.3, y: 0.6),
                   controlPoint2: CGPoint(x: 0.6, y: -0.3))
        path.line(to: CGPoint(x: 24, y: 8.7))
        path.curve(to: CGPoint(x: 24, y: 12.5), controlPoint1: CGPoint(x: 26.1, y: 9.5),
                   controlPoint2: CGPoint(x: 26.1, y: 11.7))
        path.line(to: CGPoint(x: 16, y: 15.1))
        path.curve(to: CGPoint(x: 14.5, y: 16.6), controlPoint1: CGPoint(x: 15.1, y: 15.4),
                   controlPoint2: CGPoint(x: 14.8, y: 15.8))
        path.line(to: CGPoint(x: 12, y: 24))
        path.curve(to: CGPoint(x: 8.4, y: 24), controlPoint1: CGPoint(x: 11.3, y: 26.2),
                   controlPoint2: CGPoint(x: 9.2, y: 26.2))
        path.close()
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -1), blur: 5,
                          color: NSColor.black.withAlphaComponent(0.44).cgColor)
        NSColor.white.set()
        path.lineWidth = 3.4
        path.lineJoinStyle = .round
        path.stroke()
        path.fill()
        context.restoreGState()
        blue.setFill()
        path.fill()
        gradient?.draw(in: path, angle: 50)
    }
}

@MainActor
public final class CursorOverlay {
    private let panel: NSPanel
    private let pointer = PointerView()
    private var motion: Task<Void, Never>?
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
        motion = Task { [weak self] in
            for step in 1...10 {
                guard !Task.isCancelled else { return }
                let t = CGFloat(step) / 10
                let progress = t * t * (3 - 2 * t)
                func mix(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
                    CGPoint(x: a.x + progress * (b.x - a.x), y: a.y + progress * (b.y - a.y))
                }
                self?.present(CursorPlacement(
                    frame: CGRect(origin: mix(previous.origin, placement.frame.origin), size: placement.frame.size),
                    tip: mix(oldTip, placement.tip)))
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
