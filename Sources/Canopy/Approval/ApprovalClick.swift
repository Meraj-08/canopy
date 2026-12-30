import AppKit
import SwiftUI

/// Lies over the button that allows a step. macOS doesn't say who made an
/// Accessibility press, so only a press and release here, from a mouse or
/// trackpad, can allow anything.
struct ApprovalClickSurface: NSViewRepresentable {
    let isEnabled: Bool
    var singleClickOnly = false
    let pressing: @MainActor (Bool) -> Void
    let click: @MainActor () -> Void

    /// Input another program posts carries its process number, and Canopy's
    /// own carries a tag. Whether a program can fake both is not measured yet.
    static func isReal(_ type: NSEvent.EventType, process: Int64, tag: Int64) -> Bool {
        (type == .leftMouseDown || type == .leftMouseUp) && process == 0 && tag == 0
    }

    static func isReal(_ event: NSEvent) -> Bool {
        guard let source = event.cgEvent else { return false }
        return isReal(event.type, process: source.getIntegerValueField(.eventSourceUnixProcessID),
                      tag: source.getIntegerValueField(.eventSourceUserData))
    }

    final class Surface: NSView {
        var isEnabled = false
        var singleClickOnly = false
        var pressing: (@MainActor (Bool) -> Void)?
        var click: (@MainActor () -> Void)?
        private var began = false
        private let isReal: @MainActor (NSEvent) -> Bool

        /// - Parameter isReal: replaced only in tests, which can't make an
        ///   event that comes from a mouse.
        init(isReal: @escaping @MainActor (NSEvent) -> Bool = ApprovalClickSurface.isReal) {
            self.isReal = isReal
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override var acceptsFirstResponder: Bool { false }

        private func accepts(_ event: NSEvent) -> Bool {
            guard isEnabled, let window, event.window === window else { return false }
            return bounds.contains(convert(event.locationInWindow, from: nil)) && isReal(event)
        }

        override func mouseDown(with event: NSEvent) {
            began = accepts(event) && (!singleClickOnly || event.clickCount == 1)
            pressing?(began)
        }

        override func mouseUp(with event: NSEvent) {
            let counts = began && accepts(event)
            began = false
            pressing?(false)
            if counts { click?() }
        }
    }

    func makeNSView(context: Context) -> Surface { Surface() }

    func updateNSView(_ view: Surface, context: Context) {
        view.isEnabled = isEnabled
        view.singleClickOnly = singleClickOnly
        view.pressing = pressing
        view.click = click
    }
}
