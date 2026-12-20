import SwiftUI

struct CanopyHUDCloud: View {
    let listening: Bool
    let working: Bool
    let blocked: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let outline = CloudOutline()
        let eyeHeight: CGFloat = listening ? 17 : working ? 11 : blocked ? 12 : 14
        ZStack {
            outline.fill(
                LinearGradient(stops: [
                    .init(color: Color(red: 1, green: 0.94, blue: 0.81), location: 0),
                    .init(color: Color(red: 1, green: 0.75, blue: 0.57), location: 0.51),
                    .init(color: Color(red: 0.96, green: 0.48, blue: 0.34), location: 1)
                ], startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            .shadow(color: .black.opacity(0.33), radius: 2.7, y: 2)
            outline.fill(
                RadialGradient(colors: [.white.opacity(0.62), .white.opacity(0)],
                               center: UnitPoint(x: 0.39, y: 0.14), startRadius: 0, endRadius: 22)
            )
            outline.strokeBorderHighlight
            HStack(spacing: 8) {
                eye(height: eyeHeight)
                eye(height: eyeHeight)
            }
            .offset(x: working ? 1.7 : 0, y: blocked ? 6 : 5)
        }
        .frame(width: 56, height: 42)
        .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.75), value: eyeHeight)
        .accessibilityHidden(true)
    }

    private func eye(height: CGFloat) -> some View {
        Capsule()
            .fill(LinearGradient(colors: [
                Color(red: 0.12, green: 0.07, blue: 0.10),
                Color(red: 0.23, green: 0.11, blue: 0.12)
            ], startPoint: .top, endPoint: .bottom))
            .frame(width: 7, height: height)
            .shadow(color: .white.opacity(0.25), radius: 0.3, y: 0.6)
    }
}

struct CloudOutline: Shape {
    var strokeBorderHighlight: some View {
        stroke(LinearGradient(colors: [.white.opacity(0.65), .white.opacity(0.06)],
                              startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.7)
    }

    func path(in rect: CGRect) -> Path {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width / 56, y: rect.minY + y * rect.height / 42)
        }
        return Path { path in
            path.move(to: point(15, 40))
            path.addCurve(to: point(1, 25), control1: point(5, 40), control2: point(0, 34))
            path.addCurve(to: point(11, 15), control1: point(2, 19), control2: point(6, 16))
            path.addCurve(to: point(29, 1), control1: point(12, 6), control2: point(20, 0))
            path.addCurve(to: point(44, 15), control1: point(37, 1), control2: point(43, 7))
            path.addCurve(to: point(55, 29), control1: point(51, 14), control2: point(56, 20))
            path.addCurve(to: point(41, 40), control1: point(54, 37), control2: point(49, 40))
            path.closeSubpath()
        }
    }
}
