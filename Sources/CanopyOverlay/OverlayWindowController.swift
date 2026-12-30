#if canImport(AppKit) && canImport(SwiftUI)
import AppKit
import Combine
import SwiftUI

/// A snapshot in global AppKit points plus backing scale & rotation.
/// Screen order can change independently of identity.
struct OverlayDisplay: Equatable {
    let id: CGDirectDisplayID
    let frame: CGRect
    let visibleFrame: CGRect
    let safeTop: CGFloat
    let scale: CGFloat
    let rotationDegrees: Int

    init(
        id: CGDirectDisplayID,
        frame: CGRect,
        visibleFrame: CGRect,
        safeTop: CGFloat,
        scale: CGFloat = 1.0,
        rotationDegrees: Int = 0
    ) {
        self.id = id
        self.frame = frame
        self.visibleFrame = visibleFrame
        self.safeTop = safeTop
        self.scale = scale > 0 ? scale : 1.0
        self.rotationDegrees = Self.normalizedRotation(rotationDegrees)
    }

    var topInset: CGFloat { max(0, safeTop, frame.maxY - visibleFrame.maxY) }

    static func normalizedRotation(_ degrees: Int) -> Int {
        let mod = ((degrees % 360) + 360) % 360
        switch mod {
        case 0, 90, 180, 270: return mod
        default: return 0
        }
    }

    /// Snaps a display-local coordinate onto this display's backing-pixel grid.
    func pixelSnap(_ value: CGFloat) -> CGFloat {
        (value * scale).rounded() / scale
    }

    func pixelSnap(_ point: CGPoint) -> CGPoint {
        CGPoint(x: pixelSnap(point.x), y: pixelSnap(point.y))
    }

    func pixelSnap(_ rect: CGRect) -> CGRect {
        CGRect(
            x: pixelSnap(rect.origin.x),
            y: pixelSnap(rect.origin.y),
            width: pixelSnap(rect.width),
            height: pixelSnap(rect.height)
        )
    }

    /// Converts a global AX frame (top-left primary origin, downward Y) to SwiftUI overlay-local
    /// coordinates (top-left of this display, downward Y).
    func axToDisplayLocal(_ axRect: CGRect, primaryTop: CGFloat) -> CGRect? {
        guard let cocoa = OverlayPlacement.cocoaFrame(axRect, primaryTop: primaryTop),
              frame.contains(cocoa) else { return nil }
        let local = CGRect(
            x: cocoa.minX - frame.minX,
            y: frame.maxY - cocoa.maxY,
            width: axRect.width,
            height: axRect.height
        )
        return pixelSnap(local)
    }

    /// Converts a global AX point (top-left primary origin, downward Y) to SwiftUI overlay-local
    /// coordinates on this display.
    func axPointToDisplayLocal(_ axPoint: CGPoint, primaryTop: CGFloat) -> CGPoint? {
        guard axPoint.x.isFinite, axPoint.y.isFinite, primaryTop.isFinite else { return nil }
        let cocoaPoint = CGPoint(x: axPoint.x, y: primaryTop - axPoint.y)
        guard frame.contains(cocoaPoint) else { return nil }
        let local = CGPoint(
            x: cocoaPoint.x - frame.minX,
            y: frame.maxY - cocoaPoint.y
        )
        return pixelSnap(local)
    }

    /// Converts a raw backing-pixel point (respecting mixed-DPI `scale`, `rotationDegrees`, and
    /// optional `cropOriginPx`) to display-local SwiftUI points.
    func backingPixelPointToDisplayLocal(_ pixelPoint: CGPoint, cropOriginPx: CGPoint = .zero) -> CGPoint? {
        guard pixelPoint.x.isFinite, pixelPoint.y.isFinite,
              cropOriginPx.x.isFinite, cropOriginPx.y.isFinite,
              frame.width > 0, frame.height > 0 else { return nil }
        let px = pixelPoint.x + cropOriginPx.x
        let py = pixelPoint.y + cropOriginPx.y
        let local: CGPoint
        switch rotationDegrees {
        case 90:
            local = CGPoint(x: py / scale, y: frame.height - px / scale)
        case 180:
            local = CGPoint(x: frame.width - px / scale, y: frame.height - py / scale)
        case 270:
            local = CGPoint(x: frame.width - py / scale, y: px / scale)
        default:
            local = CGPoint(x: px / scale, y: py / scale)
        }
        let bounds = CGRect(origin: .zero, size: frame.size)
        guard bounds.contains(local) else { return nil }
        return pixelSnap(local)
    }

