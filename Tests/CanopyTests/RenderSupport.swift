import AppKit
import SwiftUI
import Testing
@testable import Canopy

/// Draws a view the way macOS would, without showing a window, taking focus or
/// asking for a permission.
///
///     let image = try RenderSupport.image(of: MyView(), size: CGSize(width: 420, height: 300), look: .dark)
///     try RenderSupport.save(image, "command-panel-idle-dark")
///
/// Pictures are written only when `CANOPY_RENDER_DIR` names a folder:
///
///     CANOPY_RENDER_DIR=/tmp/shots scripts/test.sh
///
/// Unlike `ImageRenderer`, this also draws switches, text fields, lists and
/// scroll views. Glass has nothing behind it here, so judge blur in the app.
@MainActor
enum RenderSupport {
    struct Look: Sendable, CustomTestStringConvertible {
        var dark = false
        var highContrast = false
        var reduceMotion = true
        var reduceTransparency = false

        static let light = Look()
        static let dark = Look(dark: true)
        static let both = [light, dark]
        // The default stills have Reduce Motion on. Exercise each setting separately too.
        static let sheetLooks: [Look] = [
            .init(reduceMotion: false), .init(dark: true, reduceMotion: false),
            .light, .dark,
            .init(highContrast: true), .init(dark: true, highContrast: true),
            .init(reduceTransparency: true), .init(dark: true, reduceTransparency: true),
            .init(highContrast: true, reduceTransparency: true),
            .init(dark: true, highContrast: true, reduceTransparency: true)
        ]

        var name: String {
            (dark ? "dark" : "light") + (highContrast ? "-contrast" : "")
                + (reduceTransparency ? "-solid" : "") + (reduceMotion ? "" : "-motion")
        }
        var testDescription: String { name }

        fileprivate var appearance: NSAppearance? {
            switch (dark, highContrast) {
            case (false, false): NSAppearance(named: .aqua)
            case (true, false): NSAppearance(named: .darkAqua)
            case (false, true): NSAppearance(named: .accessibilityHighContrastAqua)
            case (true, true): NSAppearance(named: .accessibilityHighContrastDarkAqua)
            }
        }
    }

    enum Failure: Error { case noImage, badName(String) }

    /// - Parameters:
    ///   - size: in points. Leave nil to use the size the view asks for.
    ///   - settle: how long to let layout, lists and focus finish.
    ///   - afterLayout: optional action once the view is mounted, before settling.
    static func image(of view: some View, size: CGSize? = nil, look: Look = .light, scale: CGFloat = 2,
                      settle: TimeInterval = 0.05, afterLayout: (() -> Void)? = nil) throws -> NSBitmapImageRep {
        // Never let this Mac's own setting change a picture.
        try ThemeColor.$contrastForPictures.withValue(look.highContrast) {
            try draw(view, size: size, look: look, scale: scale, settle: settle, afterLayout: afterLayout)
        }
    }

    private static func draw(_ view: some View, size: CGSize?, look: Look, scale: CGFloat,
                             settle: TimeInterval, afterLayout: (() -> Void)?) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: AnyView(view
            .environment(\._colorSchemeContrast, look.highContrast ? .increased : .standard)
            .environment(\._accessibilityReduceMotion, look.reduceMotion)
            .environment(\._accessibilityReduceTransparency, look.reduceTransparency)
            .environment(\.controlActiveState, .key)))
        host.appearance = look.appearance
        var size = size ?? host.fittingSize
        // Whole points, or a line of pixels at the edge is left empty.
        size = CGSize(width: size.width.rounded(.down), height: size.height.rounded(.down))
        // The size is settled before the window sees the view. At zero width,
        // wrapped text asks for a huge height and pushes everything out of sight.
        host.sizingOptions = []
        host.frame = CGRect(origin: .zero, size: size)
        let window = OffscreenWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.scale = scale
        window.isReleasedWhenClosed = false
        window.appearance = look.appearance
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        afterLayout?()
        if settle > 0 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: settle))
            host.layoutSubtreeIfNeeded()
        }

        drawSelection(in: host)
        guard size.width >= 1, size.height >= 1, let image = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int((size.width * scale).rounded(.up)),
            pixelsHigh: Int((size.height * scale).rounded(.up)), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )?.retagging(with: .sRGB) else { throw Failure.noImage }
        image.size = size
        host.cacheDisplay(in: host.bounds, to: image)
        return image
    }

    /// The selection material of a sidebar copies as solid black. Put the plain
    /// system selection colour in its place, for the picture only.
    private static func drawSelection(in view: NSView) {
        for child in view.subviews {
            if let effect = child as? NSVisualEffectView, effect.material == .selection {
                let plain = SelectionStandIn(frame: effect.frame)
                view.addSubview(plain, positioned: .below, relativeTo: effect)
                effect.isHidden = true
            } else {
                drawSelection(in: child)
            }
        }
    }

    /// Light and dark, saved as `name-light.png` and `name-dark.png`.
    @discardableResult
    static func pictures(_ name: String, of view: some View, size: CGSize? = nil,
                         looks: [Look] = Look.both) throws -> [NSBitmapImageRep] {
        try looks.map { look in
            let image = try image(of: view, size: size, look: look)
            try save(image, "\(name)-\(look.name)")
            return image
        }
    }

    static func save(_ image: NSBitmapImageRep, _ name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["CANOPY_RENDER_DIR"], !folder.isEmpty else { return }
        guard !name.contains("/"), let png = image.representation(using: .png, properties: [:]) else {
            throw Failure.badName(name)
        }
        let url = URL(fileURLWithPath: folder, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try png.write(to: url.appendingPathComponent(name + ".png"))
    }

    /// The colour as drawn, 0 to 255, without alpha. `colorAt` would convert it
    /// from the wrong colour space.
    static func pixel(_ image: NSBitmapImageRep, x: Int, y: Int) -> (red: Int, green: Int, blue: Int) {
        var values = [Int](repeating: 0, count: 4)
        image.getPixel(&values, atX: x, y: y)
        return (values[0], values[1], values[2])
    }

    /// Colours that are really different, to catch an empty or one-colour picture.
    static func colourCount(_ image: NSBitmapImageRep, step: Int = 3) -> Int {
        var seen = Set<Int>()
        for y in stride(from: 0, to: image.pixelsHigh, by: step) {
            for x in stride(from: 0, to: image.pixelsWide, by: step) {
                guard let c = image.colorAt(x: x, y: y) else { continue }
                seen.insert(Int(c.redComponent * 31) << 10 | Int(c.greenComponent * 31) << 5 | Int(c.blueComponent * 31))
            }
        }
        return seen.count
    }
}

private final class SelectionStandIn: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.unemphasizedSelectedContentBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    }
}

/// Never ordered on screen. Reports itself as key so that controls draw in
/// their active colours, and as Retina so that text is sharp.
private final class OffscreenWindow: NSWindow {
    var scale: CGFloat = 2
    override var backingScaleFactor: CGFloat { scale }
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    // What AppKit asks before giving switches and list selection their colour.
    @objc var hasKeyAppearance: Bool { true }
    @objc var hasMainAppearance: Bool { true }
    @objc(_hasActiveAppearance) var hasActiveAppearance: Bool { true }
    @objc(_hasActiveControls) var hasActiveControls: Bool { true }
}
