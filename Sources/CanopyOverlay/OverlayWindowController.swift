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

    func refreshed(on screens: [OverlayDisplay]) -> Self {
        let preferred: CGDirectDisplayID?
        switch self {
        case .hidden: return .hidden
        case .waiting(let id): preferred = id
        case .visible(let display): preferred = display.id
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

    private var placement = OverlayPlacement.hidden

    public init() {
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    public func show(on screen: NSScreen? = NSScreen.main) {
        placement = .waiting(screen.flatMap { OverlayDisplay.identifier($0) })
        refreshGeometry()
    }

    @objc private func screensChanged(_ notification: Notification) {
        guard placement != .hidden else { return }
        refreshGeometry()
    }

    private func refreshGeometry() {
        let previous = placement
        placement = previous.refreshed(on: NSScreen.screens.compactMap { OverlayDisplay.snapshot($0) })
        guard case .visible(let display) = placement else {
            panel?.orderOut(nil)
            return
        }
        let frame = display.frame
        if state.topInset != display.topInset { state.topInset = display.topInset }

        if let panel {
            if panel.frame != frame { panel.setFrame(frame, display: true) }
            // Only explicit show or recovery from a display outage changes ordering.
            if case .waiting = previous { panel.orderFrontRegardless() }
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
        placement = .hidden
        panel?.orderOut(nil)
    }

    public func close() {
        placement = .hidden
        panel?.close()
        panel = nil
    }
}

@MainActor
final class OverlayRenderState: ObservableObject {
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
