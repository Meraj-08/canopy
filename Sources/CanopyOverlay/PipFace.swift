import SwiftUI

/// Pip's face uses the 60 × 45 point cloud as its coordinate system.
package struct PipFace: Animatable {
    let expression: PipExpression
    var micStrength: Double
    private let ink = Color(red: 0.22, green: 0.125, blue: 0.15)
    package init(expression: PipExpression, micStrength: Double = 1) {
        self.expression = expression
        self.micStrength = micStrength
    }

    package var animatableData: Double {
        get { micStrength }
        set { micStrength = newValue }
    }
}

extension PipFace: View {
    package var body: some View {
        Canvas { c, _ in
            let working = expression == .working
            let mic = expression == .micActivity
            let reply = expression == .reply
            let frame = Color(red: 0.32, green: 0.16, blue: 0.23)
            func oval(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ color: Color) {
                c.fill(
                    Path(ellipseIn: CGRect(x: x - w / 2, y: y - h / 2, width: w, height: h)),
                    with: .color(color))
            }
            func line(
                _ x: Double, _ y: Double, _ x2: Double, _ y2: Double, _ bend: Double,
                _ weight: Double = 1.25, _ tint: Color? = nil
            ) {
                var p = Path()
                p.move(to: CGPoint(x: x, y: y))
                p.addQuadCurve(
                    to: CGPoint(x: x2, y: y2), control: CGPoint(x: (x + x2) / 2, y: (y + y2) / 2 + bend))
                c.stroke(
                    p, with: .color(tint ?? ink), style: StrokeStyle(lineWidth: weight, lineCap: .round))
            }
            let rose = Color(red: 0.87, green: 0.23, blue: 0.31)
            let white = Color.white.opacity(0.94)
            func sparkle(_ x: Double, _ y: Double, _ r: Double) {
                var path = Path()
                path.move(to: .init(x: x, y: y - r))
                for point in [(x + r * 0.78, y), (x, y + r), (x - r * 0.78, y), (x, y - r)] {
                    path.addQuadCurve(to: .init(x: point.0, y: point.1), control: .init(x: x, y: y))
                }
                c.fill(path, with: .color(white))
            }
            func smile(_ x: Double, _ y: Double, _ w: Double, _ h: Double) {
                var p = Path()
                p.move(to: .init(x: x - w / 2, y: y))
                p.addQuadCurve(to: .init(x: x + w / 2, y: y), control: .init(x: x, y: y - 0.8))
                p.addCurve(
                    to: .init(x: x - w / 2, y: y), control1: .init(x: x + w * 0.46, y: y + h * 1.34),
                    control2: .init(x: x - w * 0.46, y: y + h * 1.34))
                c.fill(p, with: .color(ink))
                c.drawLayer { layer in
                    layer.clip(to: p)
                    layer.fill(
                        Path(
                            ellipseIn: .init(x: x - w * 0.38, y: y + h * 0.57, width: w * 0.76, height: h * 0.76)),
                        with: .color(.pink.opacity(0.84)))
                }
            }
            func doubleSmile(_ x: Double, _ y: Double, _ a: Double) {
                line(x - a, y, x, y - 0.15, 3.3, 1.45)
                line(x, y - 0.15, x + a, y, 3.3, 1.45)
            }
            if mic {
                c.translateBy(x: 30, y: 26)
                c.rotate(by: .degrees(8 * micStrength))
                c.translateBy(x: -30, y: -26)
            }
            let cx = mic ? 30 - micStrength : 30
            let cy = working ? 25.4 : (mic ? 25.3 - 1.2 * micStrength : (reply ? 24.6 : 25.3))
            if working { line(28.5, 25, 31.5, 25, -1.9, 1.45, frame) }
            for side: Double in [-1, 1] {
                let lx = cx + side * 7.25
                let x = working ? lx + 0.65 : cx + side * 5.15
                let y = cy + (working ? 0.45 : 0)
                if working {
                    let rect = CGRect(x: lx - 6.1, y: cy - 6.1, width: 12.2, height: 12.2)
                    let lens = Path(roundedRect: rect, cornerRadius: 6.1)
                    c.fill(
                        lens,
                        with: .linearGradient(
                            Gradient(colors: [.white.opacity(0.44), .white.opacity(0.09)]),
                            startPoint: rect.origin, endPoint: CGPoint(x: rect.maxX, y: rect.maxY)))
                    c.stroke(lens, with: .color(frame), lineWidth: 1.35)
                    line(cx + side * 13.4, 25, cx + side * 15.7, 24.3, 0, 1.4, frame)
                    line(lx - 4.3, 24.4, lx - 2.6, 22, -0.65, 1.1, white)
                }
                let eye = CGRect(x: x - 2, y: y - 3.75, width: 4, height: 7.5)
                c.fill(
                    Path(roundedRect: eye, cornerRadius: 2),
                    with: .linearGradient(
                        Gradient(colors: [Color(white: 0.23), Color(white: 0.07)]),
                        startPoint: CGPoint(x: x, y: eye.minY), endPoint: CGPoint(x: x, y: eye.maxY)))

                if expression != .neutral {
                    let u = cx + side * (working ? 11.8 : 10.8)
                    let v = working ? 32.2 : y + 3.8
                    for j: Double in [-1.05, 1.05] {
                        line(u + j - 0.35, v + 0.85, u + j + 0.35, v - 0.85, 0, 0.95, rose.opacity(0.68))
                    }
                }
            }
            switch expression {
            case .neutral: break
            case .listening: doubleSmile(cx, 31, 3.85)
            case .micActivity:
                oval(cx, 30.8, 2.5 + 0.75 * micStrength, 1.6 + 2.1 * micStrength, ink)
                for j: Double in [-1, 0, 1] {
                    line(15.5, 23 + j * 2.7, 14 - 1.5 * micStrength, 23 + j * (2.7 + 1.7 * micStrength),
                         0, 1.55, white.opacity(0.35 + 0.65 * micStrength))
                }
            case .working: doubleSmile(cx, 33.05, 3.05)
            case .reply:
                smile(cx, 30.1, 7.6, 4.85)
                sparkle(44, 20, 3.5)
                sparkle(48.5, 23.3, 1.75)
            }
        }.frame(width: 60, height: 45)
    }
}
