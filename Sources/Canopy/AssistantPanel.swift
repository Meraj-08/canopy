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
        hide()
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

    func hide() {
        guard isVisible else { return }
        liveSession.setHUDVisible(false)
        isVisible = false
        focusPending = false
        state.expanded = false
        panel?.allowsKey = false
        panel?.orderOut(nil)
        panel?.contentView = nil
        host = nil
        panel = nil
        state.editor.panelDidHide()
        display = nil
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        globalMouseMonitor = nil
        localMouseMonitor = nil
    }

    private func show() {
        guard !isVisible else { return }
        if panel == nil { makePanel() }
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
        guard expanded != value, let panel else { return }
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
        if panel.frame != frame { panel.setFrame(frame, display: true) }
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
    @Published var maximumExpandedSize = CGSize(width: 446, height: 600)
    let editor = HUDEditor()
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
