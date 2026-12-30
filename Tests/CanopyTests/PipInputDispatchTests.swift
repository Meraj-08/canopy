import AppKit
import SwiftUI
import Testing
@testable import Canopy

/// Simulate AppKit's key status without ordering a window in or claiming system focus.
@MainActor
private final class HiddenInputPanel: AssistantPanel {
    var simulatedKey = false
    override var isKeyWindow: Bool { simulatedKey }
}

@MainActor
private final class FocusTarget: NSView {
    override var acceptsFirstResponder: Bool { true }
}

@MainActor
private final class ButtonProbe {
    var triggers: [String: () -> Void] = [:]
    #if DEBUG
    var stops: [RenderedStopControl.Control] = []
    #endif
}

/// Hidden panels do not deliver real mouse presses. Keep the plain button and
/// invoke SwiftUI's configured action separately from the AppKit hit tests.
private struct CaptureButtonStyle: PrimitiveButtonStyle {
    let probe: ButtonProbe

    func makeBody(configuration: Configuration) -> some View {
        let key = configuration.role == .destructive ? "stop" : "mic"
        probe.triggers[key] = { configuration.trigger() }
        return Button(configuration).buttonStyle(.plain)
    }
}

@MainActor
struct PipInputDispatchTests {
    @Test func onlyExpandedKeyPanelDispatchesZoomAndEscape() throws {
        _ = NSApplication.shared
        let panel = HiddenInputPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: false)
        let editor = HUDEditor()
        panel.editor = editor
        func key(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                          timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                          characters: characters, charactersIgnoringModifiers: characters,
                                          isARepeat: false, keyCode: code))
        }
        let larger = try key("=", 24, .command)
        panel.allowsKey = true
        _ = panel.performKeyEquivalent(with: larger)
        #expect(editor.textZoom.extraPoints == 0)
        panel.simulatedKey = true
        panel.allowsKey = false
        _ = panel.performKeyEquivalent(with: larger)
        #expect(editor.textZoom.extraPoints == 0)
        panel.allowsKey = true
        let field = FocusTarget()
        panel.contentView = field
        defer { panel.contentView = nil }
        try #require(panel.makeFirstResponder(field))
        try #require(panel.firstResponder === field)
        #expect(panel.performKeyEquivalent(with: larger))
        #expect(editor.textZoom.extraPoints == 2)
        let reset = try key("0", 29, .command)
        #expect(panel.performKeyEquivalent(with: reset))
        #expect(editor.textZoom.extraPoints == 0)
        #expect(panel.firstResponder === field)
        var dismissals = 0
        panel.dismiss = { dismissals += 1 }
        panel.sendEvent(try key("\u{1b}", 53, []))
        #expect(dismissals == 1)
        panel.simulatedKey = false
        #expect(!panel.isVisible)
    }

    @Test(arguments: [false, true], [false, true])
    func configuredSharingStopEndsOnlyTheRequestedMedia(expanded: Bool, microphone: Bool) throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let choice = VoiceChoice(defaults: defaults, environment: [:], helper: nil, listMicrophones: { [] })
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: ConversationStore(inMemory: true), voiceChoice: choice)
        // Request flags only. No microphone, window stream or connection is opened.
        session.screenCaptureEnabled = true
        session.micEnabled = microphone
        let generation = session.screenGeneration
        let editor = HUDEditor()
        for _ in 0..<4 { editor.textZoom.apply(.larger) }
        var hud = CanopyHUD(liveSession: session, expanded: .constant(expanded), openWorkspace: {},
                            openSettings: {}, editor: editor, hideAssistant: {})
        hud.activeAppBundle = { nil }
        let title = try #require(session.hudPresentation().startupAwareTitle)
        let pill = hud.capturePill(title: title)
        let expected = microphone ? "End live session" : "Stop sharing"
        #expect(pill.stopLabel == expected)
        #expect(pill.endVoice == nil)
        let probe = ButtonProbe()
        defer { probe.triggers.removeAll() }
        #if DEBUG
        // Render the full HUD first. A button mounted alone cannot reveal clipping
        // or an input region lost when the surrounding layout changes.
        let fullHUD = hud.defaultAppStorage(defaults)
            .onPreferenceChange(RenderedStopControl.self) { controls in
                MainActor.assumeIsolated { probe.stops = controls }
            }
        let fullPanel = AssistantPanel.makeHUDPanel()
        fullPanel.editor = editor
        let fullHost = AssistantHostingView(rootView: fullHUD)
        fullHost.editor = editor
        fullPanel.contentView = fullHost
        defer { fullPanel.contentView = nil }
        fullHost.layoutSubtreeIfNeeded()
        fullPanel.setContentSize(fullHost.fittingSize)
        fullHost.layoutSubtreeIfNeeded()
        let image = try #require(fullHost.bitmapImageRepForCachingDisplay(in: fullHost.bounds))
        fullHost.cacheDisplay(in: fullHost.bounds, to: image)
        try #require(probe.stops.count == 1)
        let rendered = try #require(probe.stops.first)
        #expect(rendered.label == (expanded ? Text(verbatim: expected) : nil))
        let rect = rendered.frame
        try #require(!rect.isEmpty)
        try #require(fullHost.bounds.contains(rect), "Stop \(rect) outside HUD \(fullHost.bounds)")
        #expect(editor.textZoom.extraPoints == 8)
        for fraction in [0.25, 0.5, 0.75] {
            let point = CGPoint(x: rect.minX + fraction * rect.width, y: rect.midY)
            #expect(editor.hitRegions.contains { $0.contains(point) })
            #expect(fullHost.hitTest(fullHost.convert(point, to: fullHost.superview)) != nil)
        }
        #expect(!fullPanel.isVisible && !fullPanel.isKeyWindow)
        #endif
        // Invoke the configured action separately because the panel stays hidden.
        let style = CaptureButtonStyle(probe: probe)
        let control = expanded ? AnyView(hud.expandedStopButton.buttonStyle(style))
                               : AnyView(hud.compactStopButton.buttonStyle(style))
        let panel = AssistantPanel.makeHUDPanel()
        let host = AssistantHostingView(rootView: control)
        panel.contentView = host
        defer { panel.contentView = nil }
        panel.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let stop = try #require(probe.triggers["stop"])
        stop()
        #expect(!session.screenCaptureEnabled && !session.micEnabled)
        stop()
        #expect(session.screenGeneration == generation + 1)
        #expect(!panel.isVisible && !panel.isKeyWindow)
    }

    @Test(arguments: [false, true])
    func maximumZoomKeepsCaptureControlsInsideHost(twoControls: Bool) throws {
        _ = NSApplication.shared
        let panel = AssistantPanel.makeHUDPanel()
        let editor = HUDEditor()
        for _ in 0..<4 { editor.textZoom.apply(.larger) }
        panel.editor = editor
        let probe = ButtonProbe()
        defer { probe.triggers.removeAll() }
        var actions: [String] = []
        let content = VStack(spacing: 2) {
            Color.clear.frame(width: 72, height: 57)
            PipCapturePill(title: twoControls ? "Working · Mic on · Window capture active" : "Window capture requested",
                           zoom: editor.textZoom, stopLabel: twoControls ? "Stop task" : "Stop sharing",
                           stop: { actions.append("stop") }, endVoice: twoControls ? { actions.append("mic") } : nil)
                .buttonStyle(CaptureButtonStyle(probe: probe))
                .padding(.top, -11)
        }
        .frame(width: 244)
        .pipInput(editor)
        let host = AssistantHostingView(rootView: content)
        host.editor = editor
        panel.contentView = host
        defer { panel.contentView = nil }
        panel.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let stop = try #require(editor.hitRegions.max(by: { $0.midX < $1.midX }))
        #expect(stop.width >= 27 && stop.height >= 27)
        #expect(host.bounds.contains(stop))
        func checkControl(_ rect: CGRect, action: String) throws {
            for offset in [CGPoint.zero, CGPoint(x: -10, y: 0), CGPoint(x: 10, y: 0),
                           CGPoint(x: 0, y: -10), CGPoint(x: 0, y: 10)] {
                let point = CGPoint(x: rect.midX + offset.x, y: rect.midY + offset.y)
                #expect(host.hitTest(host.convert(point, to: host.superview)) != nil)
            }
            actions.removeAll()
            let trigger = try #require(probe.triggers[action])
            trigger()
            #expect(actions == [action])
        }
        try checkControl(stop, action: "stop")
        if twoControls {
            let mic = try #require(editor.hitRegions.min(by: { $0.midX < $1.midX }))
            #expect(mic.width >= 26 && mic.height >= 27 && mic.maxX <= stop.minX)
            #expect(host.bounds.contains(mic))
            try checkControl(mic, action: "mic")
        }
        #expect(!panel.isVisible && !panel.isKeyWindow)
    }
}
