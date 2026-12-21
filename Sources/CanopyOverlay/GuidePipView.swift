#if canImport(SwiftUI)
import SwiftUI

public enum GuidePipPhase: Equatable, Sendable {
    case waitingForClick
    /// Use only after a fresh observation verifies the effect of the human action.
    case verified

    var caption: String {
        switch self {
        case .waitingForClick: "Click here"
        case .verified: "Verified"
        }
    }
}

struct GuidePipCue: Equatable {
    let target: CGRect
    let placement: GuidePipPlacement
    let phase: GuidePipPhase
    var caption: String? = nil

    var text: String { caption ?? phase.caption }
}

struct GuidePipView: View {
    let cue: GuidePipCue
    let portrait: ((GuidePipPhase) -> AnyView)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private typealias ArrivalState = SwiftUI.State<GuidePipCue?>
    @ArrivalState private var arrived: GuidePipCue?

    var body: some View {
        let placement = cue.placement
        let outward = placement.side.outward
        let distance: CGFloat = arrived == cue || reduceMotion ? 0 : 5
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 5)
                .stroke(Color.black.opacity(0.45), lineWidth: 3)
                .overlay {
                    RoundedRectangle(cornerRadius: 5).strokeBorder(tint, lineWidth: 1.5)
                }
                .frame(width: cue.target.width + 4, height: cue.target.height + 4)
                .position(x: cue.target.midX, y: cue.target.midY)
            if cue.phase == .waitingForClick {
                Path { path in
                    path.move(to: placement.pointerStart)
                    path.addLine(to: placement.pointerEnd)
                }
                .stroke(tint, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            }
            VStack(spacing: 1) {
                Group {
                    if let portrait { portrait(cue.phase) }
                    else { CompanionCloud(expression: cue.phase == .verified ? .reply : .neutral) }
                }
                .frame(width: 56, height: 42)
                .accessibilityHidden(true)
                Text(verbatim: cue.text)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color(white: 0.13), in: Capsule())
                    .overlay { Capsule().strokeBorder(tint.opacity(0.7), lineWidth: 1) }
            }
            .frame(width: placement.body.width, height: placement.body.height)
            .offset(x: distance * outward.x, y: distance * outward.y)
            .position(x: placement.body.midX, y: placement.body.midY)
        }
        .task(id: cue) {
            // Move locally toward the new destination without crossing an
            // intervening control or carrying the old marker across the display.
            guard !reduceMotion else { arrived = cue; return }
            withAnimation(.easeOut(duration: 0.22)) { arrived = cue }
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(cue.text)
    }

    private var tint: Color {
        cue.phase == .verified
            ? Color(red: 0.65, green: 0.93, blue: 0.77)
            : Color(red: 1, green: 0.76, blue: 0.60)
    }
}
#endif
