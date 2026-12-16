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
        let size = CGSize(width: 192, height: 92)
        guard screen.width >= size.width, screen.height >= size.height else { return nil }
        let frame = CGRect(
            x: min(max(center.x - 20, screen.minX), screen.maxX - size.width),
            y: min(max(center.y - 72, screen.minY), screen.maxY - size.height),
            width: size.width, height: size.height)
        return Self(frame: frame, tip: CGPoint(x: center.x - frame.minX, y: center.y - frame.minY))
    }
}

@MainActor
private final class PointerView: NSView {
    var tip = CGPoint.zero
    var caption = ""

    override func draw(_ dirtyRect: NSRect) {
        let dx: CGFloat = tip.x > bounds.midX ? -1 : 1
        let dy: CGFloat = tip.y > bounds.midY ? -1 : 1
        let pointer = NSBezierPath()
        pointer.move(to: tip)
        for (x, y) in [(19, 13), (10, 14), (6, 22)] {
            pointer.line(to: CGPoint(x: tip.x + dx * CGFloat(x), y: tip.y + dy * CGFloat(y)))
        }
        pointer.close()
        pointer.lineJoinStyle = .round
        pointer.lineWidth = 3
        NSColor.white.setStroke()
        pointer.stroke()
        NSColor.systemIndigo.setFill()
        pointer.fill()

        let label = CGRect(x: min(max(tip.x - 10, 2), bounds.width - 158),
                           y: dy < 0 ? tip.y - 46 : tip.y + 24, width: 156, height: 22)
        NSColor.black.withAlphaComponent(0.88).setFill()
        NSBezierPath(roundedRect: label, xRadius: 9, yRadius: 9).fill()
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        (caption as NSString).draw(in: label.insetBy(dx: 8, dy: 3),
            withAttributes: [.foregroundColor: NSColor.white,
                             .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                             .paragraphStyle: style])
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
        let animate = panel.isVisible && motionEnabled && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && NSScreen.screens.contains { $0.frame.contains(previous) && $0.frame.contains(placement.frame) }
        let oldTip = pointer.tip
        pointer.caption = label
        guard animate else {
            present(placement)
            panel.orderFrontRegardless()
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
        pointer.caption = ""
    }
}
