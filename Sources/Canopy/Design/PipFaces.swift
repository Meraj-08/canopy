import CanopyCore
import SwiftUI

/// Every face that turns its head. Coordinates are on Pip's 56 × 42 grid and
/// drawn at the real size, so Pip stays sharp however large it is.
struct PipMotionPortrait: View {
    let motion: PipMotion
    let pose: PipMotion.Pose
    var width: CGFloat = 56

    var body: some View {
        let unit = width / 56
        let fit = 1 - abs(pose.roll) * 0.009
        ZStack {
            PipBody(width: width, crownShift: pose.yaw * 3.25, isPale: motion.look == .noModel)
            Canvas { context, _ in
                context.scaleBy(x: unit, y: unit)
                drawFace(&context)
            }
        }
        .frame(width: width, height: width * 0.75)
        .scaleEffect(x: fit * (1 - 0.055 * pose.yaw * pose.yaw),
                     y: fit * (1 - pose.squash - 0.046 * abs(pose.pitch)))
        .rotationEffect(.degrees(pose.roll))
        .offset(y: (pose.down * (motion.look == .waitingApproval ? 1.4 : 0.7) + pose.squash * 14) * unit)
    }

    private func drawFace(_ c: inout GraphicsContext) {
        let look = motion.look
        let b = pose.turned, down = pose.down
        let ink = PipColor.ink
        if look == .done { drawSparkles(c) }

        let baseX: CGFloat = look == .unverified ? 1.4 : look == .blocked ? -0.6 : 0
        let baseY: CGFloat = switch look {
        case .stopped: 1
        case .blocked: 0.65
        case .waitingApproval: 0.3 - b
        case .watching: 0.8
        default: 0
        }
        c.translateBy(x: 28.75 + 10 * pose.yaw + pose.leadX + baseX - down * 0.95,
                      y: 24.1 + pose.pitch * 4.8 + pose.leadY + baseY)
        c.scaleBy(x: 1 - 0.18 * pose.yaw * pose.yaw, y: 1 - 0.09 * pose.pitch * pose.pitch)

        func line(_ x: CGFloat, _ y: CGFloat, _ endX: CGFloat, _ endY: CGFloat,
                  _ bend: CGFloat, _ width: CGFloat = 1.38, _ color: Color = PipColor.ink) {
            var p = Path()
            p.move(to: CGPoint(x: x, y: y))
            p.addQuadCurve(to: CGPoint(x: endX, y: endY),
                           control: CGPoint(x: (x + endX) / 2, y: (y + endY) / 2 + bend))
            c.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round))
        }

        let height: CGFloat = switch look {
        case .waitingApproval: 4.6 + 3.1 * b + 1.7 * down
        case .blocked, .noModel: 5.8
        case .unverified: 6.1
        case .watching: 6
        case .guiding: 7.5
        case .working, .done: 6.8
        default: 7.1
        }
        for side: CGFloat in [-1, 1] {
            let lens = side * 6.5
            let x = look == .working ? lens + pose.scan : side * 4.8
            let y = -side * pose.yaw * 0.44
            let far = 1 - side * pose.yaw * 0.145
            let openness: CGFloat = switch look {
            case .stopped: 0
            case .done: b * (1 - (side > 0 ? pose.wink : 0))
            default: 1 - pose.blink
            }
            let h = height * far * openness
            if h < 2 {
                line(x - 2.35, y, x + 2.35, y, look == .done ? -3.85 : look == .stopped ? 1.95 : 0, 2.02)
            } else {
                let eye = CGRect(x: x - 2 * far, y: y - h / 2, width: 4 * far, height: h)
                c.fill(Path(roundedRect: eye, cornerRadius: min(h / 2, 2 * far)),
                       with: .linearGradient(PipColor.eye, startPoint: eye.origin, endPoint: CGPoint(x: x, y: eye.maxY)))
            }
            switch look {
            case .working:
                let path = Path(ellipseIn: CGRect(x: lens - 5.55, y: -5.55, width: 11.1, height: 11.1))
                c.fill(path, with: .color(.white.opacity(0.12)))
                c.stroke(path, with: .color(PipColor.frame), lineWidth: 1.28)
                line(lens - 3.7, -1, lens - 1.8, -3.4, -0.48, 1.03, .white.opacity(0.85))
            case .blocked:
                line(x - side * 2, -6.5, x + side * 2.3, -4.5, 1)
            case .unverified:
                let top: CGFloat = side > 0 ? -8 : -6
                line(x - 2, top, x + 2, top, side > 0 ? -1.9 : 0.4, 1.35)
            case .guiding:
                line(x - 2.2, -6.4, x + 2.2, -6.4, -2, 1.25)
            case .watching:
                // Soft, relaxed brows: attentive, not stern.
                line(x - 2.2, -5.2, x + 2.2, -5.2, -1.3, 1.2)
            case .noModel:
                line(x - 2.1, side > 0 ? -5.6 : -5, x + 2.1, side > 0 ? -6.6 : -5.5, side > 0 ? -1.9 : -0.3, 1.25)
            case .waitingApproval:
                if side > 0 { line(x - 2, -8, x + 2, -8, -1.9, 1.35, ink.opacity(b + down)) }
                else { line(x - 2, -6, x + 2, -6, -1.15, 1.2, ink.opacity(down)) }
            default: break
            }
        }

        switch look {
        case .working: line(-1, 0, 1, 0, -1.5, 1.3, PipColor.frame); line(-2.1, 7.4, 2.1, 7.4, 1.9, 1.25)
        case .guiding: line(-3, 5.4, 3, 5.4, 3.6, 1.45)
        case .watching: line(-2, 5.5, 2, 5.5, 1.5, 1.3)
        case .waitingApproval:
            c.fill(Path(ellipseIn: CGRect(x: -1.6, y: 5.3, width: 3.2, height: 3.7)), with: .color(ink.opacity(down)))
        case .stopped: line(-1.8, 5.45, 1.8, 5.45, 0)
        case .unverified: line(-2, 6, 2.1, 5, 0.35)
        case .blocked: line(-2.7, 6, 2.7, 6, -3)
        case .noModel: line(-1.7, 5.9, 1.9, 5.5, -0.9, 1.3)
        case .done: drawLaugh(c)
        default: break
        }
    }

    private func drawLaugh(_ c: GraphicsContext) {
        var mouth = Path()
        mouth.move(to: CGPoint(x: -3.7, y: 3.6))
        mouth.addQuadCurve(to: CGPoint(x: 3.7, y: 3.6), control: CGPoint(x: 0, y: 4.5))
        mouth.addCurve(to: CGPoint(x: -3.7, y: 3.6), control1: CGPoint(x: 3.4, y: 10), control2: CGPoint(x: -3.4, y: 10))
        c.fill(mouth, with: .color(PipColor.ink))
        c.stroke(mouth, with: .color(PipColor.ink), style: StrokeStyle(lineWidth: 0.7, lineJoin: .round))
        var tongue = c
        tongue.clip(to: mouth)
        tongue.fill(Path(ellipseIn: CGRect(x: -2.3, y: 6.3, width: 4.6, height: 3.4)), with: .color(PipColor.tongue))
    }

    private func drawSparkles(_ c: GraphicsContext) {
        for (x, y, r) in [(CGFloat(45.5), CGFloat(15), CGFloat(3.9)), (50.4, 21.6, 2.2)] {
            var star = Path()
            star.move(to: CGPoint(x: x, y: y - r))
            for (dx, dy) in [(1.0, 0.0), (0.0, 1.0), (-1.0, 0.0), (0.0, -1.0)] as [(CGFloat, CGFloat)] {
                star.addQuadCurve(to: CGPoint(x: x + dx * r, y: y + dy * r), control: CGPoint(x: x, y: y))
            }
            c.fill(star, with: .color(.white.opacity(0.96)))
        }
    }
}

