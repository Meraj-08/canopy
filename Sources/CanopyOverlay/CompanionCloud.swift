import SwiftUI

/// The three lobes and paired eyes of Resources/CanopyIcon.png, without the Dock tile.
struct CompanionCloud: View {
    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let silhouette = CloudOutline()
            ZStack {
                silhouette.fill(LinearGradient(colors: [
                    Color(red: 1, green: 0.93, blue: 0.81),
                    Color(red: 1, green: 0.71, blue: 0.54),
                    Color(red: 0.98, green: 0.46, blue: 0.52)
                ], startPoint: .topLeading, endPoint: .bottomTrailing))

                // Cool reflected light along the base and a soft highlight on the crown.
                silhouette.fill(LinearGradient(stops: [
                    .init(color: .clear, location: 0.64),
                    .init(color: .indigo.opacity(0.42), location: 1)
                ], startPoint: .top, endPoint: .bottom))
                silhouette.fill(RadialGradient(
                    colors: [.white.opacity(0.94), .white.opacity(0.35), .clear],
                    center: UnitPoint(x: 0.37, y: 0.09), startRadius: 0, endRadius: size.width * 0.31
                ))
                silhouette.stroke(LinearGradient(colors: [.white.opacity(0.85), .clear],
                                                  startPoint: .top, endPoint: .bottom), lineWidth: 0.8)

                HStack(spacing: size.width * 0.11) {
                    ForEach(0..<2) { _ in
                        Capsule()
                            .fill(LinearGradient(colors: [.init(white: 0.23), .init(white: 0.07)],
                                                 startPoint: .top, endPoint: .bottom))
                            .frame(width: size.width * 0.06, height: size.height * 0.15)
                    }
                }
                .offset(y: size.height * 0.07)
            }
            .compositingGroup()
            .shadow(color: .black.opacity(0.16), radius: 1, y: 1)
        }
        .shadow(color: .indigo.opacity(0.28), radius: 4, y: 3)
    }
}

private struct CloudOutline: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 25, y: 75))
        path.addCurve(to: CGPoint(x: 25, y: 17), control1: CGPoint(x: -8, y: 75), control2: CGPoint(x: -9, y: 20))
        path.addCurve(to: CGPoint(x: 75, y: 17), control1: CGPoint(x: 35, y: -6), control2: CGPoint(x: 65, y: -6))
        path.addCurve(to: CGPoint(x: 75, y: 75), control1: CGPoint(x: 109, y: 20), control2: CGPoint(x: 108, y: 75))
        path.closeSubpath()
        return path.applying(CGAffineTransform(scaleX: rect.width / 100, y: rect.height / 75))
    }
}
