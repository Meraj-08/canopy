import SwiftUI

/// Draws Guide's non-interactive outline and short label around a single target control (SPEC 3.5).
/// Always click-through (`allowsHitTesting(false)`); Guide never clicks or blocks the window.
struct GuideOutlineView: View {
    let target: GuideOutlineTarget
    let canvasSize: CGSize
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let rect = target.rect
        let placeBelow = rect.minY < 42

        ZStack(alignment: .topLeading) {
            // Subtle contrast halo + crisp target outline so the ring stands out on light and dark windows.
            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                .fill(.canopyTarget.opacity(0.10))
                .overlay {
                    RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                        .strokeBorder(.canopySurface.opacity(0.90), lineWidth: 4.5)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                        .strokeBorder(.canopyTarget, lineWidth: 2.5)
                }
                .frame(width: max(16, rect.width + 8), height: max(16, rect.height + 8))
                .position(x: rect.midX, y: rect.midY)

            labelPill
                .position(
                    x: clampedLabelX(for: rect),
                    y: placeBelow ? rect.maxY + 22 : rect.minY - 22
                )
        }
        .frame(width: canvasSize.width, height: canvasSize.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Pointing at \(target.label)")
    }

    private var labelPill: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
        return HStack(spacing: 6) {
            if let step = target.stepNumber {
                Text("\(step)")
                    .font(.canopyCaption)
                    .foregroundStyle(.canopyText)
                    .frame(minWidth: 18, minHeight: 18)
                    .background(.canopyWell, in: .circle)
                    .overlay { Circle().strokeBorder(.canopyTarget.opacity(0.65), lineWidth: 1) }
            } else {
                Image(systemName: "hand.point.up.left.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.canopyTarget)
            }
            Text(target.label)
                .font(.canopyBodyMedium)
                .foregroundStyle(.canopyText)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background {
            if reduceTransparency {
                shape.fill(.canopySurface)
            } else {
                shape.fill(.canopySurface.opacity(0.96))
            }
        }
        .overlay { shape.strokeBorder(.canopyTarget.opacity(0.75), lineWidth: 1.5) }
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
    }

    private func clampedLabelX(for rect: CGRect) -> CGFloat {
        let margin: CGFloat = 72
        guard canvasSize.width > margin * 2 else { return rect.midX }
        return min(max(rect.midX, margin), canvasSize.width - margin)
    }
}
