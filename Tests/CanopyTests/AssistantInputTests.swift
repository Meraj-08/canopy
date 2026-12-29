import AppKit
import CanopyBrainClient
import SwiftUI
import Testing
@testable import Canopy

@MainActor
private final class ReplyReadyProbe {
    var trigger: (() -> Void)?
    var expansions = 0
}

// Hidden panels cannot receive mouse events. Check the configured SwiftUI
// action independently of the host's AppKit hit test.
private struct ReplyReadyStyle: PrimitiveButtonStyle {
    let probe: ReplyReadyProbe

    func makeBody(configuration: Configuration) -> some View {
        probe.trigger = { configuration.trigger() }
        return Button(configuration).buttonStyle(.plain)
    }
}

@MainActor
struct AssistantInputTests {
    @Test func replyReadyPillAcceptsHitsAndExpandsWithoutTakingFocus() throws {
        _ = NSApplication.shared
        let panel = AssistantPanel.makeHUDPanel()
        let editor = HUDEditor()
        let probe = ReplyReadyProbe()
        let session = LiveSessionController(foreground: { nil })
        let hud = CanopyHUD(liveSession: session, expanded: Binding(get: { false }, set: {
            if $0 { probe.expansions += 1 }
        }), openWorkspace: {}, openSettings: {}, editor: editor, hideAssistant: {},
            maximumCompactBubbleSize: nil)
        let content = hud.replyReadyPill
            .buttonStyle(ReplyReadyStyle(probe: probe))
            .frame(width: 380, height: 150, alignment: .bottom)
            .pipInput(editor)
        let host = AssistantHostingView(rootView: content)
        host.editor = editor
        panel.setContentSize(CGSize(width: 380, height: 150))
        panel.contentView = host
        defer {
            probe.trigger = nil
            panel.contentView = nil
        }
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let pill = try #require(editor.hitRegions.first)
        #expect(pill.minY > 57 && pill.width > 40 && pill.height > 10)
        func hit(_ x: CGFloat) -> NSView? {
            host.hitTest(host.convert(CGPoint(x: x, y: pill.midY), to: host.superview))
        }
        #expect(hit(pill.midX) != nil)
        #expect(pill.minX > 4 && hit(pill.minX - 4) == nil)
        #expect(pill.maxX + 4 < host.bounds.maxX && hit(pill.maxX + 4) == nil)
        let trigger = try #require(probe.trigger)
        trigger()
        #expect(probe.expansions == 1)
        #expect(!panel.canBecomeKey && !panel.isKeyWindow && !panel.isVisible)
    }

    @Test func compactArtworkRendersInShareableWindow() throws {
        _ = NSApplication.shared
        var frames = Set<Data>()
        for phase in [HUDActivity.idle, .working, .listening] {
            let panel = AssistantPanel.makeHUDPanel()
            panel.art.rootView = PipArtwork(phase: phase, level: nil, enlarged: false)
            let child = panel.artworkWindow
            child.setContentSize(CGSize(width: 72, height: 57))
            let view = try #require(child.contentView)
            view.layoutSubtreeIfNeeded()
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            frames.insert(try #require(image.representation(using: .png, properties: [:])))
            var opaque = 0
            for y in 0..<image.pixelsHigh {
                for x in 0..<image.pixelsWide {
                    if let color = image.colorAt(x: x, y: y), color.alphaComponent > 0.8 { opaque += 1 }
                }
            }
            let total = image.pixelsWide * image.pixelsHigh
            #expect(opaque > total / 4)
            #expect(opaque < total * 9 / 10)
            #expect(panel.sharingType == .none)
            #expect(child.sharingType == .readOnly)
            #expect(!child.isVisible)
        }
        #expect(frames.count == 3)
    }

    @Test func buttonsReceiveHostHitsWithoutSwallowingTransparentMargins() throws {
        _ = NSApplication.shared
        for expanded in [false, true] {
            let panel = AssistantPanel.makeHUDPanel()
            panel.allowsKey = expanded
            let editor = HUDEditor()
            editor.hovering = true
            editor.artwork = { [weak panel] in panel?.art.rootView = $0 }
            let button = PipButton(editor: editor, expanded: expanded, compactActivity: false,
                                   artwork: .init(phase: .idle, level: nil, enlarged: false),
                                   status: nil, toggle: {}, openSettings: {}, hide: {})
            let content = VStack(spacing: 13) {
                button
                Button("Stop", action: {}).buttonStyle(.plain)
                    .frame(width: 200, height: 50).pipRegion()
            }
            .frame(width: 240, height: 150, alignment: .top)
            .pipInput(editor)
            let host = AssistantHostingView(rootView: content)
            host.editor = editor
            panel.setContentSize(CGSize(width: 240, height: 150))
            panel.contentView = host
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            func hit(_ x: CGFloat, _ y: CGFloat) -> NSView? {
                host.hitTest(host.convert(CGPoint(x: x, y: y), to: host.superview))
            }
            let down = try #require(NSEvent.mouseEvent(with: .leftMouseDown,
                location: CGPoint(x: 100, y: 139), modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            let close = try #require(hit(100, 11))
            #expect(close.acceptsFirstMouse(for: down))
            #expect(hit(120, 28) != nil)
            #expect(hit(85, 1) == nil)
            #expect(hit(-1, 28) == nil)
            #expect(editor.hitRegions.contains { $0.contains(CGPoint(x: 120, y: 90)) })
            #expect(hit(120, 90) != nil)
            #expect(hit(2, 90) == nil)
            #expect(!panel.isVisible)
            #expect(panel.sharingType == .none)
            for decoration in [panel.artworkWindow, AssistantPanel.makeDecoration(level: .popUpMenu)] {
                #expect(decoration.sharingType == .readOnly)
                #expect(decoration.ignoresMouseEvents)
                #expect(!decoration.canBecomeKey)
                #expect(!decoration.isVisible)
            }
            panel.contentView = nil
        }
    }

    @Test func captureRejectsSelfEvenWithMatchingWindowIdentity() {
        let own = ProcessInfo.processInfo.processIdentifier
        let bounds = CGRect(x: 10, y: 20, width: 300, height: 200)
        func match(_ pid: pid_t, secure: Bool = false) -> Int? {
            let scope = WindowCaptureScope(pid: pid, bundle: "org.example.editor", windowID: 7, bounds: bounds)
            return scope.match([.init(pid: pid, bundle: scope.bundle, bounds: bounds, layer: 0,
                                      windowID: 7, hasSecureContent: secure)], filter: CapturePrivacyFilter())
        }
        #expect(match(own) == nil)
        #expect(match(own + 1) == 0)
        #expect(match(own + 1, secure: true) == nil)
    }
}
