import CanopyOverlay
import SwiftUI

struct CanopyHUDCloud: View {
    let activity: HUDActivity
    var animatesPoses = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let thinking = activity == .thinking
        let sound = activity == .microphone && !reduceMotion
        PipPortrait(activity: activity, thought: thinking ? 1 : 0, sound: sound ? 1 : 0,
                    motion: animatesPoses ? PipMotion(activity) : nil)
            .animation(reduceMotion ? nil : .easeInOut(duration: thinking ? 0.48 : 0.18), value: thinking)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: sound)
            .scaleEffect(1.2)
            .frame(width: 56 * 1.2, height: 42 * 1.2)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: activity.expression)
            .accessibilityHidden(true)
    }
}

/// Both channels follow the HUD state directly, including interrupted transitions.
struct PipPortrait: View, Animatable {
    let activity: HUDActivity
    nonisolated var thought: CGFloat
    nonisolated var sound: CGFloat

    var motion: PipMotion? = nil

    nonisolated var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(thought, sound) }
        set { thought = newValue.first; sound = newValue.second }
    }

    var body: some View {
        let listening = activity == .listening || activity == .microphone
        let thinking = activity == .thinking
        let nod = listening ? sin(sound * .pi) : 0
        let tilt = listening ? -2 + 4 * sound : (thinking ? -4 * thought : 0)
        // Reserve space for the accessories inside the existing button, even on hover.
        let fit: CGFloat = listening ? 0.835 : (thinking ? 1 - 0.14 * thought : 1)
        ZStack {
            if let motion {
                MovingPip(motion: motion).id(activity)
            } else if activity != .idle, let still = PipMotion(activity) {
                PipMotionPortrait(motion: still, pose: still.pose(at: 0, reduceMotion: true))
            } else {
                if listening { headband.frame(width: 56, height: 42) }
                CloudBody()
                    .shadow(color: .black.opacity(0.24), radius: 1.7, y: 1.1)
                    .compositingGroup()
                    .opacity(0.9)
                if listening || thinking {
                    attentiveFace(listening: listening, nod: nod)
                    if listening { headphones.frame(width: 56, height: 42) }
                } else if activity.expression == .neutral {
                    // The icon's gaze sits just right of center and below the shoulders.
                    HStack(spacing: 5.4) { eye; eye }
                        .offset(x: 0.75, y: 3.1)
                    if activity != .idle {
                        Image(systemName: activity.label.icon)
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(Color(cloud: 0x623449))
                            .offset(x: 15.5, y: 7)
                    }
                } else {
                    PipFace(expression: activity.expression)
                        .scaleEffect(56.0 / 60)
                        .offset(x: 0.75, y: 0.5)
                }
            }
        }
        .frame(width: 56, height: 42)
        .scaleEffect(fit)
        .rotationEffect(.degrees(tilt))
        .offset(y: listening ? 1 + nod : (thinking ? 1.7 * thought : 0))
        .overlay {
            // Let the bubbles recede independently of the next activity's pose.
            if thought > 0 {
                bubbles
                    .scaleEffect(0.86)
                    .rotationEffect(.degrees(-4))
                    .offset(y: 1.7)
            }
        }
    }

    private var headband: some View {
        Canvas { context, _ in
            let bands: [(CGFloat, UInt32)] = [(0, 0xebecdf), (2, 0x667588)]
            for (inset, color) in bands {
                var arc = Path()
                arc.move(to: CGPoint(x: 4, y: 31))
                arc.addCurve(to: CGPoint(x: 60, y: 31),
                             control1: CGPoint(x: 3, y: -8 + inset),
                             control2: CGPoint(x: 61, y: -8 + inset))
                context.stroke(arc, with: .color(Color(cloud: color)), lineWidth: inset == 0 ? 1.6 : 1.2)
            }
        }.frame(width: 64, height: 54)
    }

    private var headphones: some View {
        Canvas { context, _ in
            for side: CGFloat in [-1, 1] {
                var cup = context
                cup.translateBy(x: 34 + side * 27.35, y: 23.8)
                cup.scaleBy(x: side, y: 1)
                cup.rotate(by: .degrees(-9))
                func cushion(_ rect: CGRect, _ colors: [UInt32]) {
                    let path = Path(roundedRect: rect, cornerRadius: rect.width / 2)
                    cup.fill(path, with: .linearGradient(Gradient(colors: colors.map { Color(cloud: $0) }),
                             startPoint: rect.origin, endPoint: CGPoint(x: rect.maxX, y: rect.midY)))
                }
                cushion(CGRect(x: -4, y: -8.3, width: 9, height: 16.6),
                        [0xd5471b, 0xffa138, 0xf77725, 0x963428])
                for y in -5...5 {
                    let rib = CGRect(x: -2.8, y: CGFloat(y), width: 3.8, height: 0.4)
                    cup.fill(Path(rib), with: .color(Color(cloud: 0xffd699).opacity(0.62)))
                }
                cushion(CGRect(x: 1, y: -5, width: 4.8, height: 10),
                        [0x9cb4d8, 0x53698d, 0x26334d, 0x182038, 0x60769b])
                cushion(CGRect(x: 2, y: -3, width: 3.7, height: 6), [0xe7edf5, 0x98a8c0])
            }
        }.frame(width: 68, height: 42)
    }

    private var bubbles: some View {
        Canvas { context, _ in
            // Keep the original 60-point coordinates centered, with room for the
            // largest sphere's right edge at 62.15 even when the renderer clips.
            context.translateBy(x: 4, y: 0)
            let spheres: [(CGFloat, CGFloat, CGFloat)] = [(46, 16, 1.95), (51, 12.5, 3.08), (57.5, 8.5, 4.65)]
            for (index, sphere) in spheres.enumerated() {
                let (x, y, radius) = sphere
                let growth = min(1, max(0, thought * 2 - CGFloat(index) * 0.5))
                let r = radius * growth
                guard r > 0 else { continue }
                let rect = CGRect(x: x - r, y: y - r + 2 * (1 - growth), width: 2 * r, height: 2 * r)
                let gradient = Gradient(colors: [.white, Color(cloud: 0xd3e6ff), Color(cloud: 0x89a7e9)])
                context.fill(Path(ellipseIn: rect), with: .radialGradient(gradient,
                             center: CGPoint(x: x - 0.34 * r, y: rect.midY - 0.46 * r),
                             startRadius: 0, endRadius: 1.35 * r))
            }
        }.frame(width: 68, height: 60).clipped()
    }

    private func attentiveFace(listening: Bool, nod: CGFloat) -> some View {
        Canvas { context, _ in
            let gaze = min(1, thought * 1.55)
            context.translateBy(x: listening ? 29.8 : 29 + 7.5 * gaze,
                                y: listening ? 24.2 + nod - sound : 24 - 4 * gaze)
            func curve(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ bend: CGFloat, rise: CGFloat = 0) {
                var path = Path()
                path.move(to: CGPoint(x: x - width / 2, y: y))
                path.addQuadCurve(to: CGPoint(x: x + width / 2, y: y - rise),
                                 control: CGPoint(x: x, y: y + bend))
                context.stroke(path, with: .color(Color(cloud: 0x302227)),
                               style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
            }
            for side: CGFloat in [-1, 1] {
                let x = side * 5
                let height = listening ? 7 + sound - nod : 6.6 - side * 0.4
                let rect = CGRect(x: x - 2, y: -height / 2, width: 4, height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .linearGradient(
                    Gradient(colors: [Color(cloud: 0x201c20), Color(cloud: 0x393136), Color(cloud: 0x211d22)]),
                    startPoint: rect.origin, endPoint: CGPoint(x: x, y: rect.maxY)))
                let raised = side > 0
                let brow: CGFloat = listening ? -6.4 - sound : (raised ? -7.4 : -5.3)
                curve(x, brow, 3.9, listening || raised ? -1.8 : -0.3)
            }
            if listening { curve(0, 5.2, 4.9, 3.1) }
            else { curve(1.5, 5.5, 2.9, 0, rise: 0.7) }
        }.frame(width: 56, height: 42)
    }

    private var eye: some View {
        Capsule()
            .fill(LinearGradient(colors: [Color(cloud: 0x262222), Color(cloud: 0x373333), Color(cloud: 0x1e1c1c)],
                                 startPoint: .top, endPoint: .bottomTrailing))
            .frame(width: 4, height: 7.1)
            .shadow(color: .black.opacity(0.32), radius: 0.32, y: -0.22)
            .shadow(color: .white.opacity(0.55), radius: 0.28, y: 0.35)
    }
}