    /// Converts a raw backing-pixel rect (respecting mixed-DPI `scale`, `rotationDegrees`, and
    /// optional `cropOriginPx`) to display-local SwiftUI points.
    func backingPixelsToDisplayLocal(_ pixelRect: CGRect, cropOriginPx: CGPoint = .zero) -> CGRect? {
        guard !pixelRect.isNull, !pixelRect.isInfinite,
              pixelRect.width > 0, pixelRect.height > 0,
              pixelRect.minX.isFinite, pixelRect.minY.isFinite,
              pixelRect.maxX.isFinite, pixelRect.maxY.isFinite else { return nil }
        guard let p1 = backingPixelPointToDisplayLocal(CGPoint(x: pixelRect.minX, y: pixelRect.minY), cropOriginPx: cropOriginPx),
              let p2 = backingPixelPointToDisplayLocal(CGPoint(x: pixelRect.maxX, y: pixelRect.maxY), cropOriginPx: cropOriginPx) else {
            return nil
        }
        let rect = CGRect(
            x: min(p1.x, p2.x),
            y: min(p1.y, p2.y),
            width: abs(p2.x - p1.x),
            height: abs(p2.y - p1.y)
        )
        guard rect.width > 0, rect.height > 0 else { return nil }
        return pixelSnap(rect)
    }

    func clampedSafePoint(_ point: CGPoint, margin: CGFloat = 12) -> CGPoint {
        let minX = min(margin, frame.width / 2)
        let maxX = max(minX, frame.width - margin)
        let minY = min(max(margin, topInset + margin), frame.height / 2)
        let maxY = max(minY, frame.height - margin)
        return pixelSnap(CGPoint(
            x: min(max(point.x, minX), maxX),
            y: min(max(point.y, minY), maxY)
        ))
    }

