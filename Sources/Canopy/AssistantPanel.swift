import AppKit
import CanopyOverlay
import Combine
import SwiftUI

@MainActor
final class AssistantPanelController: NSObject, ObservableObject {
    @Published private(set) var isVisible = false
    private let state = AssistantPanelState()
    private var expanded: Bool { state.expanded }

    private let liveSession: LiveSessionController
    private let openWorkspace: () -> Void
    private let openHistory: () -> Void
    private let openSettings: () -> Void
    private let requestLaunchListening: () -> Void
    private var panel: AssistantPanel?
    private var host: AssistantHostingView<AssistantHUDHost>?
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var layoutPending = false
    private var focusPending = PipFocusRequest()
    private var display: NSScreen?
    private var motionTask: Task<Void, Never>?
    private var flightPanel: AssistantFlightPanel?
    private let flightAppearance = AssistantFlightAppearance()
    private var flightPose: AssistantDockFlight.Pose?
    private var flightDestination: AssistantDockFlight.Pose?
    private var revealPending = false
    private var revealing = false
    private var dockLayout: AssistantDockTarget.Layout?
    private var reopenHint: CGPoint?
    private var exactDockCenter: (point: CGPoint, observed: ContinuousClock.Instant)?
    private var dockLookup: Task<Void, Never>?
    private var lastDockOrigin: CGPoint?
    private var conversationTargetObservation: AnyCancellable?

    init(liveSession: LiveSessionController, openWorkspace: @escaping () -> Void,
         openHistory: @escaping () -> Void,
         openSettings: @escaping () -> Void, requestLaunchListening: @escaping () -> Void = {}) {
        self.liveSession = liveSession
        self.openWorkspace = openWorkspace
        self.openHistory = openHistory
        self.openSettings = openSettings
        self.requestLaunchListening = requestLaunchListening
    }

