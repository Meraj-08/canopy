import SwiftUI

enum PipColor {
    static let ink = Color(pip: 0x2A2226)
    static let inkLight = Color(pip: 0x393136)
    static let frame = Color(pip: 0x52293B)
    static let tongue = Color(pip: 0xF48FB1)
    static let pale = Color(pip: 0xD9DDE6)
    static let halo = Color(pip: 0x4B94FF)
    static let eye = Gradient(colors: [Color(pip: 0x1F1F1F), Color(pip: 0x383838), Color(pip: 0x1F1F1F)])
    static let attentiveEye = Gradient(colors: [Color(pip: 0x201C20), Color(pip: 0x393136), Color(pip: 0x211D22)])
    static let bubble = Gradient(colors: [.white, Color(pip: 0xD3E6FF), Color(pip: 0x89A7E9)])
    static let bandLight = Color(pip: 0xEBECDF)
    static let bandDark = Color(pip: 0x667588)
    static let cushionRib = Color(pip: 0xFFD699)
    static let cushion = colours(0xD5471B, 0xFFA138, 0xF77725, 0x963428)
    static let cup = colours(0x9CB4D8, 0x53698D, 0x26334D, 0x182038, 0x60769B)
    static let cupShine = colours(0xE7EDF5, 0x98A8C0)

    private static func colours(_ values: UInt32...) -> Gradient { Gradient(colors: values.map { Color(pip: $0) }) }
}

struct CloudBody: View {
    var crownShift: CGFloat = 0
    /// Drained of most of its colour, for when there is no model.
    var isPale = false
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
                Color(pip: 0xffd9b9), Color(pip: 0xffbd96), Color(pip: 0xfdae89),
                Color(pip: 0xff9b87), Color(pip: 0xfa777e)
            ]), startPoint: CGPoint(x: 0, y: 11), endPoint: CGPoint(x: 56, y: 31)))

            // Soft reflected light along the two shoulders, behind the crown.
            context.fill(bounds, with: .linearGradient(Gradient(colors: [
                Color(pip: 0xffeee1), Color(pip: 0xffdfc6).opacity(0)
            ]), startPoint: CGPoint(x: 6, y: 14), endPoint: CGPoint(x: 14, y: 20)))
            context.fill(bounds, with: .linearGradient(Gradient(colors: [
                Color(pip: 0xffcfc6), Color(pip: 0xffaaa4).opacity(0)
            ]), startPoint: CGPoint(x: 51, y: 12), endPoint: CGPoint(x: 43, y: 21)))

            // The upper lobe overlaps the shoulders and melts into the face.
            let crown = Path(ellipseIn: CGRect(x: 11.6 + crownShift, y: 0, width: 32.5, height: 39))
            context.fill(crown, with: .linearGradient(Gradient(stops: [
                .init(color: Color(pip: 0xffe3dd), location: 0),
                .init(color: Color(pip: 0xffbb91), location: 0.51),
                .init(color: Color(pip: 0xffb78c).opacity(0), location: 1)
            ]), startPoint: .zero, endPoint: CGPoint(x: 0, y: 20)))
            context.fill(crown, with: .radialGradient(Gradient(colors: [
                Color(pip: 0xfffcf7), Color(pip: 0xffedce).opacity(0.84),
                Color(pip: 0xffdaaa).opacity(0)
            ]), center: CGPoint(x: 18, y: 4), startRadius: 1, endRadius: 13))
            context.fill(crown, with: .radialGradient(Gradient(colors: [
                Color(pip: 0xff927f).opacity(0.75), Color(pip: 0xff9a81).opacity(0)
            ]), center: CGPoint(x: 39, y: 13), startRadius: 1, endRadius: 13))

            // A cool, diffuse bounce across the base, strongest below the eyes.
            context.fill(bounds, with: .linearGradient(Gradient(stops: [
                .init(color: Color(pip: 0xff8889).opacity(0), location: 0),
                .init(color: Color(pip: 0xf78086).opacity(0.34), location: 0.48),
                .init(color: Color(pip: 0xd476a1).opacity(0.68), location: 0.8),
                .init(color: Color(pip: 0x9d7fc1), location: 1)
            ]), startPoint: CGPoint(x: 0, y: 25), endPoint: CGPoint(x: 0, y: 42)))
            context.fill(bounds, with: .radialGradient(Gradient(colors: [
                Color(pip: 0xff686f).opacity(0.74), Color(pip: 0xff6076).opacity(0)
            ]), center: CGPoint(x: 48, y: 35), startRadius: 1, endRadius: 19))
            context.fill(bounds, with: .radialGradient(Gradient(stops: [
                .init(color: Color(pip: 0xb6b5ff).opacity(0), location: 0.82),
                .init(color: Color(pip: 0xc5baff).opacity(0.5), location: 1)
            ]), center: CGPoint(x: 25, y: 20), startRadius: 0, endRadius: 31))
            if isPale {
                var wash = context
                wash.blendMode = .saturation
                wash.fill(bounds, with: .color(PipColor.pale.opacity(0.78)))
                context.fill(bounds, with: .color(PipColor.pale.opacity(0.22)))
            }
            context.fill(Self.grain, with: .color(.white.opacity(0.055)))
            context.translateBy(x: 27, y: 42.5)
            context.scaleBy(x: 1, y: 0.20)
            context.fill(Path(ellipseIn: CGRect(x: -24, y: -24, width: 48, height: 48)), with: .radialGradient(
                Gradient(colors: [Color(pip: 0x606ac9), Color(pip: 0x9070bc).opacity(0)]),
                center: .zero, startRadius: 1, endRadius: 24))
        }
    }
}

private extension Color {
    init(pip rgb: UInt32) {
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
