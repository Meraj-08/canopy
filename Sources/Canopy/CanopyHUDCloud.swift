import CanopyOverlay
import SwiftUI

struct CanopyHUDCloud: View {
    private static let scale: CGFloat = 1.2
    let activity: HUDActivity
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            CloudBody()
                .shadow(color: .black.opacity(0.24), radius: 1.7, y: 1.1)
                .compositingGroup()
                .opacity(0.9)
            if activity.expression == .neutral {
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
        .frame(width: 56, height: 42)
        .scaleEffect(Self.scale)
        .frame(width: 56 * Self.scale, height: 42 * Self.scale)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: activity.expression)
        .accessibilityHidden(true)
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

private struct CloudBody: View {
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
            let silhouette = CloudOutline().path(in: CGRect(origin: .zero, size: size))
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
            let crown = Path(ellipseIn: CGRect(x: 11.6, y: 0, width: 32.5, height: 39))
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
    func path(in rect: CGRect) -> Path {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width / 56, y: rect.minY + y * rect.height / 42)
        }
        return Path { path in
            path.move(to: point(17, 42))
            path.addCurve(to: point(0, 25.5), control1: point(7.7, 42), control2: point(0, 34.6))
            path.addCurve(to: point(14.1, 9.7), control1: point(0, 17.4), control2: point(6.4, 10.3))
            path.addCurve(to: point(28.2, 0), control1: point(16.8, 3.8), control2: point(22.1, 0))
            path.addCurve(to: point(42.1, 9.75), control1: point(34.1, 0), control2: point(39.6, 4))
            path.addCurve(to: point(56, 25.5), control1: point(50, 10.4), control2: point(56, 17.3))
            path.addCurve(to: point(38.5, 42), control1: point(56, 34.6), control2: point(47.8, 42))
            path.closeSubpath()
        }
    }
}