/// The two looks that face the user: listening and thinking.
struct PipAttentiveFace: View {
    let listening: Bool
    let thought, sound, nod, unit: CGFloat

    var body: some View {
        Canvas { context, _ in
            context.scaleBy(x: unit, y: unit)
            let gaze = min(1, thought * 1.55)
            context.translateBy(x: listening ? 29.8 : 29 + 7.5 * gaze,
                                y: listening ? 24.2 + nod - sound : 24 - 4 * gaze)
            func curve(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ bend: CGFloat, rise: CGFloat = 0) {
                var path = Path()
                path.move(to: CGPoint(x: x - width / 2, y: y))
                path.addQuadCurve(to: CGPoint(x: x + width / 2, y: y - rise), control: CGPoint(x: x, y: y + bend))
                context.stroke(path, with: .color(PipColor.ink), style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
            }
            for side: CGFloat in [-1, 1] {
                let x = side * 5
                let height = listening ? 7 + sound - nod : 6.6 - side * 0.4
                let rect = CGRect(x: x - 2, y: -height / 2, width: 4, height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .linearGradient(
                    PipColor.attentiveEye, startPoint: rect.origin, endPoint: CGPoint(x: x, y: rect.maxY)))
                let raised = side > 0
                let brow: CGFloat = listening ? -6.4 - sound : (raised ? -7.4 : -5.3)
                curve(x, brow, 3.9, listening || raised ? -1.8 : -0.3)
            }
            if listening { curve(0, 5.2, 4.9, 3.1) }
            else { curve(1.5, 5.5, 2.9, 0, rise: 0.7) }
        }
        .frame(width: 56 * unit, height: 42 * unit)
    }
}

struct PipHeadband: View {
    let unit: CGFloat

