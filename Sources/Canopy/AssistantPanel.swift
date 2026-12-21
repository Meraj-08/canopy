import AppKit
import SwiftUI

@MainActor
final class AssistantPanelController: NSObject, ObservableObject {
    @Published private(set) var isVisible = false
    private let state = AssistantPanelState()
    private var expanded: Bool { state.expanded }

    private let liveSession: LiveSessionController
    private let openWorkspace: () -> Void
    private let openSetup: () -> Void
    private let openSettings: () -> Void
    private var panel: AssistantPanel?
    private var host: AssistantHostingView?
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var layoutPending = false
    private var focusPending = false
    private var display: NSScreen?
    private var motionTask: Task<Void, Never>?
    private var pose = HUDTransition.Pose.rest
    private var revealPending = false
    private var restingFrame = NSRect.zero
    private var downwardRoom: CGFloat = 60

    init(liveSession: LiveSessionController, openWorkspace: @escaping () -> Void,
         openSetup: @escaping () -> Void, openSettings: @escaping () -> Void) {
        self.liveSession = liveSession
        self.openWorkspace = openWorkspace
        self.openSetup = openSetup
        self.openSettings = openSettings
    }

    func start() {
        NotificationCenter.default.addObserver(self, selector: #selector(displaysChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displaysChanged(_:)),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        showCompact()
    }

    func stop() {
        hide(animated: false)
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func showCompact() {
        show()
        setExpanded(false)
        followPointer()
        scheduleLayout()
    }

    func toggle() {
        show()
        setExpanded(!expanded)
    }

    func showExpanded() {
        show()
        setExpanded(true)
    }

    func hide(animated: Bool = true) {
        guard isVisible else {
            if !animated { finishHiding() }
            return
        }
        liveSession.setHUDVisible(false)
        isVisible = false
        focusPending = false
        revealPending = false
        state.expanded = false
        panel?.allowsKey = false
        state.editor.panelDidHide()
        display = nil
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        globalMouseMonitor = nil
        localMouseMonitor = nil

        guard animated, !reduceMotion, let panel, panel.isVisible else {
            finishHiding()
            return
        }
        panel.ignoresMouseEvents = true
        let top = restingFrame.maxY
        var start = pose
        start.offset = top - panel.frame.maxY
        let center = panel.frame.midX
        if panel.isKeyWindow { panel.orderOut(nil) }
        // Release the live controls and private content before presenting the exit.
        let exit = NSHostingView(rootView: AssistantExitPip(state: state))
        host = nil
        panel.contentView = exit
        let frame = NSRect(x: center - 36, y: top - 57, width: 72, height: 57)
        apply(start, to: frame)
        if !panel.isVisible { panel.orderFrontRegardless() }
        animate(.dismiss, from: start) { [weak self] next in
            self?.apply(next, to: frame)
        }
    }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private func finishHiding() {
        motionTask?.cancel()
        motionTask = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        host = nil
        panel = nil
        pose = .rest
    }

    private func apply(_ next: HUDTransition.Pose, to frame: NSRect, downwardRoom: CGFloat = 60) {
        pose = next
        panel?.alphaValue = next.opacity
        let projected = next.windowFrame(at: frame, downwardRoom: downwardRoom)
        if let panel, panel.frame != projected { panel.setFrame(projected, display: true) }
        if state.scale != next.scale { state.scale = next.scale }
    }

    private func animate(_ direction: HUDTransition.Direction, from start: HUDTransition.Pose,
                         update: @escaping @MainActor (HUDTransition.Pose) -> Void) {
        motionTask?.cancel()
        let transition = HUDTransition(direction: direction, start: start)
        motionTask = Task { [weak self] in
            let completed = await transition.play(reduceMotion: { self?.reduceMotion ?? true }, update: update)
            guard completed, let self else { return }
            self.motionTask = nil
            if direction == .dismiss { self.finishHiding() }
        }
    }

    private func show() {
        guard !isVisible else { return }
        let returning = panel != nil
        let start = returning ? pose : .arrival
        finishHiding()
        makePanel()
        pose = reduceMotion ? .rest : start
        revealPending = !reduceMotion
        liveSession.setHUDVisible(true)
        isVisible = true
        display = pointerDisplay()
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
        panel.dismiss = { [weak self] in self?.setExpanded(false) }

        let host = AssistantHostingView(rootView: makeHUD())
        host.sizingOptions = [.intrinsicContentSize]
        host.sizeChanged = { [weak self] in self?.scheduleLayout() }
        panel.contentView = host
        self.host = host
        self.panel = panel
    }

    fileprivate func setExpanded(_ value: Bool) {
        guard isVisible, expanded != value, let panel else { return }
        if value { display = pointerDisplay() }
        // Establish key status before SwiftUI applies the composer's FocusState.
        panel.allowsKey = value
        if value, panel.isVisible {
            panel.makeKey()
        } else if panel.isKeyWindow {
            // Ordering out releases AppKit's nonactivating keyboard focus claim.
            panel.orderOut(nil)
        }
        focusPending = value && !panel.isKeyWindow
        state.expanded = value
        // Reorder in this turn so focus release does not blink out the compact Pip.
        layout()
        scheduleLayout()
    }

    private func makeHUD() -> AssistantHUDHost {
        AssistantHUDHost(state: state, setExpanded: { [weak self] in self?.setExpanded($0) },
                         liveSession: liveSession, openWorkspace: { [weak self] in
            self?.setExpanded(false)
            self?.openWorkspace()
        }, openSetup: openSetup, openSettings: openSettings, hideAssistant: { [weak self] in self?.hide() })
    }

    @objc private func displaysChanged(_ notification: Notification) {
        display = pointerDisplay()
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
        guard isVisible, let panel, let host, let screen = display ?? pointerDisplay() else { return }
        let available = AssistantPlacement.availableSize(
            display: screen.frame, visible: screen.visibleFrame, safeTopInset: screen.safeAreaInsets.top
        )
        if state.maximumExpandedSize != available { state.maximumExpandedSize = available }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        guard size.width > 0, size.height > 0 else { return }
        let frame = AssistantPlacement.frame(
            size: size, display: screen.frame, visible: screen.visibleFrame,
            safeTopInset: screen.safeAreaInsets.top
        )
        restingFrame = frame
        downwardRoom = frame.minY - screen.visibleFrame.minY
        apply(pose, to: frame, downwardRoom: downwardRoom)
        if revealPending {
            revealPending = false
            animate(.reveal, from: pose) { [weak self] next in
                guard let self, self.isVisible else { return }
                self.apply(next, to: self.restingFrame, downwardRoom: self.downwardRoom)
            }
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
        if focusPending {
            focusPending = false
            panel.makeKey()
        }
    }
}

@MainActor
private final class AssistantPanelState: ObservableObject {
    @Published var expanded = false
    @Published var scale: CGFloat = 1
    @Published var maximumExpandedSize = CGSize(width: 446, height: 600)
    let editor = HUDEditor()
}

private struct AssistantExitPip: View {
    @ObservedObject var state: AssistantPanelState

    var body: some View {
        CanopyHUDCloud(activity: .idle)
            .frame(width: 72, height: 57)
            .scaleEffect(state.scale)
            .accessibilityHidden(true)
    }
}

private struct AssistantHUDHost: View {
    @ObservedObject var state: AssistantPanelState
    var setExpanded: @MainActor @Sendable (Bool) -> Void
    var liveSession: LiveSessionController
    var openWorkspace: () -> Void
    var openSetup: () -> Void
    var openSettings: () -> Void
    var hideAssistant: () -> Void

    var body: some View {
        // Swift 6.1 crashes in IRGen when the isolated setter is passed directly.
        CanopyHUD(liveSession: liveSession, expanded: Binding(
            get: { state.expanded }, set: { setExpanded($0) }
        ), openWorkspace: openWorkspace, openSettings: openSettings, editor: state.editor,
           hideAssistant: hideAssistant, openSetup: openSetup, maximumExpandedSize: state.maximumExpandedSize)
        .scaleEffect(state.scale)
    }
}

@MainActor
private final class AssistantHostingView: NSHostingView<AssistantHUDHost> {
    var sizeChanged: (() -> Void)?

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        sizeChanged?()
    }
}

@MainActor
private final class AssistantPanel: NSPanel {
    var allowsKey = false
    var dismiss: (() -> Void)?
    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if isKeyWindow, event.type == .keyDown, event.keyCode == 53,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            dismiss?()
            return
        }
        super.sendEvent(event)
    }
}
