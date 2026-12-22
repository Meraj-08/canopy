import SwiftUI

/// Swift's command line tools ship without the macro behind `@State`, so the kit
/// names the property wrapper directly, as the rest of the app does.
typealias KitState<Value> = SwiftUI.State<Value>

/// Sizes, spacing, corners and motion. Colours are in `ThemeColor`.
enum Theme {
    /// A 4-point grid.
    enum Space {
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 20
        static let xxl: CGFloat = 24
        static let xxxl: CGFloat = 32
    }

    /// Nest them: outer radius = inner radius + the padding between.
    enum Radius {
        static let small: CGFloat = 6
        static let control: CGFloat = 8
        static let card: CGFloat = 12
        static let dialog: CGFloat = 16
        static let panel: CGFloat = 20
    }

    enum Size {
        static let onboarding = CGSize(width: 580, height: 500)
        static let settings = CGSize(width: 740, height: 540)
        static let history = CGSize(width: 860, height: 580)
        static let panelWidth: CGFloat = 420
        static let panelMaxHeight: CGFloat = 540
        static let approvalWidth: CGFloat = 440
        static let approvalWidthWithPicture: CGFloat = 480
        static let settingsSidebar: CGFloat = 200
        static let historySidebar: CGFloat = 220
        static let row: CGFloat = 44
        static let modelRow: CGFloat = 54
        static let iconButton: CGFloat = 28
    }

    /// Pass the environment's Reduce Motion value. `nil` means change at once.
    enum Motion {
        /// Presses, hovers and selection.
        static func quick(_ reduce: Bool) -> Animation? {
            reduce ? nil : .timingCurve(0.2, 0, 0, 1, duration: 0.12)
        }

        /// Panels and cards. Reduce Motion fades instead of moving, so pair it
        /// with `appear(_:)`.
        static func panel(_ reduce: Bool) -> Animation {
            reduce ? .linear(duration: 0.12) : .spring(response: 0.24, dampingFraction: 0.86)
        }

        static func appear(_ reduce: Bool) -> AnyTransition {
            reduce ? .opacity : .opacity.combined(with: .scale(scale: 0.96)).combined(with: .offset(y: 6))
        }

        /// How long a breath of the Watch dot takes.
        static let pulse: TimeInterval = 1.8
    }
}

extension Font {
    /// 22, bold. One per screen.
    static let canopyLargeTitle = Font.title.weight(.bold)
    /// 17, semibold. Settings page and approval titles.
    static let canopyTitle = Font.title2.weight(.semibold)
    /// 14, semibold. Card titles and section titles.
    static let canopyHeadline = Font.system(size: 14, weight: .semibold)
    /// 13.
    static let canopyBody = Font.body
    /// 13, medium. Row titles and controls.
    static let canopyBodyMedium = Font.body.weight(.medium)
    /// 12.
    static let canopyCallout = Font.callout
    /// 11, medium. Tags, key names, times. Digits keep their width.
    static let canopyCaption = Font.subheadline.weight(.medium).monospacedDigit()
    /// 12, fixed width. Exact text inside a preview, nothing else.
    static let canopyMono = Font.system(size: 12, design: .monospaced)
}
