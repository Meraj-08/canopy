#if canImport(AppKit) && canImport(SwiftUI)
import AppKit
import SwiftUI

/// A snapshot in global AppKit points. Screen order can change independently of identity.
struct OverlayDisplay: Equatable {
    let id: CGDirectDisplayID
    let frame: CGRect
    let visibleFrame: CGRect
    let safeTop: CGFloat

    var topInset: CGFloat { max(0, safeTop, frame.maxY - visibleFrame.maxY) }

    @MainActor static func identifier(_ screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    @MainActor static func snapshot(_ screen: NSScreen) -> Self? {
        guard let id = identifier(screen) else { return nil }
        return Self(id: id, frame: screen.frame, visibleFrame: screen.visibleFrame,
                    safeTop: screen.safeAreaInsets.top)
    }
}

enum OverlayPlacement: Equatable {
    case hidden
    case waiting(CGDirectDisplayID?)
    case visible(OverlayDisplay)

    var display: OverlayDisplay? {
        guard case .visible(let display) = self else { return nil }
        return display
    }

    /// Annotation coordinates are normalized to the panel, independent of the
    /// display's global origin and the companion's safe-area inset.
    func annotationRect(_ unit: CGRect) -> CGRect? {
        guard let size = display?.frame.size else { return nil }
        return CGRect(x: unit.origin.x * size.width, y: unit.origin.y * size.height,
                      width: max(24, unit.size.width * size.width), height: max(24, unit.size.height * size.height))
    }

    func refreshed(on screens: [OverlayDisplay], axWindow: CGRect? = nil, primaryTop: CGFloat? = nil) -> Self {
        let preferred: CGDirectDisplayID?
        switch self {
        case .hidden: return .hidden
        case .waiting(let id): preferred = id
        case .visible(let display): preferred = display.id
        }
        // AX uses a downward Y axis from the primary display's top. AppKit
        // uses upward Y, also in points. Prefer the largest overlap, retaining
        // the current display on ties (including mirrored displays).
        if let window = axWindow, let primaryTop,
           window.size.width > 0, window.size.height > 0, !window.isInfinite,
           window.minX.isFinite, window.maxX.isFinite, window.minY.isFinite, window.maxY.isFinite {
            let cocoa = CGRect(x: window.minX, y: primaryTop - window.maxY,
                               width: window.width, height: window.height)
            var best: OverlayDisplay?
            var area: CGFloat = 0
            for screen in screens {
                let overlap = screen.frame.intersection(cocoa)
                guard !overlap.isEmpty else { continue }
                let candidate = overlap.width * overlap.height
                if candidate > area || (candidate == area && screen.id == preferred) {
                    best = screen
                    area = candidate
                }
            }
            if let best { return .visible(best) }
        }
        // NSScreen.screens lists the primary display first. Stick to the fallback
        // after removal, but preserve the request through an empty screen list.
        guard let display = screens.first(where: { $0.id == preferred }) ?? screens.first
        else { return .waiting(preferred) }
        return .visible(display)
    }
}

/// Hosts Canopy's click-through visual annotations and animated Companion buddy in a
/// transparent floating NSPanel that never steals focus or intercepts mouse events.
@MainActor
public final class OverlayWindowController {
    private var panel: NSPanel?
    private let state = OverlayRenderState()

    private let targetFrame: () -> CGRect?
    private let invalidateGuidance: () -> Void

    public init(targetFrame: @escaping () -> CGRect? = { nil },
                invalidateGuidance: @escaping () -> Void = {}) {
        self.targetFrame = targetFrame
        self.invalidateGuidance = invalidateGuidance
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    public func show(on screen: NSScreen? = NSScreen.main) {
        refreshGeometry(show: true, fallback: screen.flatMap { OverlayDisplay.identifier($0) })
    }

    /// Re-read the controlled window after a desktop observation without
    /// reopening an overlay that the user stopped.
    public func refreshTarget() {
        guard state.placement != .hidden else { return }
        refreshGeometry()
    }

    public func annotationRect(_ unit: CGRect) -> CGRect? {
        state.placement.annotationRect(unit)
    }

    @objc private func screensChanged(_ notification: Notification) {
        guard state.placement != .hidden else { return }
        refreshGeometry(screensChanged: true)
    }

    private func refreshGeometry(show: Bool = false, fallback: CGDirectDisplayID? = nil,
                                 screensChanged: Bool = false) {
        let previous = state.placement
        let screens = NSScreen.screens
        state.refresh(on: screens.compactMap { OverlayDisplay.snapshot($0) },
                      primaryTop: screens.first?.frame.maxY, axWindow: targetFrame(),
                      show: show, fallback: fallback, screensChanged: screensChanged,
                      invalidateGuidance: invalidateGuidance)
        guard case .visible(let display) = state.placement else {
            panel?.orderOut(nil)
            return
        }
        let frame = display.frame

        if let panel {
            if panel.frame != frame { panel.setFrame(frame, display: true) }
            // Only explicit show or recovery from a display outage changes ordering.
            if show || previous.display == nil { panel.orderFrontRegardless() }
            return
        }

        let newPanel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.level = .statusBar
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = false
        newPanel.ignoresMouseEvents = true
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        newPanel.contentView = NSHostingView(rootView: OverlayRootView(state: state))
        newPanel.orderFrontRegardless()
        self.panel = newPanel
    }

    public func update(annotations: [ScreenAnnotation], companion: CompanionModel) {
        state.annotations = annotations
        state.companion = companion
    }

    public func hide() {
        state.placement = .hidden
        panel?.orderOut(nil)
    }

    public func close() {
        state.placement = .hidden
        panel?.close()
        panel = nil
    }
}

@MainActor
final class OverlayRenderState: ObservableObject {
    var placement = OverlayPlacement.hidden
    private var windowFrame: CGRect?

    func refresh(on screens: [OverlayDisplay], primaryTop: CGFloat?, axWindow: CGRect?,
                 show: Bool = false, fallback: CGDirectDisplayID? = nil, screensChanged: Bool = false,
                 invalidateGuidance: () -> Void) {
        let prior = placement
        // Repeated guidance events must not switch a spanning window to
        // Canopy's own screen just because the menu or workspace gained focus.
        if show && (prior.display == nil || axWindow == nil) { placement = .waiting(fallback) }
        guard placement != .hidden else { return }
        placement = placement.refreshed(on: screens, axWindow: axWindow, primaryTop: primaryTop)
        // Clear both the published copy and the producer's store. Otherwise
        // the next audio-level or status update would replay old screen points.
        if screensChanged || prior != placement || windowFrame != axWindow {
            annotations = []
            invalidateGuidance()
        }
        windowFrame = axWindow
        let inset = placement.display?.topInset ?? 0
        if topInset != inset { topInset = inset }
    }

    @Published var annotations: [ScreenAnnotation] = []
    @Published var topInset: CGFloat = 0
    @Published var companion = CompanionModel()
}

struct OverlayRootView: View {
    @ObservedObject var state: OverlayRenderState

    var body: some View {
        ZStack(alignment: .topLeading) {
            AnnotationOverlayView(annotations: state.annotations)
            CompanionBuddyView(model: state.companion)
                .padding(.top, state.topInset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .ignoresSafeArea()
    }
}
#endif
