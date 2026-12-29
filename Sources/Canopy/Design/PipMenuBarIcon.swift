import AppKit
import CanopyCore
import SwiftUI

/// Pip's outline for the menu bar. A template picture, so macOS colours it for
/// light, dark, tinted and highlighted menu bars.
///
///     MenuBarExtra { … } label: { Image(nsImage: PipMenuBarIcon.image(for: look)) }
enum PipMenuBarIcon {
    enum Style: CaseIterable, Sendable {
        /// Nothing is happening.
        case resting
        /// Pip is doing something. Filled, so it can be noticed at a glance.
        case busy
        /// Pip needs the user. Outline with a dot.
        case attention

        init(_ look: MascotExpression) {
            switch look {
            case .idle, .done, .stopped: self = .resting
            case .listening, .thinking, .working, .guiding, .watching: self = .busy
            case .waitingApproval, .unverified, .blocked, .noModel: self = .attention
            }
        }
    }

    static func image(for look: MascotExpression) -> NSImage {
        let image = image(Style(look))
        image.accessibilityDescription = "Canopy, " + look.label
        return image
    }

    static func image(_ style: Style) -> NSImage {
        let size = NSSize(width: 21, height: 16)
        let image = NSImage(size: size, flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            draw(style, in: context)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Canopy"
        return image
    }

    private static func draw(_ style: Style, in context: CGContext) {
        let line: CGFloat = 1.4
        let body = CGRect(x: 1.2, y: 1.6, width: 17.6, height: 13.2)
        let cloud = CloudOutline().path(in: body).cgPath
        let eyes = CGMutablePath()
        for x in [body.minX + body.width * 0.415, body.minX + body.width * 0.60] {
            eyes.addRoundedRect(in: CGRect(x: x - 0.8, y: 7.4, width: 1.6, height: 3.2), cornerWidth: 0.8, cornerHeight: 0.8)
        }
        context.setFillColor(.black)
        context.setStrokeColor(.black)
        context.setLineWidth(line)
        context.setLineJoin(.round)
        context.addPath(cloud)
        if style == .busy {
            context.drawPath(using: .fillStroke)
            context.setBlendMode(.clear)
            context.addPath(eyes)
            context.fillPath()
            return
        }
        context.strokePath()
        context.addPath(eyes)
        context.fillPath()
        guard style == .attention else { return }
        // Clear a little space round the dot, so it reads as separate.
        let dot = CGRect(x: 15, y: 0.4, width: 5.4, height: 5.4)
        context.setBlendMode(.clear)
        context.fillEllipse(in: dot.insetBy(dx: -1.3, dy: -1.3))
        context.setBlendMode(.normal)
        context.fillEllipse(in: dot)
    }
}