    @MainActor static func identifier(_ screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    @MainActor static func snapshot(_ screen: NSScreen) -> Self? {
        guard let id = identifier(screen) else { return nil }
        let rotation = Int(CGDisplayRotation(id).rounded())
        return Self(
            id: id,
            frame: screen.frame,
            visibleFrame: screen.visibleFrame,
            safeTop: screen.safeAreaInsets.top,
            scale: screen.backingScaleFactor,
            rotationDegrees: rotation
        )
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
        guard let display else { return nil }
        let size = display.frame.size
        let raw = CGRect(
            x: unit.origin.x * size.width,
            y: unit.origin.y * size.height,
            width: max(24, unit.size.width * size.width),
            height: max(24, unit.size.height * size.height)
        )
        return display.pixelSnap(raw)
    }

    static func cocoaFrame(_ window: CGRect?, primaryTop: CGFloat?) -> CGRect? {
        guard let window, let primaryTop, window.size.width > 0, window.size.height > 0,
              !window.isInfinite, window.minX.isFinite, window.maxX.isFinite,
              window.minY.isFinite, window.maxY.isFinite, primaryTop.isFinite else { return nil }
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

/// Verifiable capabilities proving the overlay panel is strictly click-through and never steals focus or drives input.
public struct OverlayPanelCapabilities: Sendable, Equatable {
    public let ignoresMouseEvents: Bool
    public let isNonActivating: Bool
    public let canBecomeKey: Bool
    public let canBecomeMain: Bool
    public let drivesHumanInput: Bool
    public let hidesOnDeactivate: Bool

    public init(
        ignoresMouseEvents: Bool,
        isNonActivating: Bool,
        canBecomeKey: Bool,
        canBecomeMain: Bool,
        drivesHumanInput: Bool = false,
        hidesOnDeactivate: Bool = false
    ) {
        self.ignoresMouseEvents = ignoresMouseEvents
        self.isNonActivating = isNonActivating
        self.canBecomeKey = canBecomeKey
        self.canBecomeMain = canBecomeMain
        self.drivesHumanInput = drivesHumanInput
        self.hidesOnDeactivate = hidesOnDeactivate
    }

    public var isStrictlyNonFocusStealingClickThrough: Bool {
        ignoresMouseEvents && isNonActivating && !canBecomeKey && !canBecomeMain && !drivesHumanInput && !hidesOnDeactivate
    }
}

/// Hosts Canopy's click-through visual annotations, spotlights, step badges, guidance pointer,
/// and animated Companion buddy in a transparent floating NSPanel that never steals focus or intercepts mouse events.
@MainActor
public final class OverlayWindowController {
    private let state = OverlayRenderState()

    @Published package private(set) var conversationTargetFrame: CGRect?

    package var conversationMarkerChanges: AnyPublisher<Void, Never> {
        state.$annotations.removeDuplicates().map { _ in () }.eraseToAnyPublisher()
    }

    package func conversationReference(for entry: UUID) -> CGRect? {
        state.conversationReference(for: entry, now: .now)
    }

    private var monitor: Task<Void, Never>?
    private let schedule: (@escaping @MainActor () -> Void, @escaping @MainActor () -> Void) -> Task<Void, Never>
    private let target: () -> (identity: UUID, frame: CGRect)?
    private let displays: () -> [OverlayDisplay]
    private let panel: OverlayPanel
    private let invalidateGuidance: () -> Void

    public convenience init(target: @escaping () -> (identity: UUID, frame: CGRect)? = { nil },
                            invalidateGuidance: @escaping () -> Void = {},
                            guidePipPortrait: ((GuidePipPhase) -> AnyView)? = nil) {
        self.init(target: target, invalidateGuidance: invalidateGuidance,
                  displays: { NSScreen.screens.compactMap { OverlayDisplay.snapshot($0) } },
                  panel: StatusPanel())
        state.guidePipPortrait = guidePipPortrait
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    init(target: @escaping () -> (identity: UUID, frame: CGRect)?, invalidateGuidance: @escaping () -> Void,
         displays: @escaping () -> [OverlayDisplay], panel: OverlayPanel,
         schedule: @escaping (@escaping @MainActor () -> Void, @escaping @MainActor () -> Void) -> Task<Void, Never> = { tick, scroll in
             Task { @MainActor in
                 guard !Task.isCancelled else { return }
                 let global = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { _ in
                     MainActor.assumeIsolated { scroll() }
                 }
                 let local = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
                     MainActor.assumeIsolated { scroll() }
                     return event
                 }
                 let workspace = NSWorkspace.shared.notificationCenter
                 let activation = workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                         object: nil, queue: .main) { _ in
                     MainActor.assumeIsolated { tick() }
                 }
                 defer {
                     workspace.removeObserver(activation)
                     if let global { NSEvent.removeMonitor(global) }
                     if let local { NSEvent.removeMonitor(local) }
                 }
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

    /// Resolve at dispatch, never cache a WindowServer ID across panel changes.
    package var passiveWindowID: UInt32? {
        guard let status = panel as? StatusPanel, status.visible,
              status.capabilities.isStrictlyNonFocusStealingClickThrough else { return nil }
        return status.windowID
    }

    public var panelCapabilities: OverlayPanelCapabilities {
        panel.capabilities
    }

    /// The interactive HUD can own the face independently of the passive guide layer.
    public var showsCompanion: Bool {
        get { state.showsCompanion }
        set { state.showsCompanion = newValue }
    }

    public var guideOutline: ((CGRect, String, CGSize) -> AnyView)? {
        get { state.guideOutline }
        set { state.guideOutline = newValue }
    }

    public var activeDisplayID: UInt32? {
        state.placement.display?.id
    }

    public var activeDisplayScale: CGFloat? {
        state.placement.display?.scale
    }

    public var currentCaption: PipAccessibleCaption {
        state.pipCaption
    }

    public var lastClearReason: GuidanceClearReason? {
        state.lastClearReason
    }

    public func show(on screen: NSScreen? = NSScreen.main) {
        clearGuidance()
        refreshGeometry(show: true, fallback: screen.flatMap { OverlayDisplay.identifier($0) })
        if monitor == nil {
            monitor = schedule({ [weak self] in self?.refreshTarget() }, { [weak self] in
                guard let self, state.hasActiveGuidance else { return }
                clearGuidance()
            })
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

    public func clearGuidance(revision: UUID? = nil, reason: GuidanceClearReason = .targetInvalidated) {
        guard state.revoke(revision: revision, reason: reason) else { return }
        invalidateGuidance()
    }

    /// Immediately clears all guidance markers, spotlights, step badges, and click-through pointer
    /// on user Stop or human takeover, transitioning Pip to `.stopped` with an accessible caption.
    public func stopAndClear(
        reason: GuidanceClearReason = .userStopped,
        detail: String? = nil,
        autoHide: Bool = true
    ) {
        monitor?.cancel()
        monitor = nil
        conversationTargetFrame = nil
        state.stopOrTakeover(reason: reason, detail: detail)
        invalidateGuidance()
        if autoHide {
            state.placement = .hidden
            panel.hide()
        } else if let display = state.placement.display {
            panel.present(frame: display.frame, orderFront: false, state: state)
        }
    }

    public func handleTakeover(detail: String? = "Human input detected — guidance cleared") {
        stopAndClear(reason: .humanTakeover, detail: detail, autoHide: true)
    }

    /// Only a fresh agent observation can issue a revision. A geometry poll,
    /// status update or observation-only recovery can never authorize a draw.
    public func beginGuidance() -> UUID? {
        refreshTarget()
        if state.hasActiveGuidance { clearGuidance() }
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

    /// Room for a handwritten note beside an element, inside the visible target window.
    public func inkTextArea(beside element: CGRect, characters: Int, revision: UUID) -> CGRect? {
        state.inkTextArea(beside: element, characters: characters, revision: revision, now: .now)
    }

    public func spotlightRect(axFrame: CGRect, revision: UUID) -> CGRect? {
        refreshTarget()
        return state.elementRect(axFrame, revision: revision, now: .now)
    }

    public func spotlightRect(backingPixelRect: CGRect, cropOriginPx: CGPoint = .zero, revision: UUID) -> CGRect? {
        refreshTarget()
        return state.backingPixelRect(backingPixelRect, cropOriginPx: cropOriginPx, revision: revision, now: .now)
    }

    public func pointerPoint(axPoint: CGPoint, revision: UUID) -> CGPoint? {
        refreshTarget()
        return state.elementPoint(axPoint, revision: revision, now: .now)
    }

    public func pointerPoint(backingPixelPoint: CGPoint, cropOriginPx: CGPoint = .zero, revision: UUID) -> CGPoint? {
        refreshTarget()
        return state.backingPixelPoint(backingPixelPoint, cropOriginPx: cropOriginPx, revision: revision, now: .now)
    }

    public func makeSpotlight(
        id: String = UUID().uuidString,
        axFrame: CGRect,
        label: String? = nil,
        stepNumber: Int? = nil,
        colorName: String = "cyan",
        elementRef: Int? = nil,
        keep: Bool = false,
        revision: UUID
    ) -> GuidanceSpotlight? {
        refreshTarget()
        guard let rect = state.elementRect(axFrame, revision: revision, now: .now),
              let display = state.placement.display else { return nil }
        return GuidanceSpotlight(
            id: id,
            rect: rect,
            label: label,
            stepNumber: stepNumber,
            colorName: colorName,
            targetRevision: revision,
            displayID: display.id,
            displayScale: display.scale,
            elementRef: elementRef,
            keep: keep
        )
    }

    public func makeSpotlight(
        id: String = UUID().uuidString,
        backingPixelRect: CGRect,
        cropOriginPx: CGPoint = .zero,
        label: String? = nil,
        stepNumber: Int? = nil,
        colorName: String = "cyan",
        elementRef: Int? = nil,
        keep: Bool = false,
        revision: UUID
    ) -> GuidanceSpotlight? {
        refreshTarget()
        guard let rect = state.backingPixelRect(backingPixelRect, cropOriginPx: cropOriginPx, revision: revision, now: .now),
              let display = state.placement.display else { return nil }
        return GuidanceSpotlight(
            id: id,
            rect: rect,
            label: label,
            stepNumber: stepNumber,
            colorName: colorName,
            targetRevision: revision,
            displayID: display.id,
            displayScale: display.scale,
            elementRef: elementRef,
            keep: keep
        )
    }

    public func makeStepBadge(
        id: String = UUID().uuidString,
        stepNumber: Int,
        label: String,
        axFrame: CGRect,
        isActive: Bool = true,
        isCompleted: Bool = false,
        colorName: String = "cyan",
        revision: UUID
    ) -> GuidanceStepBadge? {
        refreshTarget()
        guard let rect = state.elementRect(axFrame, revision: revision, now: .now),
              let display = state.placement.display else { return nil }
        return GuidanceStepBadge(
            id: id,
            stepNumber: stepNumber,
            anchorRect: rect,
            displaySize: display.frame.size,
            topInset: display.topInset,
            label: label,
            isActive: isActive,
            isCompleted: isCompleted,
            colorName: colorName,
            targetRevision: revision,
            displayID: display.id,
            displayScale: display.scale
        )
    }

    public func makePointer(
        id: String = "guide-pointer",
        axTargetFrame: CGRect,
        caption: String? = nil,
        stepNumber: Int? = nil,
        style: ClickThroughPointer.Style = .beacon,
        colorName: String = "cyan",
        revision: UUID
    ) -> ClickThroughPointer? {
        refreshTarget()
        guard let rect = state.elementRect(axTargetFrame, revision: revision, now: .now),
              let display = state.placement.display else { return nil }
        let center = display.clampedSafePoint(CGPoint(x: rect.midX, y: rect.midY))
        return ClickThroughPointer(
            id: id,
            targetPoint: center,
            targetRect: rect,
            caption: caption,
            stepNumber: stepNumber,
            style: style,
            colorName: colorName,
            targetRevision: revision,
            displayID: display.id,
            displayScale: display.scale
        )
    }

    public func makePointer(
        id: String = "guide-pointer",
        backingPixelPoint: CGPoint,
        cropOriginPx: CGPoint = .zero,
        backingPixelTargetRect: CGRect? = nil,
        caption: String? = nil,
        stepNumber: Int? = nil,
        style: ClickThroughPointer.Style = .beacon,
        colorName: String = "cyan",
        revision: UUID
    ) -> ClickThroughPointer? {
        refreshTarget()
        guard let point = state.backingPixelPoint(backingPixelPoint, cropOriginPx: cropOriginPx, revision: revision, now: .now),
              let display = state.placement.display else { return nil }
        let rect = backingPixelTargetRect.flatMap {
            state.backingPixelRect($0, cropOriginPx: cropOriginPx, revision: revision, now: .now)
        }
        return ClickThroughPointer(
            id: id,
            targetPoint: display.clampedSafePoint(point),
            targetRect: rect,
            caption: caption,
            stepNumber: stepNumber,
            style: style,
            colorName: colorName,
            targetRevision: revision,
            displayID: display.id,
            displayScale: display.scale
        )
    }

    /// Positions the passive coach beside a target from the current observation.
    /// Visual acknowledgement carries no execution or verification authority.
    @discardableResult
    public func showGuidePip(
        nearAXFrame frame: CGRect,
        revision: UUID,
        phase: GuidePipPhase = .waitingForClick,
        caption: String? = nil
    ) -> Bool {
        refreshTarget()
        guard panel.visible, panel.capabilities.isStrictlyNonFocusStealingClickThrough else {
            state.clearGuidePip(revision: revision)
            return false
        }
        return state.showGuidePip(nearAXFrame: frame, revision: revision, phase: phase, caption: caption, now: .now)
    }

    /// Reports whether the exact waiting cue still renders in the current target geometry.
    /// The caller must separately revalidate AX evidence and capture consent.
    public func isGuidePipCurrent(nearAXFrame frame: CGRect, revision: UUID) -> Bool {
        refreshTarget()
        return panel.visible && panel.capabilities.isStrictlyNonFocusStealingClickThrough &&
            state.isGuidePipCurrent(nearAXFrame: frame, revision: revision, now: .now)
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
        let targetFrame = state.placement.display == nil || (!show && monitor == nil) ? nil
            : OverlayPlacement.cocoaFrame(current?.frame, primaryTop: screens.first?.frame.maxY)
        if targetFrame != conversationTargetFrame { conversationTargetFrame = targetFrame }
        guard let display = state.placement.display else {
            panel.hide()
            return
        }
        panel.present(frame: display.frame, orderFront: show || previous.display == nil, state: state)
    }

    package func update(annotations: [ScreenAnnotation], companion: CompanionModel,
                        replyEntry: UUID?, reference: CGRect) {
        update(annotations: annotations, companion: companion)
        if let replyEntry { state.bindReference(entry: replyEntry, rect: reference) }
    }

    public func update(annotations: [ScreenAnnotation], companion: CompanionModel) {
        state.publish(annotations)
        state.companion = companion
        let explicitCompleted = companion.state == .idle && !state.spotlights.isEmpty && state.pointer == nil
        let pip = PipState(
            companionState: companion.state,
            hasActivePointerOrGuidance: state.pointer != nil || !state.spotlights.isEmpty || !annotations.isEmpty,
            isCompleted: explicitCompleted
        )
        state.syncCaption(state: pip, detail: companion.statusText)
    }

    public func updateGuidance(
        annotations: [ScreenAnnotation] = [],
        spotlights: [GuidanceSpotlight] = [],
        stepBadges: [GuidanceStepBadge] = [],
        pointer: ClickThroughPointer? = nil,
        companion: CompanionModel,
        pipState: PipState? = nil,
        captionDetail: String? = nil,
        showAccessibleCaptionBanner: Bool = false
    ) {
        state.publish(
            annotations: annotations,
            spotlights: spotlights,
            stepBadges: stepBadges,
            pointer: pointer
        )
        state.companion = companion
        state.showAccessibleCaptionBanner = showAccessibleCaptionBanner
        let resolvedPip = pipState ?? PipState(
            companionState: companion.state,
            hasActivePointerOrGuidance: state.pointer != nil || !state.spotlights.isEmpty || !state.annotations.isEmpty
        )
        state.syncCaption(state: resolvedPip, detail: captionDetail ?? companion.statusText)
        if let display = state.placement.display {
            panel.present(frame: display.frame, orderFront: false, state: state)
        }
    }

    public func setPipState(_ pipState: PipState, detail: String? = nil) {
        state.syncCaption(state: pipState, detail: detail)
        if pipState == .stopped {
            state.revoke(reason: .userStopped)
            invalidateGuidance()
        }
    }

    public func hide() {
        monitor?.cancel()
        monitor = nil
        state.placement = .hidden
        conversationTargetFrame = nil
        clearGuidance(reason: .userStopped)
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
    var capabilities: OverlayPanelCapabilities { get }
    func present(frame: CGRect, orderFront: Bool, state: OverlayRenderState)
    func hide()
    func close()
}

extension OverlayPanel {
    var capabilities: OverlayPanelCapabilities {
        OverlayPanelCapabilities(
            ignoresMouseEvents: true,
            isNonActivating: true,
            canBecomeKey: false,
            canBecomeMain: false,
            drivesHumanInput: false,
            hidesOnDeactivate: false
        )
    }
}

@MainActor
private final class ClickThroughOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class StatusPanel: OverlayPanel {
    private var panel: ClickThroughOverlayPanel?
    var windowID: UInt32? {
        guard let panel, panel.windowNumber > 0 else { return nil }
        return UInt32(exactly: panel.windowNumber)
    }
    var visible: Bool { panel?.isVisible == true }

    var capabilities: OverlayPanelCapabilities {
        guard let panel else {
            return OverlayPanelCapabilities(
                ignoresMouseEvents: true,
                isNonActivating: true,
                canBecomeKey: false,
                canBecomeMain: false,
                drivesHumanInput: false,
                hidesOnDeactivate: false
            )
        }
        return OverlayPanelCapabilities(
            ignoresMouseEvents: panel.ignoresMouseEvents,
            isNonActivating: panel.styleMask.contains(.nonactivatingPanel),
            canBecomeKey: panel.canBecomeKey,
            canBecomeMain: panel.canBecomeMain,
            drivesHumanInput: false,
            hidesOnDeactivate: panel.hidesOnDeactivate
        )
    }

    func present(frame: CGRect, orderFront: Bool, state: OverlayRenderState) {
        if let panel {
            if panel.frame != frame { panel.setFrame(frame, display: true) }
            panel.setAccessibilityLabel(state.pipCaption.accessibilityLabel)
            // Only explicit show or recovery from a display outage changes ordering.
            if orderFront { panel.orderFrontRegardless() }
            return
        }

        let newPanel = ClickThroughOverlayPanel(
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
        newPanel.hidesOnDeactivate = false
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        newPanel.setAccessibilityLabel(state.pipCaption.accessibilityLabel)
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
    private var guidePipExpires: ContinuousClock.Instant?
    private var guidePipAXFrame: CGRect?

    var hasActiveGuidance: Bool { guidance != nil }

    // Reuse only the current overlay's validated geometry. No screen or AX read.
    private var replyMarker: (entry: UUID, revision: UUID, rect: CGRect)?

    // AnnotationOverlayView can draw cards, notes and badges outside the supplied rect.
    // Without measured text bounds, leave placement to the window fallback.
    private func hasBoundedReference(_ marker: ScreenAnnotation) -> Bool {
        switch marker.kind {
        case .card, .answer, .label, .callout:
            return false
        case .step, .box, .ellipse:
            return marker.label == nil
        case .spotlight, .fieldOutline:
            return marker.stepNumber == nil && marker.label?.isEmpty != false
        case .stroke:
            return !marker.strokes.isEmpty || marker.label?.isEmpty != false
        case .circle, .line, .arrow, .pen, .marker:
            return true
        }
    }

    func bindReference(entry: UUID, rect: CGRect) {
        guard annotations.count == 1, let marker = annotations.first, hasBoundedReference(marker),
              let revision = marker.targetRevision, revision == guidance?.revision else {
            replyMarker = nil
            return
        }
        replyMarker = (entry, revision, rect.union(marker.rect))
    }

    func conversationReference(for entry: UUID, now: ContinuousClock.Instant) -> CGRect? {
        guard verified, let guidance, now < guidance.expires, let display = placement.display,
              let reference = replyMarker, reference.entry == entry,
              reference.revision == guidance.revision,
              let window = visibleLocalWindowRect(display: display), window.contains(reference.rect) else { return nil }
        let rect = reference.rect
        return CGRect(x: display.frame.minX + rect.minX, y: display.frame.maxY - rect.maxY,
                      width: rect.width, height: rect.height)
    }

    @discardableResult
    func revoke(revision: UUID? = nil, reason: GuidanceClearReason = .targetInvalidated) -> Bool {
        if let revision, revision != guidance?.revision { return false }
        guidance = nil
        replyMarker = nil
        annotations = []
        spotlights = []
        stepBadges = []
        pointer = nil
        clearGuidePip()
        lastClearReason = reason
        return true
    }

    func stopOrTakeover(reason: GuidanceClearReason = .userStopped, detail: String? = nil) {
        revoke(reason: reason)
        let captionText = detail ?? PipState.stopped.defaultCaption
        companion.transition(to: .stopped, text: captionText)
        syncCaption(state: .stopped, detail: captionText)
    }

    func syncCaption(state: PipState, detail: String? = nil) {
        pipCaption = PipAccessibleCaption(
            state: state,
            detail: detail,
            displayID: placement.display?.id,
            targetRevision: guidance?.revision
        )
    }

    func publish(_ items: [ScreenAnnotation]) {
        guard let rev = guidance?.revision else {
            annotations = []
            return
        }
        annotations = items.filter { $0.targetRevision == nil || $0.targetRevision == rev }
    }

    func publish(
        annotations items: [ScreenAnnotation],
        spotlights: [GuidanceSpotlight],
        stepBadges: [GuidanceStepBadge],
        pointer: ClickThroughPointer?
    ) {
        guard let rev = guidance?.revision else {
            self.annotations = []
            self.spotlights = []
            self.stepBadges = []
            self.pointer = nil
            return
        }
        let displayID = placement.display?.id
        self.annotations = items.filter { $0.targetRevision == nil || $0.targetRevision == rev }
        self.spotlights = spotlights.filter {
            $0.targetRevision == rev && (displayID == nil || $0.displayID == displayID)
        }
        self.stepBadges = stepBadges.filter {
            $0.targetRevision == rev && (displayID == nil || $0.displayID == displayID)
        }
        if let pointer, pointer.targetRevision == rev, displayID == nil || pointer.displayID == displayID {
            self.pointer = pointer
        } else {
            self.pointer = nil
        }
    }

    func beginGuidance(now: ContinuousClock.Instant) -> UUID? {
        guard verified, placement.display != nil else { return nil }
        // Independent of the local binding, process, window and display IDs.
        let revision = UUID()
        if hasActiveGuidance { revoke() }
        guidance = (revision, now + .seconds(6))
        lastClearReason = nil
        return revision
    }

    @discardableResult
    func showGuidePip(nearAXFrame frame: CGRect, revision: UUID, phase: GuidePipPhase,
                      caption: String? = nil, now: ContinuousClock.Instant) -> Bool {
        guard guidance?.revision == revision else { return false }
        guard let target = elementRect(frame, revision: revision, now: now),
              let display = placement.display else {
            clearGuidePip()
            return false
        }

        // Use the safe display area for Pip's body, including side and bottom
        // dock orientations and the top notch. Leave clearance for its arrival.
        let visible = CGRect(
            x: display.visibleFrame.minX - display.frame.minX,
            y: display.topInset,
            width: display.visibleFrame.width,
            height: display.frame.maxY - display.visibleFrame.minY - display.topInset
        )
        let safe = visible.insetBy(dx: GuidePipPlacement.safeMargin, dy: GuidePipPlacement.safeMargin)
        let caption = caption.flatMap { value -> String? in
            guard !value.isEmpty, value.count <= 24, value.rangeOfCharacter(from: .newlines) == nil else { return nil }
            return value
        }
        let bodySize = caption == nil ? GuidePipPlacement.bodySize : CGSize(width: 144, height: 64)
        guard visible.width > GuidePipPlacement.safeMargin * 2,
              visible.height > GuidePipPlacement.safeMargin * 2,
              let placement = GuidePipPlacement.next(to: target, in: safe, bodySize: bodySize) else {
            clearGuidePip()
            return false
        }
        let cue = GuidePipCue(target: target, placement: placement, phase: phase, caption: caption)
        guidePipAXFrame = frame
        if guidePip != cue {
            guidePipExpires = phase == .verified ? now + .seconds(2) : nil
            guidePip = cue
        }
        return true
    }

    func isGuidePipCurrent(nearAXFrame frame: CGRect, revision: UUID, now: ContinuousClock.Instant) -> Bool {
        guard let cue = guidePip, cue.phase == .waitingForClick, guidePipAXFrame == frame else { return false }
        return elementRect(frame, revision: revision, now: now) == cue.target
    }

    func clearGuidePip(revision: UUID? = nil) {
        guard revision == nil || guidance?.revision == revision else { return }
        guidePipExpires = nil
        guidePipAXFrame = nil
        if guidePip != nil { guidePip = nil }
    }

    func elementRect(_ frame: CGRect, revision: UUID, now: ContinuousClock.Instant) -> CGRect? {
        guard verified, let guidance, guidance.revision == revision, now < guidance.expires,
              let display = placement.display, let windowFrame, let primaryTop,
              windowFrame.contains(frame) else { return nil }
        return display.axToDisplayLocal(frame, primaryTop: primaryTop)
    }

    func inkTextArea(beside element: CGRect, characters: Int, revision: UUID,
                     now: ContinuousClock.Instant) -> CGRect? {
        guard verified, let guidance, guidance.revision == revision, now < guidance.expires,
              let display = placement.display,
              let window = visibleLocalWindowRect(display: display)?.insetBy(dx: 8, dy: 8),
              window.width >= 48, window.height >= 24 else { return nil }
        let width = min(window.width, min(420, max(72, CGFloat(characters) * 16)))
        let lines = max(1, ceil(CGFloat(characters) * 16 / width))
        let height = min(window.height, lines * 40)
        let x = min(max(element.minX, window.minX), window.maxX - width)
        let y = min(max(element.midY - height / 2, window.minY), window.maxY - height)
        let candidates = [
            CGPoint(x: x, y: element.maxY + 10), CGPoint(x: x, y: element.minY - 10 - height),
            CGPoint(x: element.maxX + 10, y: y), CGPoint(x: element.minX - 10 - width, y: y),
        ]
        let size = CGSize(width: width, height: height)
        if let free = candidates.first(where: { window.contains(CGRect(origin: $0, size: size)) }) {
            return CGRect(origin: free, size: size)
        }
        // A pane that fills the window has no free side, so write inside its top corner.
        let inside = min(max(element.minY + 12, window.minY), window.maxY - height)
        return CGRect(origin: CGPoint(x: x, y: inside), size: size)
    }

    func elementPoint(_ point: CGPoint, revision: UUID, now: ContinuousClock.Instant) -> CGPoint? {
        guard verified, let guidance, guidance.revision == revision, now < guidance.expires,
              let display = placement.display, let windowFrame, let primaryTop,
              windowFrame.contains(point) else { return nil }
        return display.axPointToDisplayLocal(point, primaryTop: primaryTop)
    }

    private func visibleLocalWindowRect(display: OverlayDisplay) -> CGRect? {
        guard let windowFrame, let primaryTop,
              let cocoa = OverlayPlacement.cocoaFrame(windowFrame, primaryTop: primaryTop) else { return nil }
        let visible = cocoa.intersection(display.frame)
        guard !visible.isEmpty else { return nil }
        return CGRect(
            x: visible.minX - display.frame.minX,
            y: display.frame.maxY - visible.maxY,
            width: visible.width,
            height: visible.height
        )
    }

    func backingPixelPoint(
        _ pixelPoint: CGPoint,
        cropOriginPx: CGPoint = .zero,
        revision: UUID,
        now: ContinuousClock.Instant
    ) -> CGPoint? {
        guard verified, let guidance, guidance.revision == revision, now < guidance.expires,
              let display = placement.display,
              let localWindow = visibleLocalWindowRect(display: display),
              let localPoint = display.backingPixelPointToDisplayLocal(pixelPoint, cropOriginPx: cropOriginPx),
              localWindow.contains(localPoint) else { return nil }
        return localPoint
    }

    func backingPixelRect(
        _ pixelRect: CGRect,
        cropOriginPx: CGPoint = .zero,
        revision: UUID,
        now: ContinuousClock.Instant
    ) -> CGRect? {
        guard verified, let guidance, guidance.revision == revision, now < guidance.expires,
              let display = placement.display,
              let localWindow = visibleLocalWindowRect(display: display),
              let localRect = display.backingPixelsToDisplayLocal(pixelRect, cropOriginPx: cropOriginPx),
              localWindow.contains(localRect) else { return nil }
        return localRect
    }

    func annotationRect(_ unit: CGRect, revision: UUID, now: ContinuousClock.Instant) -> CGRect? {
        guard verified, let guidance, guidance.revision == revision, now < guidance.expires,
              unit.size.width > 0, unit.size.height > 0,
              CGRect(x: 0, y: 0, width: 1, height: 1).contains(unit),
              let display = placement.display, let window = visibleLocalWindowRect(display: display),
              let rect = placement.annotationRect(unit), window.contains(rect) else { return nil }
        return rect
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
        let expired = guidance.map { now >= $0.expires } == true
        if let guidePipExpires, now >= guidePipExpires { clearGuidePip() }
        let displayChanged = screensChanged || self.primaryTop != primaryTop || prior != placement
        let targetChanged = windowFrame != axWindow || windowIdentity != identity
        // Clear both the published copy and the producer's store. Otherwise
        // the next audio-level or status update would replay old screen points.
        if displayChanged || targetChanged || expired {
            let reason: GuidanceClearReason = expired ? .expired : (displayChanged ? .displayChanged : .targetInvalidated)
            revoke(reason: reason)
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

    @Published var annotations: [ScreenAnnotation] = [] {
        didSet { if oldValue != annotations { replyMarker = nil } }
    }
    @Published var spotlights: [GuidanceSpotlight] = []
    @Published var stepBadges: [GuidanceStepBadge] = []
    @Published private(set) var guidePip: GuidePipCue?
    var guideOutline: ((CGRect, String, CGSize) -> AnyView)?
    var guidePipPortrait: ((GuidePipPhase) -> AnyView)?
    @Published var pointer: ClickThroughPointer?
    @Published var topInset: CGFloat = 0
    @Published var companion = CompanionModel()
    @Published var showsCompanion = true
    @Published var pipCaption = PipAccessibleCaption(state: .waiting)
    @Published var showAccessibleCaptionBanner = false
    @Published var lastClearReason: GuidanceClearReason?
}

struct OverlayRootView: View {
    @ObservedObject var state: OverlayRenderState

    var body: some View {
        ZStack(alignment: .topLeading) {
            AnnotationOverlayView(
                annotations: state.annotations,
                spotlights: state.spotlights,
                stepBadges: state.stepBadges,
                pointer: state.pointer,
                pipCaption: state.pipCaption,
                showAccessibleCaptionBanner: state.showAccessibleCaptionBanner
            )
            if let cue = state.guidePip {
                if let outline = state.guideOutline, cue.phase == .waitingForClick {
                    GeometryReader { geometry in
                        outline(cue.target, cue.text, geometry.size)
                    }
                } else {
                    GuidePipView(cue: cue, portrait: state.guidePipPortrait)
                }
            }
            if state.showsCompanion && state.guidePip == nil {
                CompanionBuddyView(model: state.companion)
                    .padding(.top, state.topInset)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(state.pipCaption.accessibilityLabel)
        .accessibilityValue(state.pipCaption.caption)
    }
}
#endif