    func start() {
        liveSession.agentCursor.cloudCenter = { [weak self] in
            guard let self, self.isVisible, !self.revealing, let panel = self.panel,
                  panel.isVisible, panel.isOnActiveSpace else { return nil }
            return self.pipPose(in: panel.frame).center
        }
        liveSession.agentCursor.withdrawalTarget = { [weak liveSession] in
            liveSession?.pointerWithdrawalTarget()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(displaysChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displaysChanged(_:)),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        showCompact()
    }

    func stop() {
        hide(animated: false)
        dockLookup?.cancel()
        dockLookup = nil
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func showCompact() {
        show()
        setExpanded(false)
        followPointer()
        scheduleLayout()
    }

    func activate(deliberateReopen: Bool = false) {
        let revealing = !isVisible
        if revealing { showCompact() }
        if revealing || deliberateReopen { requestLaunchListening() }
    }

    func showExpanded() {
        show()
        setExpanded(true)
    }

    func rememberDockReopen(at point: CGPoint) {
        let layout = refreshDockLayout()
        if layout.containsDockPoint(point, near: point) { reopenHint = point }
    }

    func hide(animated: Bool = true) {
        guard isVisible else {
            if !animated { finishFlight() }
            return
        }
        let start = flightPose ?? panel.flatMap { $0.isVisible ? pipPose(in: $0.frame) : nil }
        liveSession.setHUDVisible(false)
        liveSession.responseTiming.registerPresentationWindow(nil, for: .assistantPanel)
        isVisible = false
        focusPending = PipFocusRequest()
        revealPending = false
        panel?.allowsKey = false
        panel?.dismissHUD()
        panel?.contentView = nil
        host = nil
        panel = nil
        state.expanded = false
        state.editor.panelDidHide()
        conversationTargetObservation = nil
        display = nil
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        globalMouseMonitor = nil
        localMouseMonitor = nil

        guard animated, !reduceMotion, let start, let target = dockPose(near: start.center) else {
            finishFlight()
            return
        }
        lastDockOrigin = start.center
        fly(from: start, to: target, revealing: false)
    }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private func pipPose(in frame: CGRect) -> AssistantDockFlight.Pose {
        .init(center: CGPoint(x: frame.midX, y: frame.maxY - 28.5), scale: 1)
    }

    private func refreshDockLayout() -> AssistantDockTarget.Layout {
        let layout = AssistantDockTarget.Layout.current()
        if dockLayout != layout {
            if dockLayout != nil { reopenHint = nil }
            exactDockCenter = nil
            dockLayout = layout
        }
        return layout
    }

    private func dockPose(near origin: CGPoint) -> AssistantDockFlight.Pose? {
        let layout = refreshDockLayout()
        requestDockLookup(layout)
        let exact = exactDockCenter.flatMap { $0.observed.duration(to: .now) < .seconds(2) ? $0.point : nil }
        guard let target = exact ?? reopenHint ?? layout.fallback(near: origin) else { return nil }
        return .init(center: target, scale: 0.22)
    }

    private func requestDockLookup(_ layout: AssistantDockTarget.Layout) {
        guard dockLookup == nil, let pid = layout.dockPID,
              let bundleID = Bundle.main.bundleIdentifier else { return }
        let url = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        let name = (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        dockLookup = Task { [weak self] in
            let frame = await Task.detached(priority: .userInitiated) {
                AssistantDockTarget.accessibilityFrame(dockPID: pid, ownURL: url, bundleID: bundleID, name: name)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.dockLookup = nil
            guard self.dockLayout == layout, let frame,
                  let center = layout.appKitCenter(of: frame) else { return }
            self.exactDockCenter = (center, .now)
            let destination = AssistantDockFlight.Pose(center: center, scale: 0.22)
            if !self.isVisible, let current = self.flightPose, self.flightDestination != destination {
                self.fly(from: current, to: destination, revealing: false)
            }
        }
    }

    private func finishFlight() {
        motionTask?.cancel()
        motionTask = nil
        flightPanel?.orderOut(nil)
        flightPanel = nil
        flightPose = nil
        flightDestination = nil
        revealing = false
    }

    private func fly(from start: AssistantDockFlight.Pose, to end: AssistantDockFlight.Pose, revealing: Bool) {
        motionTask?.cancel()
        self.revealing = revealing
        flightDestination = end
        let window = flightPanel ?? makeFlightPanel()
        flightPanel = window
        applyFlightPose(start, to: window)
        if !window.isVisible { window.orderFrontRegardless() }

        let flight = AssistantDockFlight(start: start, end: end, revealing: revealing)
        motionTask = Task { [weak self, weak window] in
            let completed = await flight.play(reduceMotion: { self?.reduceMotion ?? true }) { next in
                guard let self, let window else { return }
                self.applyFlightPose(next, to: window)
            }
            guard completed, !Task.isCancelled, let self else { return }
            self.finishFlight()
            if revealing { self.layout() }
        }
    }

    private func makeFlightPanel() -> AssistantFlightPanel {
        let window = AssistantPanel.makeDecoration(level: .popUpMenu)
        window.contentView = NSHostingView(rootView: AssistantFlightPip(appearance: flightAppearance))
        return window
    }

    private func applyFlightPose(_ pose: AssistantDockFlight.Pose, to panel: AssistantFlightPanel) {
        flightPose = pose
        flightAppearance.scale = pose.scale
        panel.setFrame(pose.frame, display: true)
    }

    private func show() {
        guard !isVisible else { return }
        motionTask?.cancel()
        if reduceMotion { finishFlight() }
        makePanel()
        revealPending = !reduceMotion
        liveSession.setHUDVisible(true)
        isVisible = true
        display = pointerDisplay()
        conversationTargetObservation = liveSession.overlayController.$conversationTargetFrame
            .map { _ in () }
            .merge(with: liveSession.overlayController.conversationMarkerChanges)
            .sink { [weak self] _ in self?.scheduleLayout() }
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] event in
            MainActor.assumeIsolated {
                if event.type != .mouseMoved { self?.setExpanded(false) }
                self?.followPointer()
            }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            self?.followPointer()
            return event
        }
        scheduleLayout()
    }

    private func makePanel() {
        let panel = AssistantPanel.makeHUDPanel()
        panel.editor = state.editor
        panel.dismiss = { [weak self] in
            // Active sessions own double Escape. Do not hide their Stop control on the first press.
            guard let self, !self.liveSession.pipNeedsSessionStop,
                  !self.liveSession.reviewedVoice.isActive else { return }
            self.setExpanded(false)
        }

        state.editor.artwork = { [weak panel] in panel?.art.rootView = $0 }
        let host = AssistantHostingView(rootView: makeHUD())
        host.editor = state.editor
        host.sizingOptions = [.intrinsicContentSize]
        host.sizeChanged = { [weak self] in self?.scheduleLayout() }
        panel.contentView = host
        self.host = host
        self.panel = panel
        liveSession.responseTiming.registerPresentationWindow(panel, for: .assistantPanel)
    }

    fileprivate func setExpanded(_ value: Bool) {
        guard isVisible, let panel else { return }
        guard expanded != value else {
            if value { liveSession.bringPendingReviewForward() }
            return
        }
        if value {
            liveSession.revalidatePipSuggestion()
            display = pointerDisplay()
        }
        // Establish key status before SwiftUI applies the composer's FocusState.
        panel.allowsKey = value
        if value, panel.isVisible && !revealing && liveSession.pendingApproval == nil {
            panel.makeKey()
        } else if panel.isKeyWindow {
            // Ordering out releases AppKit's nonactivating keyboard focus claim.
            panel.dismissHUD()
        }
        focusPending = PipFocusRequest(requested: value && !panel.isKeyWindow && liveSession.pendingApproval == nil)
        state.expanded = value
        // Reorder in this turn so focus release does not blink out the compact Pip.
        layout()
        if value { liveSession.bringPendingReviewForward() }
        scheduleLayout()
    }

    private func makeHUD() -> AssistantHUDHost {
        AssistantHUDHost(state: state, setExpanded: { [weak self] in self?.setExpanded($0) },
                         liveSession: liveSession, openWorkspace: { [weak self] in
            self?.setExpanded(false)
            self?.openWorkspace()
        }, openHistory: { [weak self] in
            self?.setExpanded(false)
            self?.openHistory()
        }, openSettings: openSettings, hideAssistant: { [weak self] in self?.hide() },
           compactReplyGeometryChanged: { [weak self] in self?.scheduleLayout() })
    }

    @objc private func displaysChanged(_ notification: Notification) {
        display = pointerDisplay()
        reopenHint = nil
        exactDockCenter = nil
        dockLayout = nil
        if !isVisible { finishFlight() }
        scheduleLayout()
    }

    private func pointerDisplay() -> NSScreen? {
        let pointer = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main
    }

    private func followPointer() {
        guard isVisible, !expanded, let next = pointerDisplay(), next != display else { return }
        display = next
        scheduleLayout()
    }

    private func scheduleLayout() {
        guard isVisible, !layoutPending else { return }
        layoutPending = true
        DispatchQueue.main.async { [weak self] in
            self?.layoutPending = false
            self?.layout()
        }
    }

    private func layout() {
        guard isVisible, let panel, let host else { return }
        guard let fallback = display ?? pointerDisplay() else {
            finishFlight()
            panel.dismissHUD()
            return
        }
        let reply = expanded ? nil : liveSession.compactConversationBubble(dismissed: state.editor.dismissedReply)
        let targetSource = reply == nil ? .none : liveSession.conversationBubbleTargetSource
        if state.tracksPassiveReplyTarget != targetSource.tracksPassively {
            state.tracksPassiveReplyTarget = targetSource.tracksPassively
        }
        let layout = reply.map {
            compactBubbleLayout(on: fallback, targetSource: targetSource,
                                reference: liveSession.replyReference(for: $0.id))
        }
        let screen = layout?.screen ?? AssistantPlacement.Screen(fallback)
        let available = screen.available
        if state.maximumExpandedSize != available { state.maximumExpandedSize = available }
        let bubblePlacement = layout?.bubble
        let bubbleSize = bubblePlacement?.bubbleSize(readingFullAnswer: reply?.id == state.editor.expandedReply)
        if state.maximumCompactBubbleSize != bubbleSize { state.maximumCompactBubbleSize = bubbleSize }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
        let bubbleFrame = bubblePlacement?.panelFrame(size: size)
        let frame = bubbleFrame ?? AssistantPlacement.frame(
            size: size, display: screen.frame, visible: screen.visible, safeTopInset: screen.safeTop
        )
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        let end = pipPose(in: frame)
        if revealPending {
            revealPending = false
            if !reduceMotion, let start = flightPose ?? dockPose(near: lastDockOrigin ?? end.center) {
                fly(from: start, to: end, revealing: true)
                return
            }
            finishFlight()
        }
        if revealing {
            if reduceMotion { finishFlight() }
            else {
                if flightDestination != end, let start = flightPose { fly(from: start, to: end, revealing: true) }
                return
            }
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
        panel.placeArtwork()
        if focusPending.consume(reviewPending: liveSession.pendingApproval != nil) {
            panel.makeKey()
        }
    }

    private func compactBubbleLayout(on fallback: NSScreen, targetSource: ConversationBubbleTargetSource,
                                     reference: CGRect?)
        -> (screen: AssistantPlacement.Screen, bubble: ConversationBubblePlacement?) {
        let screens = NSScreen.screens
        let target = targetSource.frame(primaryTop: screens.first?.frame.maxY) {
            liveSession.conversationBubbleTargetAXFrame
        }
        return AssistantPlacement.replyLayout(fallback: .init(fallback), screens: screens.map { .init($0) },
                                              window: target, reference: reference)
    }
}

private extension AssistantPlacement.Screen {
    @MainActor init(_ screen: NSScreen) {
        self.init(frame: screen.frame, visible: screen.visibleFrame, safeTop: screen.safeAreaInsets.top)
    }
}

@MainActor
private final class AssistantPanelState: ObservableObject {
    @Published var expanded = false
    @Published var maximumExpandedSize = CGSize(width: 446, height: 600)
    @Published var maximumCompactBubbleSize: CGSize?
    @Published var tracksPassiveReplyTarget = false
    let editor = HUDEditor()
}

@MainActor
private final class AssistantFlightAppearance: ObservableObject {
    @Published var scale: CGFloat = 1
}

private struct AssistantFlightPip: View {
    @ObservedObject var appearance: AssistantFlightAppearance

    var body: some View {
        CanopyHUDCloud(activity: .idle)
            .frame(width: 72, height: 57)
            .scaleEffect(appearance.scale)
            .accessibilityHidden(true)
    }
}

private struct AssistantHUDHost: View {
    @ObservedObject var state: AssistantPanelState
    var setExpanded: @MainActor @Sendable (Bool) -> Void
    var liveSession: LiveSessionController
    var openWorkspace: () -> Void
    var openHistory: () -> Void
    var openSettings: () -> Void
    var hideAssistant: () -> Void
    var compactReplyGeometryChanged: () -> Void

    var body: some View {
        // Swift 6.1 crashes in IRGen when the isolated setter is passed directly.
        CanopyHUD(liveSession: liveSession, expanded: Binding(
            get: { state.expanded }, set: { setExpanded($0) }
        ), openWorkspace: openWorkspace, openSettings: openSettings, editor: state.editor,
           hideAssistant: hideAssistant,
           maximumExpandedSize: state.maximumExpandedSize,
           maximumCompactBubbleSize: state.maximumCompactBubbleSize,
           tracksPassiveReplyTarget: state.tracksPassiveReplyTarget, openHistory: openHistory,
           compactReplyGeometryChanged: compactReplyGeometryChanged)
    }
}

@MainActor
final class AssistantHostingView<Content: View>: NSHostingView<Content> {
    weak var editor: HUDEditor?
    var sizeChanged: (() -> Void)?

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        sizeChanged?()
    }

    /// Empty parts of the panel, including the corners outside its shape, do not take the click.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        // SwiftUI buttons often have no AppKit subview. Preserve the hosting
        // view itself over controls, but leave the surrounding desktop alone.
        guard hit === self, let editor else { return hit }
        let local = convert(point, from: superview)
        if editor.hitRegions.contains(where: { $0.contains(local) }) { return self }
        let cloud = CGRect(x: bounds.midX - 33.6, y: 3.3, width: 67.2, height: 50.4)
        if CloudOutline().path(in: cloud).contains(local) { return self }
        let close = CGRect(x: bounds.midX - 31, y: 0, width: 22, height: 22)
        guard editor.showsHideButton(expanded: (window as? AssistantPanel)?.allowsKey == true),
              CGPath(ellipseIn: close, transform: nil).contains(local) else { return nil }
        return self
    }
}

@MainActor
class AssistantPanel: NSPanel {
    static func makeHUDPanel() -> AssistantPanel {
        let panel = AssistantPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.title = "Canopy Assistant"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.isMovable = false
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isRestorable = false
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .ignoresCycle]
        return panel
    }

