#if canImport(SwiftUI)
import SwiftUI

/// Renders Skydive/Freefall-class visual guidance annotations (spotlights, boxes, circles,
/// numbered step badges, answer cards, and a visually distinct click-through pointer)
/// on a transparent click-through overlay window.
public struct AnnotationOverlayView: View {
    public let annotations: [ScreenAnnotation]
    public let spotlights: [GuidanceSpotlight]
    public let stepBadges: [GuidanceStepBadge]
    public let pointer: ClickThroughPointer?
    public let pipCaption: PipAccessibleCaption?
    public let showAccessibleCaptionBanner: Bool
    public let onDismiss: (String) -> Void

    public init(
        annotations: [ScreenAnnotation],
        spotlights: [GuidanceSpotlight] = [],
        stepBadges: [GuidanceStepBadge] = [],
        pointer: ClickThroughPointer? = nil,
        pipCaption: PipAccessibleCaption? = nil,
        showAccessibleCaptionBanner: Bool = false,
        onDismiss: @escaping (String) -> Void = { _ in }
    ) {
        self.annotations = annotations
        self.spotlights = spotlights
        self.stepBadges = stepBadges
        self.pointer = pointer
        self.pipCaption = pipCaption
        self.showAccessibleCaptionBanner = showAccessibleCaptionBanner
        self.onDismiss = onDismiss
    }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(annotations) { item in
                annotationView(for: item)
            }
            ForEach(spotlights) { spotlight in
                spotlightView(for: spotlight)
            }
            ForEach(stepBadges) { badge in
                stepBadgeView(for: badge)
            }
            if let pointer {
                ClickThroughPointerView(pointer: pointer)
            }
            if showAccessibleCaptionBanner, let pipCaption {
                VStack {
                    Spacer()
                    PipCaptionBannerView(caption: pipCaption)
                        .padding(.bottom, 24)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func annotationView(for item: ScreenAnnotation) -> some View {
        let tint = Self.color(named: item.colorName)
        switch item.kind {
        case .spotlight:
            spotlightShapeView(
                rect: item.rect,
                label: item.label,
                stepNumber: item.stepNumber,
                tint: tint
            )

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

        case .stroke where !item.strokes.isEmpty, .pen where !item.strokes.isEmpty,
             .marker where !item.strokes.isEmpty:
            StreamingInkView(item: item, tint: tint)

        case .line, .arrow, .stroke, .pen, .marker:
            let end = item.endPoint ?? CGPoint(x: item.rect.maxX, y: item.rect.maxY)
            ZStack(alignment: .topLeading) {
                Path { path in
                    path.move(to: item.rect.origin)
                    path.addLine(to: end)
                }
                .stroke(tint, style: StrokeStyle(lineWidth: item.kind == .marker ? 10 : 3, lineCap: .round))
                .opacity(item.kind == .marker ? 0.35 : 0.95)
                if item.kind == .stroke, let label = item.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                    let mid = CGPoint(x: (item.rect.origin.x + end.x) / 2, y: (item.rect.origin.y + end.y) / 2)
                    Text(label)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(tint.opacity(0.92), in: Capsule())
                        .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
                        .position(x: mid.x, y: mid.y - 16)
                }
            }
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.accessibilityLabel)

        case .callout:
            calloutView(for: item, tint: tint)

        case .fieldOutline:
            fieldOutlineView(for: item, tint: tint)
        }
    }

