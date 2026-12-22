import AppKit
import SwiftUI

/// Every colour the interface uses, for light, dark and Increase Contrast.
///
/// Use them as `Color.canopyText` or `.foregroundStyle(.canopyText)`. Do not
/// write colour values anywhere else. `DesignRenderTests` measures each text
/// colour on every surface it may sit on.
enum ThemeColor: String, CaseIterable, Sendable {
    // Surfaces
    case canvas, surface, panel, sidebar, well, hover
    // Lines
    case hairline, border, controlBorder, specular
    // Text
    case text, textSecondary, textTertiary
    // Accent
    case accent, accentText, accentFill, accentTint, onAccent
    // Status
    case success, successTint, caution, cautionTint, danger, dangerTint
    // The ring drawn round a control in another app during an approval
    case target

    struct Value: Equatable, Sendable {
        let red, green, blue, alpha: Double

        init(_ rgb: UInt32, _ alpha: Double = 1) {
            red = Double(rgb >> 16 & 255) / 255
            green = Double(rgb >> 8 & 255) / 255
            blue = Double(rgb & 255) / 255
            self.alpha = alpha
        }

        var nsColor: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha) }
    }

    func value(dark: Bool, highContrast: Bool = false) -> Value {
        if highContrast, let value = contrastValue(dark: dark) { return value }
        let pair = values
        return dark ? pair.dark : pair.light
    }

    private var values: (light: Value, dark: Value) {
        switch self {
        case .canvas: (Value(0xF4F5F8), Value(0x15171C))
        case .surface: (Value(0xFFFFFF), Value(0x1E2128))
        case .panel: (Value(0xFFFFFF, 0.94), Value(0x1E2129, 0.94))
        case .sidebar: (Value(0xEAEDF3, 0.78), Value(0x16181E, 0.84))
        case .well: (Value(0x0F172A, 0.045), Value(0xFFFFFF, 0.055))
        case .hover: (Value(0x0F172A, 0.06), Value(0xFFFFFF, 0.08))
        case .hairline: (Value(0x0F172A, 0.09), Value(0xFFFFFF, 0.09))
        case .border: (Value(0x0F172A, 0.16), Value(0xFFFFFF, 0.16))
        case .controlBorder: (Value(0x7C8493), Value(0x737C8C))
        case .specular: (Value(0xFFFFFF, 0.85), Value(0xFFFFFF, 0.12))
        case .text: (Value(0x11141A), Value(0xF2F4F8))
        case .textSecondary: (Value(0x4F5868), Value(0xB4BCC9))
        case .textTertiary: (Value(0x5C6575), Value(0xA0A9B7))
        case .accent: (Value(0x1D6FE8), Value(0x4B94FF))
        case .accentText: (Value(0x1656B8), Value(0x8AB8FF))
        case .accentFill: (Value(0x1A66D9), Value(0x1F6BE0))
        case .accentTint: (Value(0x1D6FE8, 0.10), Value(0x4B94FF, 0.16))
        case .onAccent: (Value(0xFFFFFF), Value(0xFFFFFF))
        case .success: (Value(0x0F6A3D), Value(0x34D38B))
        case .successTint: (Value(0x14804A, 0.10), Value(0x34D38B, 0.14))
        case .caution: (Value(0x944306), Value(0xFBBF24))
        case .cautionTint: (Value(0xB45309, 0.10), Value(0xFBBF24, 0.14))
        case .danger: (Value(0xAE1828), Value(0xFF9F9F))
        case .dangerTint: (Value(0xC82333, 0.10), Value(0xF87171, 0.15))
        case .target: (Value(0xCB6C04), Value(0xF59E0B))
        }
    }

    /// Only what Increase Contrast changes. Everything else keeps its value.
    private func contrastValue(dark: Bool) -> Value? {
        switch self {
        case .panel: ThemeColor.surface.value(dark: dark)
        case .sidebar: ThemeColor.canvas.value(dark: dark)
        case .hairline: dark ? Value(0xFFFFFF, 0.34) : Value(0x0F172A, 0.36)
        case .border, .controlBorder: dark ? Value(0xC3CAD6) : Value(0x3D4553)
        case .textSecondary, .textTertiary: dark ? Value(0xDCE1EA) : Value(0x2C3340)
        case .accentText: dark ? Value(0xA8CAFF) : Value(0x0E469C)
        case .success: dark ? Value(0x74E7B2) : Value(0x0A4F2D)
        case .caution: dark ? Value(0xFFD666) : Value(0x6E3103)
        case .danger: dark ? Value(0xFFB9B9) : Value(0x8A101D)
        default: nil
        }
    }

    /// SwiftUI resolves colours with the plain light or dark appearance even when
    /// Increase Contrast is on, so ask the system. Pictures set it themselves.
    private static var wantsHighContrast: Bool {
        contrastForPictures ?? NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }
    @TaskLocal static var contrastForPictures: Bool?

    /// Follows the appearance of the view that draws it.
    var nsColor: NSColor {
        NSColor(name: "canopy." + rawValue) { appearance in
            let match = appearance.bestMatch(from: [
                .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua
            ])
            let dark = match == .darkAqua || match == .accessibilityHighContrastDarkAqua
            let contrast = match == .accessibilityHighContrastAqua || match == .accessibilityHighContrastDarkAqua
            return value(dark: dark, highContrast: contrast || Self.wantsHighContrast).nsColor
        }
    }
}

