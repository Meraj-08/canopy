// Render a 2x Finder background in points, matching dmg-layout.py.
import AppKit

let args = CommandLine.arguments
let sky = NSImage(contentsOfFile: args[1])!
let pip = NSImage(contentsOfFile: args[2])!
let canvas = NSRect(x: 0, y: 0, width: 720, height: 440)
let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1440, pixelsHigh: 880,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
bitmap.size = canvas.size
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
NSGraphicsContext.current?.imageInterpolation = .high
sky.draw(in: NSRect(x: -80, y: 0, width: 880, height: 440))
NSColor.white.withAlphaComponent(0.18).setFill()
canvas.fill()
let ink = NSColor(srgbRed: 0.065, green: 0.13, blue: 0.24, alpha: 1)
func caption(_ text: String, _ y: CGFloat, _ size: CGFloat, _ weight: NSFont.Weight) {
    let line = NSAttributedString(string: text, attributes: [
        .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: ink])
    line.draw(at: NSPoint(x: (720 - line.size().width) / 2, y: y))
}
caption("Install Canopy", 363, 34, .bold)
caption("Drag Canopy into Applications", 331, 18, .medium)
for x in [180, 540] {
    NSColor.white.withAlphaComponent(0.42).setFill()
    NSBezierPath(roundedRect: NSRect(x: x - 91, y: 123, width: 182, height: 184),
                 xRadius: 36, yRadius: 36).fill()
}
pip.draw(in: NSRect(x: 333, y: 239, width: 54, height: 43))
let arrow = NSBezierPath()
arrow.move(to: NSPoint(x: 308, y: 221))
arrow.line(to: NSPoint(x: 412, y: 221))
arrow.move(to: NSPoint(x: 391, y: 242))
arrow.line(to: NSPoint(x: 412, y: 221))
arrow.line(to: NSPoint(x: 391, y: 200))
arrow.lineWidth = 7
arrow.lineCapStyle = .round
arrow.lineJoinStyle = .round
ink.setStroke()
arrow.stroke()
NSColor.white.withAlphaComponent(0.83).setFill()
NSBezierPath(roundedRect: NSRect(x: 62, y: 25, width: 596, height: 72),
             xRadius: 20, yRadius: 20).fill()
caption("Then eject this disk and open Canopy from Applications.", 63, 16, .semibold)
caption("Ad-hoc signed · No Developer ID · Not notarized · ⇧⌘. to show install notes", 40, 13, .medium)
try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[3]))
