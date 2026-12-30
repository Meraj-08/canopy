import AppKit
import CanopyCore
import SwiftUI

/// Pip standing alone, with a name for VoiceOver. The drawing is `Pip`.
struct CanopyMascot: View {
    let expression: MascotExpression
    var width: CGFloat = 43

    var body: some View {
        Pip(expression, width: width)
            .pipSpeaks(expression)
            .help("Canopy: " + expression.label)
    }
}

extension CanopyMascot {
    /// Runs through the installed app's own drawing without opening a window,
    /// activating an app or asking for permissions.
    @MainActor
    static func renderSmokeTest() -> Bool {
        var images = Set<Data>()
        for expression in MascotExpression.allCases {
            let renderer = ImageRenderer(content: CanopyMascot(expression: expression, width: 56))
            renderer.scale = 2
            guard let image = renderer.cgImage, image.width == 112, image.height == 84,
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
                  images.insert(png).inserted else {
                print("Mascot rendering failed or repeated at", expression.rawValue)
                return false
            }
        }
        print("Rendered", images.count, "distinct looks of Pip at 2×.")
        return true
    }
}
