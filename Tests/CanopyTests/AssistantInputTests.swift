import AppKit
import CanopyBrainClient
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct AssistantInputTests {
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
                                   status: nil, toggle: {}, openSetup: {}, hide: {})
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