struct CloudBody: View {
    var crownShift: CGFloat = 0
    // Stable half-point flecks keep the soft surface still as expressions change.
    private static let grain = Path { path in
        var seed: UInt32 = 41
        func sample() -> CGFloat {
            seed = seed &* 1664525 &+ 1013904223
            return CGFloat(seed) / CGFloat(UInt32.max)
        }
        for _ in 0..<900 {
            path.addRect(CGRect(x: sample() * 56, y: sample() * 42, width: 0.5, height: 0.5))
        }
    }

    var body: some View {
        Canvas { context, size in
            let silhouette = CloudOutline(crownShift: crownShift).path(in: CGRect(origin: .zero, size: size))
            context.clip(to: silhouette)
            context.scaleBy(x: size.width / 56, y: size.height / 42)
            let bounds = Path(CGRect(x: 0, y: 0, width: 56, height: 42))
            context.fill(bounds, with: .linearGradient(Gradient(colors: [
                Color(cloud: 0xffd9b9), Color(cloud: 0xffbd96), Color(cloud: 0xfdae89),
                Color(cloud: 0xff9b87), Color(cloud: 0xfa777e)
            ]), startPoint: CGPoint(x: 0, y: 11), endPoint: CGPoint(x: 56, y: 31)))

            // Soft reflected light along the two shoulders, behind the crown.
            context.fill(bounds, with: .linearGradient(Gradient(colors: [
                Color(cloud: 0xffeee1), Color(cloud: 0xffdfc6).opacity(0)
            ]), startPoint: CGPoint(x: 6, y: 14), endPoint: CGPoint(x: 14, y: 20)))
            context.fill(bounds, with: .linearGradient(Gradient(colors: [
                Color(cloud: 0xffcfc6), Color(cloud: 0xffaaa4).opacity(0)
            ]), startPoint: CGPoint(x: 51, y: 12), endPoint: CGPoint(x: 43, y: 21)))

            // The upper lobe overlaps the shoulders and melts into the face.
            let crown = Path(ellipseIn: CGRect(x: 11.6 + crownShift, y: 0, width: 32.5, height: 39))
            context.fill(crown, with: .linearGradient(Gradient(stops: [
                .init(color: Color(cloud: 0xffe3dd), location: 0),
                .init(color: Color(cloud: 0xffbb91), location: 0.51),
                .init(color: Color(cloud: 0xffb78c).opacity(0), location: 1)
            ]), startPoint: .zero, endPoint: CGPoint(x: 0, y: 20)))
            context.fill(crown, with: .radialGradient(Gradient(colors: [
                Color(cloud: 0xfffcf7), Color(cloud: 0xffedce).opacity(0.84),
                Color(cloud: 0xffdaaa).opacity(0)
            ]), center: CGPoint(x: 18, y: 4), startRadius: 1, endRadius: 13))
            context.fill(crown, with: .radialGradient(Gradient(colors: [
                Color(cloud: 0xff927f).opacity(0.75), Color(cloud: 0xff9a81).opacity(0)
            ]), center: CGPoint(x: 39, y: 13), startRadius: 1, endRadius: 13))

            // A cool, diffuse bounce across the base, strongest below the eyes.
            context.fill(bounds, with: .linearGradient(Gradient(stops: [
                .init(color: Color(cloud: 0xff8889).opacity(0), location: 0),
                .init(color: Color(cloud: 0xf78086).opacity(0.34), location: 0.48),
                .init(color: Color(cloud: 0xd476a1).opacity(0.68), location: 0.8),
                .init(color: Color(cloud: 0x9d7fc1), location: 1)
            ]), startPoint: CGPoint(x: 0, y: 25), endPoint: CGPoint(x: 0, y: 42)))
            context.fill(bounds, with: .radialGradient(Gradient(colors: [
                Color(cloud: 0xff686f).opacity(0.74), Color(cloud: 0xff6076).opacity(0)
            ]), center: CGPoint(x: 48, y: 35), startRadius: 1, endRadius: 19))
            context.fill(bounds, with: .radialGradient(Gradient(stops: [
                .init(color: Color(cloud: 0xb6b5ff).opacity(0), location: 0.82),
                .init(color: Color(cloud: 0xc5baff).opacity(0.5), location: 1)
            ]), center: CGPoint(x: 25, y: 20), startRadius: 0, endRadius: 31))
            context.fill(Self.grain, with: .color(.white.opacity(0.055)))
            context.translateBy(x: 27, y: 42.5)
            context.scaleBy(x: 1, y: 0.20)
            context.fill(Path(ellipseIn: CGRect(x: -24, y: -24, width: 48, height: 48)), with: .radialGradient(
                Gradient(colors: [Color(cloud: 0x606ac9), Color(cloud: 0x9070bc).opacity(0)]),
                center: .zero, startRadius: 1, endRadius: 24))
        }
    }
}

private extension Color {
    init(cloud rgb: UInt32) {
        self.init(.sRGB, red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
                  blue: Double(rgb & 255) / 255)
    }
}

struct CloudOutline: Shape {
    var crownShift: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width / 56, y: rect.minY + y * rect.height / 42)
        }
        return Path { path in
            path.move(to: point(17, 42))
            path.addCurve(to: point(0, 25.5), control1: point(7.7, 42), control2: point(0, 34.6))
            path.addCurve(to: point(14.1 + crownShift, 9.7), control1: point(0, 17.4), control2: point(6.4, 10.3))
            path.addCurve(to: point(28.2 + crownShift, 0), control1: point(16.8 + crownShift, 3.8), control2: point(22.1 + crownShift, 0))
            path.addCurve(to: point(42.1 + crownShift, 9.75), control1: point(34.1 + crownShift, 0), control2: point(39.6 + crownShift, 4))
            path.addCurve(to: point(56, 25.5), control1: point(50, 10.4), control2: point(56, 17.3))
            path.addCurve(to: point(38.5, 42), control1: point(56, 34.6), control2: point(47.8, 42))
            path.closeSubpath()
        }
    }
}