    static func makeDecoration(level: NSWindow.Level) -> AssistantFlightPanel {
        let window = AssistantFlightPanel(contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.isRestorable = false
        window.sharingType = .readOnly
        window.ignoresMouseEvents = true
        window.animationBehavior = .none
        window.level = level
        window.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .ignoresCycle]
        return window
    }

    // Only the artwork is shared. The HUD holds replies, approvals and typed input.
    let art = NSHostingView(rootView: PipArtwork(phase: .idle, level: nil, enlarged: false))
    lazy var artworkWindow: AssistantFlightPanel = {
        let child = Self.makeDecoration(level: .floating)
        child.contentView = art
        return child
    }()

    func placeArtwork() {
        let target = CGRect(x: frame.midX - 36, y: frame.maxY - 57, width: 72, height: 57)
        if artworkWindow.frame != target { artworkWindow.setFrame(target, display: true) }
        if artworkWindow.parent == nil { addChildWindow(artworkWindow, ordered: .below) }
    }

    func dismissHUD() {
        if artworkWindow.parent === self {
            removeChildWindow(artworkWindow)
            artworkWindow.orderOut(nil)
        }
        orderOut(nil)
    }

    weak var editor: HUDEditor?
    var allowsKey = false
    var dismiss: (() -> Void)?
    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isKeyWindow, allowsKey, event.type == .keyDown, let editor,
           let action = PipTextZoom.shortcut(event.charactersIgnoringModifiers, modifiers: event.modifierFlags) {
            editor.textZoom.apply(action)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if isKeyWindow, event.type == .keyDown, event.keyCode == 53,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            dismiss?()
            return
        }
        // Keep native SwiftUI button tracking, including keyboard and VoiceOver.
        // A drag that returns to its starting control must not hide or expand Pip.
        switch event.type {
        case .leftMouseDown: editor?.cloudPress.begin(convertPoint(toScreen: event.locationInWindow))
        case .leftMouseDragged, .leftMouseUp:
            editor?.cloudPress.move(convertPoint(toScreen: event.locationInWindow))
        default: break
        }
        defer { if event.type == .leftMouseUp { editor?.cloudPress = PipPress() } }
        super.sendEvent(event)
    }
}

struct PipPress {
    private var origin: CGPoint?
    private(set) var dragged = false

    mutating func begin(_ point: CGPoint) {
        origin = point
        dragged = false
    }

    mutating func move(_ point: CGPoint) {
        guard let origin else { return }
        if hypot(point.x - origin.x, point.y - origin.y) >= 5 { dragged = true }
    }
}

// Layout also runs on passive status changes. Only explicit expansion can request focus.
struct PipFocusRequest {
    private var pending: Bool

    init(requested: Bool = false) { pending = requested }

    mutating func consume(reviewPending: Bool) -> Bool {
        defer { pending = false }
        return pending && !reviewPending
    }
}
