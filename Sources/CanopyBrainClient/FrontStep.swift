/// A step that cannot run while its app is behind another one.
///
/// Pip prefers routes that leave the pointer and keyboard focus alone: pressing,
/// typing into a field, selecting, menus, scrolling, sliders and window changes all
/// go through Accessibility. The rest needs the app in front, and the user is told.
package struct FrontStep {
    enum Need: Equatable {
        case none
        /// Bring the bound window to the front first.
        case front
        /// Another app comes forward, so only the user's pause matters.
        case turn
    }

    struct Facts {
        let route: ActionRisk.Route
        /// A shortcut that is an exact selection change or a readable menu item.
        var hasQuietRoute = false
        /// Pressing it opens a menu that takes the keyboard and pointer.
        var opensMenu = false
        /// The question is about one of several like controls, so it must be outlined.
        var needsOutline = false
        var isVisible = true
    }

    static func need(_ facts: Facts) -> Need {
        switch facts.route {
        case .text, .menu, .mail, .navigation, .slider, .window, .inspection: .none
        case .button: facts.opensMenu || (facts.needsOutline && !facts.isVisible) ? .front : .none
        case .shortcut: facts.hasQuietRoute ? .none : .front
        case .everyday, .choice, .pixel, .newDocument, .reviewedGesture, .visual, .manipulation: .front
        case .activate: .turn
        }
    }

    package let app: String
    package let opening: Bool
    package let inFront: @MainActor () -> Bool

    /// How long the user's own input must rest. A user busy elsewhere needs a real pause.
    @MainActor package var quietMs: UInt64 { inFront() ? 300 : 1500 }

    package var notice: String {
        opening ? "The next step opens another app. Pip will do it when you pause."
            : "\(app) must be in front for this step. Pip will switch to it when you pause."
    }

    static func refusal(_ app: String, opening: Bool) -> String {
        opening ? "Pip waited for a pause to open another app. Nothing was sent. Ask again when you’re ready."
            : "\(app) must be in front for this step, and Pip couldn’t switch to it. Nothing was sent. Click \(app), then ask again."
    }
}