    @ViewBuilder
    private func calloutView(for item: ScreenAnnotation, tint: Color) -> some View {
        let trimmed = item.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let stepNumber = item.stepNumber {
                    Text("\(stepNumber)")
                        .font(.caption2.bold())
                        .frame(width: 18, height: 18)
                        .background(tint, in: Circle())
                        .foregroundStyle(.white)
                } else {
                    Circle()
                        .fill(tint)
                        .frame(width: 7, height: 7)
                }
                Text("Guide Note")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(tint)
            }
            if !trimmed.isEmpty {
                Text(trimmed)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.96))
                    .fixedSize(horizontal: false, vertical: true)
                    .lineLimit(4)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: 260, alignment: .leading)
        .background(Color.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(tint.opacity(0.85), lineWidth: 1.5)
        )
        .shadow(color: .black.opacity(0.32), radius: 6, y: 2)
        .position(x: item.rect.midX, y: item.rect.midY)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.accessibilityLabel)
    }

    @ViewBuilder
    private func fieldOutlineView(for item: ScreenAnnotation, tint: Color) -> some View {
        let width = max(item.rect.width, 28)
        let height = max(item.rect.height, 20)
        let trimmed = item.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 8)
                .stroke(tint.opacity(0.3), lineWidth: 5)
                .frame(width: width + 4, height: height + 4)
            RoundedRectangle(cornerRadius: 6)
                .fill(tint.opacity(0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(tint, style: StrokeStyle(lineWidth: 2, dash: [6, 3]))
                )
                .frame(width: width, height: height)
                .overlay(alignment: .topLeading) {
                    if item.stepNumber != nil || !trimmed.isEmpty {
                        HStack(spacing: 4) {
                            if let stepNumber = item.stepNumber {
                                Text("\(stepNumber)")
                                    .font(.caption2.bold())
                                    .frame(width: 16, height: 16)
                                    .background(Color.white, in: Circle())
                                    .foregroundStyle(tint)
                            }
                            if !trimmed.isEmpty {
                                Text(trimmed)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(tint.opacity(0.95), in: Capsule())
                        .shadow(color: .black.opacity(0.28), radius: 2, y: 1)
                        .offset(y: -22)
                    }
                }
        }
        .position(x: item.rect.midX, y: item.rect.midY)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.accessibilityLabel)
    }

    @ViewBuilder
    private func spotlightView(for spotlight: GuidanceSpotlight) -> some View {
        let tint = Self.color(named: spotlight.colorName)
        spotlightShapeView(
            rect: spotlight.rect,
            label: spotlight.label,
            stepNumber: spotlight.stepNumber,
            tint: tint
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spotlightAccessibilityLabel(spotlight))
    }

    private func spotlightAccessibilityLabel(_ spotlight: GuidanceSpotlight) -> String {
        switch (spotlight.stepNumber, spotlight.label) {
        case let (.some(step), .some(label)) where !label.isEmpty:
            return "Spotlight step \(step): \(label)"
        case let (.none, .some(label)) where !label.isEmpty:
            return "Spotlight: \(label)"
        case let (.some(step), _):
            return "Spotlight step \(step)"
        default:
            return "Guidance spotlight"
        }
    }

    @ViewBuilder
    private func spotlightShapeView(rect: CGRect, label: String?, stepNumber: Int?, tint: Color) -> some View {
        let width = max(rect.width, 24)
        let height = max(rect.height, 24)
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 12)
                .stroke(tint.opacity(0.35), lineWidth: 8)
                .blur(radius: 3)
                .frame(width: width + 8, height: height + 8)
            RoundedRectangle(cornerRadius: 10)
                .fill(tint.opacity(0.10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(tint, lineWidth: 2.5)
                )
                .frame(width: width, height: height)
                .overlay(alignment: .topLeading) {
                    if stepNumber != nil || (label?.isEmpty == false) {
                        HStack(spacing: 5) {
                            if let stepNumber {
                                Text("\(stepNumber)")
                                    .font(.caption2.bold())
                                    .frame(width: 18, height: 18)
                                    .background(Color.white, in: Circle())
                                    .foregroundStyle(tint)
                            }
                            if let label, !label.isEmpty {
                                Text(label)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(tint.opacity(0.95), in: Capsule())
                        .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
                        .offset(y: -26)
                    }
                }
        }
        .position(x: rect.midX, y: rect.midY)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func stepBadgeView(for badge: GuidanceStepBadge) -> some View {
        let tint = badge.isCompleted ? Color.green : Self.color(named: badge.colorName)
        HStack(spacing: 6) {
            ZStack {
                if badge.isActive && !badge.isCompleted {
                    Circle()
                        .stroke(tint.opacity(0.45), lineWidth: 3)
                        .frame(width: 28, height: 28)
                }
                Circle()
                    .fill(tint)
                    .frame(width: 22, height: 22)
                if badge.isCompleted {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                } else {
                    Text("\(badge.stepNumber)")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                }
            }
            if !badge.label.isEmpty {
                Text(badge.label)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.75), in: Capsule())
                    .overlay(Capsule().strokeBorder(tint.opacity(0.65), lineWidth: 1))
            }
        }
        .position(x: badge.badgeOrigin.x + 14, y: badge.badgeOrigin.y + 14)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(badge.accessibilityLabel)
    }

    static func color(named name: String) -> Color {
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

/// Draws ink progressively, then stops redrawing once it is complete.
private struct StreamingInkView: View {
    let item: ScreenAnnotation
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Command Line Tools have no plugin for the @State macro.
    private typealias Flag = SwiftUI.State<Bool>
    @Flag private var finished = false

    var body: some View {
        TimelineView(.animation(paused: finished || reduceMotion)) { timeline in
            let elapsed = finished || reduceMotion
                ? Double.infinity : timeline.date.timeIntervalSince1970 - item.createdAt
            Canvas { context, _ in
                var path = Path()
                for stroke in InkReveal.visible(item.strokes, elapsed: elapsed) { path.addLines(stroke) }
                let marker = item.kind == .marker
                func style(_ width: CGFloat) -> StrokeStyle {
                    StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
                }
                // A contrasting edge keeps thin ink readable over any app.
                if !marker {
                    let edge: Color = item.colorName.lowercased() == "white" ? .black : .white
                    context.stroke(path, with: .color(edge.opacity(0.8)), style: style(5.4))
                }
                context.stroke(path, with: .color(tint.opacity(marker ? 0.35 : 1)), style: style(marker ? 12 : 3))
            }
        }
        // Moving ink reuses its id, so a new creation time restarts the reveal.
        .task(id: item.createdAt) {
            finished = false
            let left = item.createdAt + InkReveal.duration(item.strokes) - Date().timeIntervalSince1970
            if left > 0 { try? await Task.sleep(for: .seconds(left)) }
            if !Task.isCancelled { finished = true }
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.accessibilityLabel)
    }
}

/// Visually distinct click-through pointer (distinct from macOS cursor and Drive input pointer).
public struct ClickThroughPointerView: View {
    public let pointer: ClickThroughPointer

    public init(pointer: ClickThroughPointer) {
        self.pointer = pointer
    }

    public var body: some View {
        let tint = AnnotationOverlayView.color(named: pointer.colorName)
        ZStack(alignment: .topLeading) {
            if let rect = pointer.targetRect, rect.width > 0, rect.height > 0 {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(tint.opacity(0.85), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(tint.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
            }

            // Concentric guidance reticle + Canopy directional beacon at targetPoint.
            ZStack {
                Circle()
                    .fill(tint.opacity(0.18))
                    .frame(width: 34, height: 34)
                Circle()
                    .strokeBorder(tint, lineWidth: 2.2)
                    .frame(width: 24, height: 24)
                if pointer.style == .chevron {
                    Image(systemName: "location.north.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .rotationEffect(.degrees(-35))
                        .offset(x: 9, y: 9)
                        .shadow(color: tint, radius: 3)
                } else if pointer.style == .beacon {
                    Circle()
                        .fill(.white)
                        .frame(width: 8, height: 8)
                        .overlay(Circle().stroke(tint, lineWidth: 2))
                } else {
                    Circle()
                        .strokeBorder(.white, lineWidth: 1.5)
                        .frame(width: 12, height: 12)
                }
            }
            .position(pointer.targetPoint)

            if let caption = pointer.caption, !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                HStack(spacing: 5) {
                    if let step = pointer.stepNumber {
                        Text("\(step)")
                            .font(.caption2.bold())
                            .frame(width: 17, height: 17)
                            .background(tint, in: Circle())
                            .foregroundStyle(.white)
                    }
                    Text(caption)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.82), in: Capsule())
                .overlay(Capsule().strokeBorder(tint.opacity(0.8), lineWidth: 1))
                .shadow(color: .black.opacity(0.35), radius: 4, y: 2)
                .position(x: pointer.targetPoint.x + 26, y: pointer.targetPoint.y + 30)
            }
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(pointer.accessibilityDescription)
    }
}

/// Accessible written caption pill paired with every Pip state.
public struct PipCaptionBannerView: View {
    public let caption: PipAccessibleCaption

    public init(caption: PipAccessibleCaption) {
        self.caption = caption
    }

    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: caption.state.symbolName)
                .font(.caption.weight(.bold))
                .foregroundStyle(.cyan)
            Text(caption.headline)
                .font(.caption.bold())
                .foregroundStyle(.white)
            Text("·")
                .foregroundStyle(.white.opacity(0.6))
            Text(caption.caption)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.95))
                .lineLimit(2)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.black.opacity(0.78), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(caption.accessibilityLabel)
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
