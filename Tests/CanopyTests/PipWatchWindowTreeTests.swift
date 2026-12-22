import AppKit
import ApplicationServices
import Testing
@testable import Canopy

/// Runs the real reader over windows this process creates. Reading its own tree needs no
/// permission. The foreground and trust checks in `sample()` are not exercised here.
@MainActor
@Suite(.serialized, .enabled(if: NSScreen.main != nil))
struct PipWatchWindowTreeTests {
    /// AppKit does not let a title-bar button's children be changed, so other trees are reported whole.
    private final class TreeWindow: NSWindow {
        var tree: [Any]?
        var ownZoom: Any?
        override func accessibilityChildren() -> [Any]? { tree ?? super.accessibilityChildren() }
        override func accessibilityZoomButton() -> Any? { ownZoom ?? super.accessibilityZoomButton() }
    }

    /// The process answers accessibility queries only after launch has finished.
    private static let launched: Void = {
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.finishLaunching()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    }()

    private func attribute(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success ? value : nil
    }

    private func children(_ node: AXUIElement) -> [AXUIElement] {
        attribute(node, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    private func open(fullScreen: Bool = false) throws -> (TreeWindow, AXUIElement) {
        _ = Self.launched
        let window = TreeWindow(contentRect: NSRect(x: 120, y: 120, width: 360, height: 120),
                                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Watch tree \(UUID().uuidString)"
        // Accessibility lists only windows on the Space in front.
        window.collectionBehavior = [.canJoinAllSpaces, fullScreen ? .fullScreenPrimary : .fullScreenAuxiliary]
        window.orderBack(nil)
        // The window server lists a new window a little later, longest for the first one.
        let app = AXUIElementCreateApplication(getpid())
        var found: AXUIElement?
        for _ in 0..<50 where found == nil {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
            found = windows.first { attribute($0, kAXTitleAttribute) as? String == window.title }
        }
        return (window, try #require(found))
    }

    private func read(_ window: AXUIElement) throws -> PipWatchReading? {
        try PipWatchReader(pid: getpid(), window: .init(window), kind: .export).scan()
    }

    // MARK: The running system's own window

    @Test(arguments: [false, true]) func systemWindowIsReadable(fullScreen: Bool) throws {
        let (window, element) = try open(fullScreen: fullScreen)
        defer { window.close() }
        let label = NSTextField(labelWithString: "Exporting")
        label.frame = NSRect(x: 20, y: 60, width: 140, height: 20)
        let bar = NSProgressIndicator(frame: NSRect(x: 170, y: 60, width: 160, height: 20))
        bar.isIndeterminate = false
        label.setAccessibilityServesAsTitleForUIElements([bar])
        window.contentView?.addSubview(label)
        window.contentView?.addSubview(bar)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        if #available(macOS 27, *) {
            // The tree this fix is for. If this changes, the rule needs another look.
            let subrole = fullScreen ? kAXFullScreenButtonSubrole : kAXZoomButtonSubrole
            let green = try #require(children(element).first { attribute($0, kAXSubroleAttribute) as? String == subrole })
            #expect(children(green).map { attribute($0, kAXRoleAttribute) as? String } == [kAXGroupRole])
        }
        let running = try #require(try read(element))
        #expect(running.signal == .running)
        let progress = try #require(running.handle.progress)
        bar.doubleValue = bar.maxValue / 4
        let value = try #require(attribute(progress, kAXValueAttribute) as? NSNumber)
        let maximum = try #require(attribute(progress, kAXMaxValueAttribute) as? NSNumber)
        #expect(value.doubleValue == maximum.doubleValue / 4)
        label.stringValue = "Export complete"
        #expect(throws: (any Error).self) { try read(element) }
        bar.doubleValue = bar.maxValue
        let done = try #require(try read(element))
        #expect(done.signal == .completed && done.continues(running))
    }

    // MARK: Reported trees

    private func node(_ role: NSAccessibility.Role, in window: NSWindow, at x: CGFloat = 20,
                      subrole: NSAccessibility.Subrole? = nil, label: String? = nil, value: String? = nil,
                      children: [NSAccessibilityElement] = []) -> NSAccessibilityElement {
        let element = NSAccessibilityElement()
        element.setAccessibilityRole(role)
        element.setAccessibilitySubrole(subrole)
        element.setAccessibilityLabel(label)
        element.setAccessibilityValue(value)
        element.setAccessibilityWindow(window)
        element.setAccessibilityParent(window)
        element.setAccessibilityFrame(NSRect(x: window.frame.minX + x, y: window.frame.minY + 40, width: 60, height: 20))
        for child in children { child.setAccessibilityParent(element) }
        element.setAccessibilityChildren(children)
        return element
    }

    /// Reads a window holding one running export and a button with the given children.
    private func readTree(subrole: NSAccessibility.Subrole = .zoomButton, own: Bool = true,
                          _ make: (NSWindow) -> [NSAccessibilityElement]) throws -> PipWatchReading? {
        let (window, element) = try open()
        defer { window.close() }
        let button = node(.button, in: window, subrole: subrole, children: make(window))
        window.tree = [button, node(.progressIndicator, in: window, at: 200, label: "Exporting")]
        window.ownZoom = own ? button : node(.button, in: window, subrole: .zoomButton)
        try #require(children(element).count == 2)
        return try read(element)
    }

    @Test func olderTreeWithoutTheChildIsReadable() throws {
        #expect(try readTree { _ in [] }?.signal == .running)
    }

    @Test func onlyTheKnownChildIsAccepted() throws {
        #expect(try readTree { [node(.group, in: $0)] }?.signal == .running)
        let unexpected: [(NSWindow) -> [NSAccessibilityElement]] = [
            { [node(.staticText, in: $0)] },
            { [node(.button, in: $0)] },
            { [node(.group, in: $0), node(.group, in: $0)] },
            { [node(.group, in: $0, label: "Exporting")] },
            { [node(.group, in: $0, value: "Exporting")] },
            { [node(.group, in: $0, children: [node(.staticText, in: $0, value: "Exporting")])] },
        ]
        for (index, make) in unexpected.enumerated() {
            #expect(throws: (any Error).self, "Unexpected child \(index)") { try readTree(make) }
        }
    }

    @Test func otherButtonsWithTheSameChildAreRefused() throws {
        for subrole in [NSAccessibility.Subrole.closeButton, .minimizeButton, .toolbarButton] {
            #expect(throws: (any Error).self) { try readTree(subrole: subrole) { [node(.group, in: $0)] } }
        }
        // Claiming the subrole is not enough. It must be the window's own button.
        #expect(throws: (any Error).self) { try readTree(own: false) { [node(.group, in: $0)] } }
    }

    @Test func decorationRuleNeedsEveryPart() {
        func accepts(_ role: String = "AXButton", _ subrole: String? = "AXZoomButton",
                     _ children: [String?] = ["AXGroup"], empty: Bool = true) -> Bool {
            PipWatchReader.isZoomButtonDecoration(role: role, subrole: subrole, childRoles: children, childIsEmpty: empty)
        }
        #expect(accepts() && accepts("AXButton", "AXFullScreenButton"))
        #expect(!accepts("AXGroup") && !accepts("AXButton", nil) && !accepts("AXButton", "AXCloseButton"))
        #expect(!accepts("AXButton", "AXZoomButton", []) && !accepts("AXButton", "AXZoomButton", [nil]))
        #expect(!accepts("AXButton", "AXZoomButton", ["AXGroup", "AXGroup"]))
        #expect(!accepts("AXButton", "AXZoomButton", ["AXStaticText"]) && !accepts(empty: false))
    }
}
