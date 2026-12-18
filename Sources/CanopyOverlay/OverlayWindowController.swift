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

    static func cocoaFrame(_ window: CGRect?, primaryTop: CGFloat?) -> CGRect? {
        guard let window, let primaryTop, window.size.width > 0, window.size.height > 0,
              !window.isInfinite, window.minX.isFinite, window.maxX.isFinite,
              window.minY.isFinite, window.maxY.isFinite else { return nil }
        return CGRect(x: window.minX, y: primaryTop - window.maxY, width: window.width, height: window.height)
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
        if let cocoa = Self.cocoaFrame(axWindow, primaryTop: primaryTop) {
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
    private let state = OverlayRenderState()

    private var monitor: Task<Void, Never>?
    private let schedule: (@escaping @MainActor () -> Void) -> Task<Void, Never>
    private let target: () -> (identity: UUID, frame: CGRect)?
    private let displays: () -> [OverlayDisplay]
    private let panel: OverlayPanel
    private let invalidateGuidance: () -> Void

    public convenience init(target: @escaping () -> (identity: UUID, frame: CGRect)? = { nil },
                            invalidateGuidance: @escaping () -> Void = {}) {
        self.init(target: target, invalidateGuidance: invalidateGuidance,
                  displays: { NSScreen.screens.compactMap { OverlayDisplay.snapshot($0) } },
                  panel: StatusPanel())
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    init(target: @escaping () -> (identity: UUID, frame: CGRect)?, invalidateGuidance: @escaping () -> Void,
         displays: @escaping () -> [OverlayDisplay], panel: OverlayPanel,
         schedule: @escaping (@escaping @MainActor () -> Void) -> Task<Void, Never> = { tick in
             Task { @MainActor in
                 while !Task.isCancelled {
                     do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                     guard !Task.isCancelled else { return }
                     tick()
                 }
             }
         }) {
        self.schedule = schedule
        self.target = target
        self.invalidateGuidance = invalidateGuidance
        self.displays = displays
        self.panel = panel
    }

    deinit { monitor?.cancel() }

    public func show(on screen: NSScreen? = NSScreen.main) {
        clearGuidance()
        refreshGeometry(show: true, fallback: screen.flatMap { OverlayDisplay.identifier($0) })
        // No input, observation requests or microphone callbacks drive this clock.
        if monitor == nil {
            monitor = schedule { [weak self] in self?.refreshTarget() }
        }
    }

    public func startWhileListening(_ start: () throws -> Void) throws {
        guard state.placement.display != nil, panel.visible, state.companion.state == .listening,
              !Task.isCancelled else { throw ListeningUnavailable() }
        try start()
    }

    private struct ListeningUnavailable: LocalizedError {
        var errorDescription: String? { "Listening indicator unavailable. Microphone not started." }
    }

    public func clearGuidance(revision: UUID? = nil) {
        guard state.revoke(revision: revision) else { return }
        invalidateGuidance()
    }

    /// Only a fresh agent observation can issue a revision. A geometry poll,
    /// status update or observation-only recovery can never authorize a draw.
    public func beginGuidance() -> UUID? {
        refreshTarget()
        return state.beginGuidance(now: .now)
    }

    /// Re-read the controlled window after a desktop observation without
    /// reopening an overlay that the user stopped.
    public func refreshTarget() {
        guard state.placement != .hidden else { return }
        refreshGeometry()
    }

    public func annotationRect(_ unit: CGRect, revision: UUID) -> CGRect? {
        refreshTarget()
        return state.annotationRect(unit, revision: revision, now: .now)
    }

    public func elementRect(_ frame: CGRect, revision: UUID) -> CGRect? {
        refreshTarget()
        return state.elementRect(frame, revision: revision, now: .now)
    }

    @objc private func screensChanged(_ notification: Notification) {
        guard state.placement != .hidden else { return }
        refreshGeometry(screensChanged: true)
    }

    private func refreshGeometry(show: Bool = false, fallback: CGDirectDisplayID? = nil,
                                 screensChanged: Bool = false) {
        let previous = state.placement
        let screens = displays()
        let current = screens.isEmpty ? nil : target()
        state.refresh(on: screens, primaryTop: screens.first?.frame.maxY, axWindow: current?.frame,
                      identity: current?.identity, show: show, fallback: fallback, screensChanged: screensChanged,
                      invalidateGuidance: invalidateGuidance)
        guard let display = state.placement.display else {
            panel.hide()
            return
        }
        panel.present(frame: display.frame, orderFront: show || previous.display == nil, state: state)
    }

    public func update(annotations: [ScreenAnnotation], companion: CompanionModel) {
        state.publish(annotations)
        state.companion = companion
    }

    public func hide() {
        monitor?.cancel()
        monitor = nil
        state.placement = .hidden
        clearGuidance()
        panel.hide()
    }

    public func close() {
        hide()
        panel.close()
    }
}

@MainActor
protocol OverlayPanel: AnyObject {
    var visible: Bool { get }
    func present(frame: CGRect, orderFront: Bool, state: OverlayRenderState)
    func hide()
    func close()
}

@MainActor
private final class StatusPanel: OverlayPanel {
    private var panel: NSPanel?
    var visible: Bool { panel?.isVisible == true }

    func present(frame: CGRect, orderFront: Bool, state: OverlayRenderState) {
        if let panel {
            if panel.frame != frame { panel.setFrame(frame, display: true) }
            // Only explicit show or recovery from a display outage changes ordering.
            if orderFront { panel.orderFrontRegardless() }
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

    func hide() { panel?.orderOut(nil) }

    func close() {
        panel?.close()
        panel = nil
    }
}

@MainActor
final class OverlayRenderState: ObservableObject {
    var placement = OverlayPlacement.hidden
    private var primaryTop: CGFloat?
    private var windowFrame: CGRect?
    private var windowIdentity: UUID?
    private var verified = false
    private var guidance: (revision: UUID, expires: ContinuousClock.Instant)?

    @discardableResult
    func revoke(revision: UUID? = nil) -> Bool {
        if let revision, revision != guidance?.revision { return false }
        guidance = nil
        annotations = []
        return true
    }

    func publish(_ items: [ScreenAnnotation]) {
        annotations = guidance == nil ? [] : items
    }

    func beginGuidance(now: ContinuousClock.Instant) -> UUID? {
        guard verified, placement.display != nil else { return nil }
        // Independent of the local binding, process, window and display IDs.
        let revision = UUID()
        guidance = (revision, now + .seconds(6))
        return revision
    }

    func elementRect(_ frame: CGRect, revision: UUID, now: ContinuousClock.Instant) -> CGRect? {
        guard verified, let guidance, guidance.revision == revision, now < guidance.expires,
              let screen = placement.display?.frame, let windowFrame, windowFrame.contains(frame),
              let cocoa = OverlayPlacement.cocoaFrame(frame, primaryTop: primaryTop),
              screen.contains(cocoa) else { return nil }
        return CGRect(x: cocoa.minX - screen.minX, y: screen.maxY - cocoa.maxY,
                      width: frame.width, height: frame.height)
    }

    func annotationRect(_ unit: CGRect, revision: UUID, now: ContinuousClock.Instant) -> CGRect? {
        guard verified, let guidance, guidance.revision == revision, now < guidance.expires,
              unit.size.width > 0, unit.size.height > 0,
              CGRect(x: 0, y: 0, width: 1, height: 1).contains(unit) else { return nil }
        return placement.annotationRect(unit)
    }

    func refresh(on screens: [OverlayDisplay], primaryTop: CGFloat?, axWindow: CGRect?,
                 identity: UUID? = nil, now: ContinuousClock.Instant = .now,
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
        if screensChanged || self.primaryTop != primaryTop || prior != placement || windowFrame != axWindow || windowIdentity != identity
            || guidance.map({ now >= $0.expires }) == true {
            revoke()
            invalidateGuidance()
        }
        self.primaryTop = primaryTop
        windowFrame = axWindow
        windowIdentity = identity
        verified = false
        if identity != nil, let display = placement.display,
           let cocoa = OverlayPlacement.cocoaFrame(axWindow, primaryTop: primaryTop) {
            verified = !display.frame.intersection(cocoa).isEmpty
        }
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
