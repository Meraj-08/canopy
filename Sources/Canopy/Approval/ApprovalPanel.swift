import AppKit
import CanopyBrainClient
import SwiftUI

/// Shows one question next to the control it is about. The window can't take
/// the keyboard, so the app keeps its focus and Return never arrives here.
@MainActor
final class ApprovalPanel {
    private var panel: NSPanel?
    private var session: ApprovalSession?
    #if DEBUG
    var syntheticHost: ((ApprovalSession) -> Int)?
    #endif
    // Pointer settling must finish within the same budget, even after close.
    private(set) var deadline: ContinuousClock.Instant?

    /// For the takeover check, so a click on the card is not taken for one elsewhere.
    var windowNumber: Int? { panel?.windowNumber }

    /// - Parameters:
    ///   - mark: the outlined control, in screen points from the top left of the main screen.
    ///   - deadline: may be sooner than the card's own limit, never later.
    ///   - reply: called exactly once. Only `.allowed` allows the step.
    func present(_ card: ApprovalCard, near mark: CGRect? = nil, deadline: ContinuousClock.Instant? = nil,
                 motion: MotionPlacement? = nil, editCurrent: (() -> Bool)? = nil, beforeShowing: @MainActor (Int) -> Bool,
                 reply: @escaping @MainActor (ApprovalAnswer) -> Void) {
        withdraw()
        self.deadline = nil
        let session = ApprovalSession(card, deadline: deadline, editCurrent: editCurrent) { [weak self] answer in
            self?.close()
            reply(answer)
        }
        #if DEBUG
        if let syntheticHost {
            self.session = session
            guard beforeShowing(syntheticHost(session)) else { return session.withdraw() }
            session.start()
            if self.session === session { self.deadline = session.deadline }
            return
        }
        #endif
        let screens = NSScreen.screens
        let height = screens.first?.frame.height ?? 0
        let area = motion.flatMap { placement in
            screens.map { Self.flipped($0.visibleFrame, mainHeight: height) }.first { $0.contains(placement.goal) }
        }
        let host = FirstClickHost(rootView: Self.view(session: session, motion: motion, area: area))
        let size = host.fittingSize
        host.sizingOptions = []
        let panel = Self.makePanel(size: size)
        panel.contentView = host
        if let motion {
            guard let area, let button = Self.approvalButton(in: host),
                  let origin = motion.origin(size: size, button: button, visible: area) else {
                panel.contentView = nil
                session.withdraw()
                return
            }
            panel.setFrameOrigin(Self.flipped(CGRect(origin: origin, size: size), mainHeight: height).origin)
            panel.isMovableByWindowBackground = false
        } else if let main = screens.first {
            let target = mark.map { Self.flipped($0, mainHeight: main.frame.height) }
            let screen = target.flatMap { target in
                screens.first { $0.frame.contains(CGPoint(x: target.midX, y: target.midY)) }
            } ?? NSScreen.main ?? main
            panel.setFrameOrigin(Self.origin(for: size, beside: target, in: screen.visibleFrame))
        }
        self.panel = panel
        self.session = session
        guard panel.windowNumber > 0, beforeShowing(panel.windowNumber) else {
            session.withdraw()
            return
        }
        panel.orderFrontRegardless()
        guard panel.isVisible, self.session === session else {
            session.withdraw()
            return
        }
        session.start()
        guard self.session === session else { return }
        self.deadline = session.deadline
        let words = ([card.title, card.place].compactMap { $0 } + card.warnings).joined(separator: ". ")
        NSAccessibility.post(element: panel, notification: .announcementRequested,
                             userInfo: [.announcement: words, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    /// Shows the same question again without more time.
    func reveal() { panel?.orderFrontRegardless() }

    /// Takes the question back. The caller still gets its one answer.
    func withdraw() { session?.withdraw() }

    private func close() {
        session = nil
        panel?.orderOut(nil)
        panel = nil
    }

    static func view(session: ApprovalSession, motion: MotionPlacement?, area: CGRect?) -> ApprovalCardView {
        guard let motion, let area else { return ApprovalCardView(session: session) }
        return ApprovalCardView(session: session, actionsAbove: motion.goal.y < area.midY,
                                allowOnLeft: motion.goal.x < area.midX)
    }

    /// Measure the real mouse-up surface after SwiftUI has laid out the card.
    static func approvalButton(in host: NSView) -> CGRect? {
        host.layoutSubtreeIfNeeded()
        func find(_ view: NSView) -> NSView? {
            if view is ApprovalClickSurface.Surface { return view }
            for child in view.subviews {
                if let surface = find(child) { return surface }
            }
            return nil
        }
        guard let surface = find(host) else { return nil }
        let rect = host.convert(surface.bounds, from: surface)
        return host.isFlipped ? rect : flipped(rect, mainHeight: host.bounds.height)
    }

    static func makePanel(size: CGSize) -> NSPanel {
        let panel = QuietPanel(contentRect: CGRect(origin: .zero, size: size),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Canopy asks"
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        // Never part of a picture a model gets.
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        return panel
    }

    static func flipped(_ rect: CGRect, mainHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: mainHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// Beside the control if there is room, without covering it.
    static func origin(for size: CGSize, beside mark: CGRect?, in area: CGRect, gap: CGFloat = 16) -> CGPoint {
        func inside(_ point: CGPoint) -> CGPoint {
            CGPoint(x: max(area.minX, min(point.x, area.maxX - size.width)),
                    y: max(area.minY, min(point.y, area.maxY - size.height)))
        }
        let center = inside(CGPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2))
        guard let mark, !mark.isEmpty, !mark.isInfinite, area.intersects(mark) else { return center }
        let y = mark.midY - size.height / 2, x = mark.midX - size.width / 2
        let places = [CGPoint(x: mark.maxX + gap, y: y), CGPoint(x: mark.minX - gap - size.width, y: y),
                      CGPoint(x: x, y: mark.minY - gap - size.height), CGPoint(x: x, y: mark.maxY + gap)]
            .map(inside)
        func covered(_ point: CGPoint) -> CGFloat {
            let overlap = CGRect(origin: point, size: size).intersection(mark)
            return overlap.isNull ? 0 : overlap.width * overlap.height
        }
        return places.first { covered($0) == 0 } ?? places.min { covered($0) < covered($1) } ?? center
    }
}

private final class QuietPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The window is never key, so the first click has to count.
private final class FirstClickHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
