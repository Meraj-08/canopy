import AppKit

/// Opt-in visual planning fixture. The truth stays in the harness. Only the
/// synthetic content view's JPEG is suitable for sending to the planner.
@MainActor
enum VisualSmoke {
    private enum CardError: Error { case noBitmap, noJPEG }

    static func card() throws -> (jpeg: Data, expected: [String]) {
        _ = NSApplication.shared
        let order = [
            (name: "Calculator", id: "com.apple.calculator"),
            (name: "TextEdit", id: "com.apple.TextEdit")
        ].shuffled()
        let view = OrderCard(frame: NSRect(x: 0, y: 0, width: 620, height: 168))
        view.instruction = "\(order[0].name)  →  \(order[1].name)"

        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Canopy visual planning test"
        window.contentView = view
        window.center()
        window.orderFrontRegardless()
        window.display()
        // Leave the card visible briefly without activating the harness or
        // waiting on the main actor during the asynchronous planner request.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            window.close()
        }

        // AppKit renders this view alone. Nothing from the desktop, window
        // decorations, other applications or the clipboard enters the image.
        guard let pixels = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw CardError.noBitmap
        }
        view.cacheDisplay(in: view.bounds, to: pixels)
        guard let jpeg = pixels.representation(using: .jpeg, properties: [.compressionFactor: 0.95]),
              !jpeg.isEmpty else { throw CardError.noJPEG }
        return (jpeg, order.map(\.id))
    }

    private final class OrderCard: NSView {
        var instruction = ""
        override var isOpaque: Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.white.setFill()
            bounds.fill()
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            let caption: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 19, weight: .medium),
                .foregroundColor: NSColor(srgbRed: 0.07, green: 0.26, blue: 0.57, alpha: 1),
                .paragraphStyle: paragraph
            ]
            let text: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 40, weight: .bold),
                .foregroundColor: NSColor.black,
                .paragraphStyle: paragraph
            ]
            ("Open these apps in order" as NSString).draw(
                in: NSRect(x: 0, y: 104, width: bounds.width, height: 28), withAttributes: caption)
            (instruction as NSString).draw(
                in: NSRect(x: 0, y: 35, width: bounds.width, height: 54), withAttributes: text)
        }
    }
}
