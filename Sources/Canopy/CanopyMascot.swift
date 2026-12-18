import AppKit
import CanopyCore
import SwiftUI

struct WorkspaceMascot: View {
    let voice: MascotExpression.VoiceActivity
    @ObservedObject var speech: GuidanceSpeech
    let isRunning: Bool
    let taskOutcome: String
    let isInspecting: Bool

    var body: some View {
        CanopyMascot(expression: MascotExpression(voice: voice, isSpeaking: speech.active,
                                                  isRunning: isRunning, taskOutcome: taskOutcome,
                                                  isInspecting: isInspecting))
    }
}

struct CanopyMascot: View {
    let expression: MascotExpression
    var forceReducedMotion = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let ink = Color(red: 0.12, green: 0.07, blue: 0.09)

    var body: some View {
        let face = Face(expression)
        GeometryReader { geometry in
            let unit = min(geometry.size.width, geometry.size.height) / 100
            ZStack {
                RoundedRectangle(cornerRadius: 24 * unit)
                    .fill(LinearGradient(colors: [
                        Color(red: 0.19, green: 0.36, blue: 0.97),
                        Color(red: 0.07, green: 0.17, blue: 0.69)
                    ], startPoint: .topLeading, endPoint: .bottomTrailing))

                MascotCloud()
                    .fill(LinearGradient(stops: [
                        .init(color: Color(red: 1, green: 0.93, blue: 0.79), location: 0),
                        .init(color: Color(red: 1, green: 0.72, blue: 0.50), location: 0.55),
                        .init(color: Color(red: 0.94, green: 0.44, blue: 0.29), location: 1)
                    ], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .shadow(color: .black.opacity(0.26), radius: 4 * unit, y: 5 * unit)

                Capsule()
                    .fill(ink)
                    .frame(width: face.eye.width * unit, height: face.eye.height * unit)
                    .position(x: 41 * unit, y: face.eyeY * unit)

                Capsule()
                    .fill(ink)
                    .frame(width: face.eye.width * unit, height: face.eye.height * unit)
                    .position(x: 60 * unit, y: face.eyeY * unit)

                if face.curve != 0 {
                    MascotMouth(curve: face.curve)
                        .stroke(ink, style: StrokeStyle(lineWidth: 2.6 * unit, lineCap: .round))
                        .frame(width: 12 * unit, height: 8 * unit)
                        .position(x: 50.5 * unit, y: 66 * unit)
                } else if face.mouthHeight > 0 {
                    Ellipse()
                        .fill(ink)
                        .frame(width: face.mouthWidth * unit, height: face.mouthHeight * unit)
                        .position(x: 50.5 * unit, y: 67 * unit)
                }
            }
            .frame(width: 100 * unit, height: 100 * unit)
            .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }
        .frame(width: 43, height: 43)
        .animation(reduceMotion || forceReducedMotion ? nil : .easeInOut(duration: 0.18), value: expression)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Canopy")
        .accessibilityValue(expression.label)
        .help("Canopy: " + expression.label)
    }

    private struct Face {
        // Both eyes remain open and the same size. Only vary the pair together.
        var eye = CGSize(width: 7, height: 15)
        var eyeY: CGFloat = 54
        var curve: CGFloat = 0
        var mouthWidth: CGFloat = 0
        var mouthHeight: CGFloat = 0

        init(_ expression: MascotExpression) {
            switch expression {
            case .idle: break
            case .preparing:
                eye = CGSize(width: 6, height: 10); eyeY = 52
            case .listening:
                eye = CGSize(width: 8, height: 17); eyeY = 51
            case .transcribing:
                eye = CGSize(width: 5, height: 9); mouthWidth = 5; mouthHeight = 5
            case .focused:
                eye = CGSize(width: 5, height: 11); eyeY = 56
            case .working:
                eye = CGSize(width: 6, height: 10); mouthWidth = 8; mouthHeight = 2
            case .speaking:
                eye = CGSize(width: 7, height: 12); eyeY = 51; mouthWidth = 12; mouthHeight = 9
            case .done:
                curve = 0.85
            case .blocked:
                eye = CGSize(width: 6, height: 13); curve = -0.9
            case .stopping:
                eye = CGSize(width: 5, height: 7); mouthWidth = 7; mouthHeight = 3
            case .cancelled:
                eye = CGSize(width: 5, height: 7); eyeY = 57
            }
        }
    }
}

private struct MascotCloud: Shape {
    func path(in rect: CGRect) -> Path {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width / 100, y: rect.minY + y * rect.height / 100)
        }
        var path = Path()
        path.move(to: point(33, 79))
        path.addCurve(to: point(17, 57), control1: point(20, 79), control2: point(13, 69))
        path.addCurve(to: point(29, 46), control1: point(19, 51), control2: point(24, 47))
        path.addCurve(to: point(53, 25), control1: point(28, 35), control2: point(38, 23))
        path.addCurve(to: point(69, 45), control1: point(63, 26), control2: point(68, 34))
        path.addCurve(to: point(86, 65), control1: point(81, 42), control2: point(89, 52))
        path.addCurve(to: point(67, 79), control1: point(84, 75), control2: point(77, 79))
        path.closeSubpath()
        return path
    }
}

private struct MascotMouth: Shape {
    var curve: CGFloat
    var animatableData: CGFloat {
        get { curve }
        set { curve = newValue }
    }

    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.midY))
            path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.midY),
                              control: CGPoint(x: rect.midX, y: rect.midY + curve * rect.height))
        }
    }
}

extension CanopyMascot {
    /// Runs through the installed executable's exact SwiftUI face builder
    /// without opening a window, activating an app or asking for permissions.
    @MainActor
    static func renderSmokeTest() -> Bool {
        var images = Set<Data>()
        for expression in MascotExpression.allCases {
            let renderer = ImageRenderer(content: CanopyMascot(expression: expression, forceReducedMotion: true))
            renderer.scale = 2
            guard let image = renderer.cgImage, image.width == 86, image.height == 86,
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
                  images.insert(png).inserted else {
                print("Mascot rendering failed or repeated at", expression.rawValue)
                return false
            }
        }
        print("Rendered", images.count, "distinct Canopy faces at 2×, with Reduce Motion enabled.")
        return true
    }
}