extension ShapeStyle where Self == Color {
    static var canopyCanvas: Color { ThemeColors.canvas }
    static var canopySurface: Color { ThemeColors.surface }
    static var canopyPanel: Color { ThemeColors.panel }
    static var canopySidebar: Color { ThemeColors.sidebar }
    static var canopyWell: Color { ThemeColors.well }
    static var canopyHover: Color { ThemeColors.hover }
    static var canopyHairline: Color { ThemeColors.hairline }
    static var canopyBorder: Color { ThemeColors.border }
    static var canopyControlBorder: Color { ThemeColors.controlBorder }
    static var canopySpecular: Color { ThemeColors.specular }
    static var canopyText: Color { ThemeColors.text }
    static var canopyTextSecondary: Color { ThemeColors.textSecondary }
    /// Hints and times. Never the only place something important is said.
    static var canopyTextTertiary: Color { ThemeColors.textTertiary }
    /// Icons, bars and rings. For words use `canopyAccentText`.
    static var canopyAccent: Color { ThemeColors.accent }
    static var canopyAccentText: Color { ThemeColors.accentText }
    static var canopyAccentFill: Color { ThemeColors.accentFill }
    static var canopyAccentTint: Color { ThemeColors.accentTint }
    static var canopyOnAccent: Color { ThemeColors.onAccent }
    static var canopySuccess: Color { ThemeColors.success }
    static var canopySuccessTint: Color { ThemeColors.successTint }
    static var canopyCaution: Color { ThemeColors.caution }
    static var canopyCautionTint: Color { ThemeColors.cautionTint }
    static var canopyDanger: Color { ThemeColors.danger }
    static var canopyDangerTint: Color { ThemeColors.dangerTint }
    static var canopyTarget: Color { ThemeColors.target }
}

/// Built once. A dynamic NSColor is not free to create on every redraw.
private enum ThemeColors {
    static let canvas = Color(nsColor: ThemeColor.canvas.nsColor)
    static let surface = Color(nsColor: ThemeColor.surface.nsColor)
    static let panel = Color(nsColor: ThemeColor.panel.nsColor)
    static let sidebar = Color(nsColor: ThemeColor.sidebar.nsColor)
    static let well = Color(nsColor: ThemeColor.well.nsColor)
    static let hover = Color(nsColor: ThemeColor.hover.nsColor)
    static let hairline = Color(nsColor: ThemeColor.hairline.nsColor)
    static let border = Color(nsColor: ThemeColor.border.nsColor)
    static let controlBorder = Color(nsColor: ThemeColor.controlBorder.nsColor)
    static let specular = Color(nsColor: ThemeColor.specular.nsColor)
    static let text = Color(nsColor: ThemeColor.text.nsColor)
    static let textSecondary = Color(nsColor: ThemeColor.textSecondary.nsColor)
    static let textTertiary = Color(nsColor: ThemeColor.textTertiary.nsColor)
    static let accent = Color(nsColor: ThemeColor.accent.nsColor)
    static let accentText = Color(nsColor: ThemeColor.accentText.nsColor)
    static let accentFill = Color(nsColor: ThemeColor.accentFill.nsColor)
    static let accentTint = Color(nsColor: ThemeColor.accentTint.nsColor)
    static let onAccent = Color(nsColor: ThemeColor.onAccent.nsColor)
    static let success = Color(nsColor: ThemeColor.success.nsColor)
    static let successTint = Color(nsColor: ThemeColor.successTint.nsColor)
    static let caution = Color(nsColor: ThemeColor.caution.nsColor)
    static let cautionTint = Color(nsColor: ThemeColor.cautionTint.nsColor)
    static let danger = Color(nsColor: ThemeColor.danger.nsColor)
    static let dangerTint = Color(nsColor: ThemeColor.dangerTint.nsColor)
    static let target = Color(nsColor: ThemeColor.target.nsColor)
}
