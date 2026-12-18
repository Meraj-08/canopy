#if canImport(AppKit) && canImport(SwiftUI)
import AppKit
import SwiftUI

/// Hosts Canopy's click-through visual annotations and animated Companion buddy in a
/// transparent floating NSPanel that never steals focus or intercepts mouse events.
@MainActor
public final class OverlayWindowController {
    private var panel: NSPanel?
    private let state = OverlayRenderState()

    public init() {}

    public func show(on screen: NSScreen? = NSScreen.main) {
        let targetScreen = screen ?? NSScreen.screens.first
        guard let targetScreen else { return }
        let frame = targetScreen.frame
        state.topInset = max(targetScreen.safeAreaInsets.top, frame.maxY - targetScreen.visibleFrame.maxY)

        if let panel {
            panel.setFrame(frame, display: true)
            panel.orderFrontRegardless()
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
        panel?.orderOut(nil)
    }

    public func close() {
        panel?.close()
        panel = nil
    }
}

@MainActor
private final class OverlayRenderState: ObservableObject {
    @Published var annotations: [ScreenAnnotation] = []
    @Published var topInset: CGFloat = 0
    @Published var companion = CompanionModel()
}

private struct OverlayRootView: View {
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
