#if canImport(SwiftUI)
import SwiftUI

/// Renders Skydive/Freefall-class visual guidance annotations (boxes, circles, step badges, answer cards)
/// on a transparent click-through overlay window.
public struct AnnotationOverlayView: View {
    public let annotations: [ScreenAnnotation]
    public let onDismiss: (String) -> Void

    public init(annotations: [ScreenAnnotation], onDismiss: @escaping (String) -> Void = { _ in }) {
        self.annotations = annotations
        self.onDismiss = onDismiss
    }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(annotations) { item in
                annotationView(for: item)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func annotationView(for item: ScreenAnnotation) -> some View {
        let tint = color(named: item.colorName)
        switch item.kind {
        case .box, .ellipse:
            RoundedRectangle(cornerRadius: item.kind == .ellipse ? item.rect.height / 2 : 8)
                .stroke(tint, lineWidth: 2.5)
                .background(tint.opacity(0.08))
                .frame(width: max(item.rect.width, 12), height: max(item.rect.height, 12))
                .overlay(alignment: .topLeading) {
                    if let label = item.label {
                        Text(label)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(tint.opacity(0.92), in: Capsule())
                            .foregroundStyle(.white)
                            .offset(y: -22)
                    }
                }
                .position(x: item.rect.midX, y: item.rect.midY)

        case .circle:
            Circle()
                .stroke(tint, lineWidth: 2.5)
                .frame(width: max(item.rect.width, 16), height: max(item.rect.height, 16))
                .position(x: item.rect.midX, y: item.rect.midY)

        case .step:
            HStack(spacing: 6) {
                Text("\(item.stepNumber ?? 1)")
                    .font(.caption.bold())
                    .frame(width: 22, height: 22)
                    .background(tint, in: Circle())
                    .foregroundStyle(.white)
                if let label = item.label {
                    Text(label)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.ultraThinMaterial, in: Capsule())
                }
            }
            .position(x: item.rect.midX, y: item.rect.midY)

        case .card, .answer, .label:
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(item.kind == .answer ? "Canopy Answer" : "Guide")
                        .font(.caption2.bold())
                        .foregroundStyle(tint)
                    Spacer()
                    Button("×") { onDismiss(item.id) }
                        .buttonStyle(.plain)
                        .font(.caption.bold())
                }
                Text(item.label ?? "")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: 340, alignment: .leading)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(tint.opacity(0.6), lineWidth: 1.5))
            .position(x: item.rect.midX, y: item.rect.midY)

        case .line, .arrow, .stroke, .pen, .marker:
            Path { path in
                path.move(to: item.rect.origin)
                let end = item.endPoint ?? CGPoint(x: item.rect.maxX, y: item.rect.maxY)
                path.addLine(to: end)
            }
            .stroke(tint, style: StrokeStyle(lineWidth: item.kind == .marker ? 10 : 3, lineCap: .round))
            .opacity(item.kind == .marker ? 0.35 : 0.95)
        }
    }

    private func color(named name: String) -> Color {
        switch name.lowercased() {
        case "red": .red
        case "orange": .orange
        case "yellow": .yellow
        case "green": .green
        case "mint": .mint
        case "teal": .teal
        case "blue": .blue
        case "indigo": .indigo
        case "purple": .purple
        case "pink": .pink
        case "white": .white
        case "black": .black
        default: .cyan
        }
    }
}

/// Floating glass confirmation pill for high-impact actions (Send, Delete, Pay, Quit).
public struct ConfirmationPillView: View {
    public let actionSummary: String
    public let secondsRemaining: Int
    public let onConfirm: () -> Void
    public let onCancel: () -> Void

    public init(actionSummary: String, secondsRemaining: Int, onConfirm: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.actionSummary = actionSummary
        self.secondsRemaining = secondsRemaining
        self.onConfirm = onConfirm
        self.onCancel = onCancel
    }

    public var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "shield.lefthalf.filled")
                .foregroundStyle(.orange)
            Text("\(actionSummary) (\(secondsRemaining)s)")
                .font(.callout.weight(.medium))
            Button("Cancel", action: onCancel)
                .buttonStyle(.bordered)
            Button("Allow Now", action: onConfirm)
                .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .shadow(radius: 12)
    }
}
#endif