    var body: some View {
        Canvas { context, _ in
            context.scaleBy(x: unit, y: unit)
            for (inset, color) in [(CGFloat(0), PipColor.bandLight), (2, PipColor.bandDark)] {
                var arc = Path()
                arc.move(to: CGPoint(x: 4, y: 31))
                arc.addCurve(to: CGPoint(x: 60, y: 31),
                             control1: CGPoint(x: 3, y: -8 + inset), control2: CGPoint(x: 61, y: -8 + inset))
                context.stroke(arc, with: .color(color), lineWidth: inset == 0 ? 1.6 : 1.2)
            }
        }
        .frame(width: 64 * unit, height: 54 * unit)
        .frame(width: 56 * unit, height: 42 * unit)
    }
}

struct PipHeadphones: View {
    let unit: CGFloat

    var body: some View {
        Canvas { context, _ in
            context.scaleBy(x: unit, y: unit)
            for side: CGFloat in [-1, 1] {
                var cup = context
                cup.translateBy(x: 34 + side * 27.35, y: 23.8)
                cup.scaleBy(x: side, y: 1)
                cup.rotate(by: .degrees(-9))
                func cushion(_ rect: CGRect, _ colors: Gradient) {
                    cup.fill(Path(roundedRect: rect, cornerRadius: rect.width / 2),
                             with: .linearGradient(colors, startPoint: rect.origin, endPoint: CGPoint(x: rect.maxX, y: rect.midY)))
                }
                cushion(CGRect(x: -4, y: -8.3, width: 9, height: 16.6), PipColor.cushion)
                for y in -5...5 {
                    cup.fill(Path(CGRect(x: -2.8, y: CGFloat(y), width: 3.8, height: 0.4)),
                             with: .color(PipColor.cushionRib.opacity(0.62)))
                }
                cushion(CGRect(x: 1, y: -5, width: 4.8, height: 10), PipColor.cup)
                cushion(CGRect(x: 2, y: -3, width: 3.7, height: 6), PipColor.cupShine)
            }
        }
        .frame(width: 68 * unit, height: 42 * unit)
        .frame(width: 56 * unit, height: 42 * unit)
    }
}

struct PipBubbles: View {
    let thought, unit: CGFloat

    var body: some View {
        Canvas { context, _ in
            context.scaleBy(x: unit, y: unit)
            // Room for the largest bubble's right edge, which passes the body.
            context.translateBy(x: 4, y: 0)
            let spheres: [(CGFloat, CGFloat, CGFloat)] = [(46, 16, 1.95), (51, 12.5, 3.08), (57.5, 8.5, 4.65)]
            for (index, sphere) in spheres.enumerated() {
                let (x, y, radius) = sphere
                let growth = min(1, max(0, thought * 2 - CGFloat(index) * 0.5))
                let r = radius * growth
                guard r > 0 else { continue }
                let rect = CGRect(x: x - r, y: y - r + 2 * (1 - growth), width: 2 * r, height: 2 * r)
                context.fill(Path(ellipseIn: rect), with: .radialGradient(
                    PipColor.bubble, center: CGPoint(x: x - 0.34 * r, y: rect.midY - 0.46 * r),
                    startRadius: 0, endRadius: 1.35 * r))
            }
        }
        .frame(width: 68 * unit, height: 60 * unit)
        .clipped()
    }
}
