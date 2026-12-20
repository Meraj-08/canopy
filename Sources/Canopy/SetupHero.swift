import SwiftUI

// Decorative sky-band illustrations and primary button styling for Canopy onboarding.
// All hero art is hidden from VoiceOver and non-interactive; every fact it depicts
// is presented as real text and controls inside each step page.

private enum SetupHeroPalette {
    // Light mode echoes the reference sky band (blue -> soft periwinkle -> warm peach).
    static let skyLight: [Color] = [
        Color(setupHex: 0x8EB5F0),
        Color(setupHex: 0xC6D6F0),
        Color(setupHex: 0xF7D7BE),
        Color(setupHex: 0xF4B48F),
    ]

    // Dark mode shifts smoothly to deep twilight blue -> indigo -> dusky peach.
    static let skyDark: [Color] = [
        Color(setupHex: 0x121A33),
        Color(setupHex: 0x1E2747),
        Color(setupHex: 0x3B2E4A),
        Color(setupHex: 0x5A3542),
    ]

    // Button fills verified against #FFFFFF text for WCAG AA (>= 4.5:1):
    // #D44215 -> 4.58:1, #C93C12 -> 5.07:1, #B8330D -> 5.97:1.
    static let actionTop = Color(setupHex: 0xD44215)
    static let actionBase = Color(setupHex: 0xC93C12)
    static let actionBottom = Color(setupHex: 0xB8330D)
    static let actionGlow = Color(setupHex: 0xF2642A)

    static let lightInk = Color(setupHex: 0x15171C)
    static let darkInk = Color(setupHex: 0xF3F4F7)
    static let mutedLight = Color(setupHex: 0x50555F)
    static let mutedDark = Color(setupHex: 0xB4B9C4)

    static func sky(_ scheme: ColorScheme) -> LinearGradient {
        LinearGradient(
            colors: scheme == .dark ? skyDark : skyLight,
            startPoint: .top,
            endPoint: .bottom
        )
    }

    static func pillFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(setupHex: 0x222634).opacity(0.84)
            : Color.white.opacity(0.86)
    }

    static func pillBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.20)
            : Color.white.opacity(0.92)
    }

    static func ink(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? darkInk : lightInk
    }

    static func mutedInk(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? mutedDark : mutedLight
    }

    static func cardFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(setupHex: 0x1C202C).opacity(0.92)
            : Color.white.opacity(0.95)
    }

    static func cardLine(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.14)
            : Color(setupHex: 0xD5D8DE)
    }
}

private extension Color {
    init(setupHex rgb: UInt32) {
        self.init(
            .sRGB,
            red: Double((rgb >> 16) & 0xFF) / 255.0,
            green: Double((rgb >> 8) & 0xFF) / 255.0,
            blue: Double(rgb & 0xFF) / 255.0
        )
    }
}

// MARK: - Primary Button Style

/// Glowing warm-orange primary button with WCAG AA white-on-orange contrast,
/// subtle hover bloom, pressed feedback, disabled state, and Reduce Motion support.
struct SetupPrimaryStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SetupPrimaryButtonBody(configuration: configuration)
    }
}

private struct SetupPrimaryButtonBody: View {
    let configuration: ButtonStyle.Configuration
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @SetupState private var isHovered = false

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
    }

    private var fillGradient: LinearGradient {
        let topColor = (isHovered && isEnabled && !configuration.isPressed)
            ? SetupHeroPalette.actionTop
            : (configuration.isPressed ? SetupHeroPalette.actionBase : SetupHeroPalette.actionTop)
        let bottomColor = configuration.isPressed
            ? SetupHeroPalette.actionBottom
            : SetupHeroPalette.actionBase
        return LinearGradient(
            colors: [topColor, bottomColor],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var glowOpacity: Double {
        guard isEnabled else { return 0 }
        if configuration.isPressed { return colorScheme == .dark ? 0.34 : 0.24 }
        if isHovered { return colorScheme == .dark ? 0.56 : 0.44 }
        return colorScheme == .dark ? 0.42 : 0.30
    }

    private var glowRadius: CGFloat {
        if configuration.isPressed { return 6 }
        if isHovered { return 14 }
        return 10
    }

    private var glowYOffset: CGFloat {
        configuration.isPressed ? 2 : 5
    }

    var body: some View {
        configuration.label
            .font(.system(.body, weight: .bold))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 20)
            .frame(minHeight: 38)
            .background(shape.fill(fillGradient))
            .overlay(
                shape.stroke(
                    Color.white.opacity(isEnabled ? (colorScheme == .dark ? 0.26 : 0.22) : 0.08),
                    lineWidth: 0.75
                )
            )
            .shadow(
                color: SetupHeroPalette.actionGlow.opacity(glowOpacity),
                radius: glowRadius,
                x: 0,
                y: glowYOffset
            )
            .scaleEffect(!reduceMotion && configuration.isPressed && isEnabled ? 0.985 : 1.0)
            .offset(y: (!reduceMotion && isHovered && isEnabled && !configuration.isPressed) ? -0.5 : 0)
            .opacity(isEnabled ? (configuration.isPressed ? 0.94 : 1.0) : 0.45)
            .contentShape(shape)
            .onHover { hovering in
                isHovered = hovering
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovered)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: configuration.isPressed)
    }
}

// MARK: - Hero Band

/// Full-width decorative header illustration for Canopy's onboarding flow.
/// Expected `page` values: "agent", "share", "permissions", "voice", "practice".
struct SetupHero: View {
    let page: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @SetupState private var floatPhase = false

    var body: some View {
        ZStack {
            SetupHeroPalette.sky(colorScheme)

            // Soft warm halo behind the centered illustration, matching the sky warmth.
            RadialGradient(
                colors: [
                    Color(setupHex: colorScheme == .dark ? 0xD97757 : 0xFFF3E4)
                        .opacity(colorScheme == .dark ? 0.26 : 0.55),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.5, y: 0.86),
                startRadius: 8,
                endRadius: 145
            )

            heroIllustration
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06))
                .frame(height: 0.5)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 3.4).repeatForever(autoreverses: true)) {
                floatPhase = true
            }
        }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced {
                floatPhase = false
            }
        }
    }

    @ViewBuilder
    private var heroIllustration: some View {
        switch page {
        case "agent":
            AgentHeroArt(scheme: colorScheme, floatPhase: floatPhase, reduceMotion: reduceMotion)
        case "share":
            ShareHeroArt(scheme: colorScheme, floatPhase: floatPhase, reduceMotion: reduceMotion)
        case "permissions":
            PermissionsHeroArt(scheme: colorScheme, floatPhase: floatPhase, reduceMotion: reduceMotion)
        case "voice":
            VoiceHeroArt(scheme: colorScheme, floatPhase: floatPhase, reduceMotion: reduceMotion)
        case "practice":
            PracticeHeroArt(scheme: colorScheme, floatPhase: floatPhase, reduceMotion: reduceMotion)
        default:
            PipHeroCloud(expression: .calm, width: 66)
                .offset(y: 18)
        }
    }
}

// MARK: - Shared Hero Primitives

private struct HeroPill: View {
    let text: String
    var icon: String? = nil
    let scheme: ColorScheme
    var compact = false

    var body: some View {
        HStack(spacing: compact ? 4 : 5) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: compact ? 9.5 : 10.5, weight: .semibold))
                    .foregroundStyle(SetupHeroPalette.ink(scheme).opacity(0.80))
            }
            Text(text)
                .font(.system(size: compact ? 11 : 12, weight: .semibold))
                .foregroundStyle(SetupHeroPalette.ink(scheme))
        }
        .padding(.horizontal, compact ? 10 : 12)
        .frame(height: compact ? 24 : 28)
        .background(Capsule().fill(SetupHeroPalette.pillFill(scheme)))
        .overlay(Capsule().stroke(SetupHeroPalette.pillBorder(scheme), lineWidth: 1))
        .shadow(
            color: Color.black.opacity(scheme == .dark ? 0.28 : 0.11),
            radius: 7,
            x: 0,
            y: 3
        )
        .fixedSize()
    }
}

private struct MiniTrafficDots: View {
    var size: CGFloat = 6.5

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(Color(setupHex: 0xFF5F57)).frame(width: size, height: size)
            Circle().fill(Color(setupHex: 0xFEBC2E)).frame(width: size, height: size)
            Circle().fill(Color(setupHex: 0x28C840)).frame(width: size, height: size)
        }
    }
}

private struct PipHeroCloud: View {
    enum Expression {
        case calm
        case listening
        case smiling
    }

    var expression: Expression = .calm
    var width: CGFloat = 64
    var showRim = true

    private var height: CGFloat { width * (42.0 / 56.0) }

    var body: some View {
        let scale = width / 56.0
        ZStack {
            // Soft shaded cloud body reusing Canopy's exact CloudOutline proportions.
            Canvas { context, size in
                let rect = CGRect(origin: .zero, size: size)
                let silhouette = CloudOutline().path(in: rect)
                context.clip(to: silhouette)
                context.scaleBy(x: size.width / 56, y: size.height / 42)
                let bounds = Path(CGRect(x: 0, y: 0, width: 56, height: 42))

                // Base peach-to-coral warmth.
                context.fill(bounds, with: .linearGradient(Gradient(colors: [
                    Color(setupHex: 0xFFD9B9),
                    Color(setupHex: 0xFFBD96),
                    Color(setupHex: 0xFDAE89),
                    Color(setupHex: 0xFF9B87),
                    Color(setupHex: 0xFA777E),
                ]), startPoint: CGPoint(x: 0, y: 10), endPoint: CGPoint(x: 56, y: 31)))

                // Soft shoulder reflections.
                context.fill(bounds, with: .linearGradient(Gradient(colors: [
                    Color(setupHex: 0xFFEEE1),
                    Color(setupHex: 0xFFDFC6).opacity(0),
                ]), startPoint: CGPoint(x: 6, y: 14), endPoint: CGPoint(x: 15, y: 20)))
                context.fill(bounds, with: .linearGradient(Gradient(colors: [
                    Color(setupHex: 0xFFCFC6),
                    Color(setupHex: 0xFFAAA4).opacity(0),
                ]), startPoint: CGPoint(x: 51, y: 12), endPoint: CGPoint(x: 42, y: 21)))

                // Upper crown highlight.
                let crown = Path(ellipseIn: CGRect(x: 11.6, y: 0, width: 32.5, height: 39))
                context.fill(crown, with: .linearGradient(Gradient(stops: [
                    .init(color: Color(setupHex: 0xFFE3DD), location: 0),
                    .init(color: Color(setupHex: 0xFFBB91), location: 0.51),
                    .init(color: Color(setupHex: 0xFFB78C).opacity(0), location: 1),
                ]), startPoint: .zero, endPoint: CGPoint(x: 0, y: 20)))
                context.fill(crown, with: .radialGradient(Gradient(colors: [
                    Color(setupHex: 0xFFFCF7),
                    Color(setupHex: 0xFFEDCE).opacity(0.84),
                    Color(setupHex: 0xFFDAAA).opacity(0),
                ]), center: CGPoint(x: 18, y: 4), startRadius: 1, endRadius: 13))
                context.fill(crown, with: .radialGradient(Gradient(colors: [
                    Color(setupHex: 0xFF927F).opacity(0.75),
                    Color(setupHex: 0xFF9A81).opacity(0),
                ]), center: CGPoint(x: 39, y: 13), startRadius: 1, endRadius: 13))

                // Cool diffuse lavender bounce across the base.
                context.fill(bounds, with: .linearGradient(Gradient(stops: [
                    .init(color: Color(setupHex: 0xFF8889).opacity(0), location: 0),
                    .init(color: Color(setupHex: 0xF78086).opacity(0.32), location: 0.48),
                    .init(color: Color(setupHex: 0xD476A1).opacity(0.66), location: 0.8),
                    .init(color: Color(setupHex: 0x9D7FC1), location: 1),
                ]), startPoint: CGPoint(x: 0, y: 25), endPoint: CGPoint(x: 0, y: 42)))
                context.fill(bounds, with: .radialGradient(Gradient(colors: [
                    Color(setupHex: 0xFF686F).opacity(0.68),
                    Color(setupHex: 0xFF6076).opacity(0),
                ]), center: CGPoint(x: 48, y: 35), startRadius: 1, endRadius: 19))

                // Subtle bottom contact shading.
                context.translateBy(x: 27, y: 42.5)
                context.scaleBy(x: 1, y: 0.20)
                context.fill(
                    Path(ellipseIn: CGRect(x: -24, y: -24, width: 48, height: 48)),
                    with: .radialGradient(
                        Gradient(colors: [
                            Color(setupHex: 0x606AC9),
                            Color(setupHex: 0x9070BC).opacity(0),
                        ]),
                        center: .zero,
                        startRadius: 1,
                        endRadius: 24
                    )
                )
            }
            .frame(width: width, height: height)
            .overlay {
                if showRim {
                    CloudOutline()
                        .stroke(Color.white.opacity(0.88), lineWidth: max(1.4, 1.8 * scale))
                }
            }
            .shadow(color: Color(setupHex: 0x8F4A38).opacity(0.26), radius: 10 * scale, x: 0, y: 5 * scale)
            .shadow(color: Color.black.opacity(0.14), radius: 3 * scale, x: 0, y: 2 * scale)

            // Face positioned to match CanopyHUDCloud gaze.
            let eyeHeight: CGFloat = (expression == .listening ? 8.1 : 7.0) * scale
            let eyeWidth: CGFloat = 4.0 * scale
            let eyeSpacing: CGFloat = 5.5 * scale
            let eyeYOffset: CGFloat = (expression == .listening ? 1.8 : 2.8) * scale

            VStack(spacing: 2.2 * scale) {
                HStack(spacing: eyeSpacing) {
                    eyeCapsule(width: eyeWidth, height: eyeHeight)
                    eyeCapsule(width: eyeWidth, height: eyeHeight)
                }
                if expression == .smiling {
                    Path { path in
                        let w = 7.6 * scale
                        let h = 2.8 * scale
                        path.move(to: CGPoint(x: 0, y: 0))
                        path.addQuadCurve(to: CGPoint(x: w, y: 0), control: CGPoint(x: w / 2, y: h))
                    }
                    .stroke(
                        Color(setupHex: 0x262222),
                        style: StrokeStyle(lineWidth: 1.5 * scale, lineCap: .round)
                    )
                    .frame(width: 7.6 * scale, height: 2.8 * scale)
                }
            }
            .offset(x: 0.7 * scale, y: eyeYOffset)
        }
        .frame(width: width, height: height)
    }

    private func eyeCapsule(width: CGFloat, height: CGFloat) -> some View {
        Capsule()
            .fill(
                LinearGradient(
                    colors: [
                        Color(setupHex: 0x262222),
                        Color(setupHex: 0x373333),
                        Color(setupHex: 0x1E1C1C),
                    ],
                    startPoint: .top,
                    endPoint: .bottomTrailing
                )
            )
            .frame(width: width, height: height)
            .shadow(color: .white.opacity(0.45), radius: 0.3, y: 0.35)
    }
}

// MARK: - 1. Agent Hero (Freefall Screenshot Reference Layout)

private struct AgentHeroArt: View {
    let scheme: ColorScheme
    let floatPhase: Bool
    let reduceMotion: Bool

    private func bob(_ delta: CGFloat) -> CGFloat {
        reduceMotion ? 0 : (floatPhase ? delta : -delta)
    }

    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width
            let h = proxy.size.height
            let cx = w * 0.5
            let spread = min(max(w * 0.30, 118), 178)

            ZStack {
                // Staggered translucent pills echoing Freefall's onboarding header.
                HeroPill(text: "Local", scheme: scheme)
                    .position(x: cx, y: h * 0.21 + bob(2.0))

                HeroPill(text: "OpenRouter", scheme: scheme)
                    .position(x: cx - spread * 0.88, y: h * 0.38 + bob(-2.2))

                HeroPill(text: "Anthropic", scheme: scheme)
                    .position(x: cx + spread * 0.62, y: h * 0.37 + bob(1.8))

                HeroPill(text: "OpenAI", scheme: scheme)
                    .position(x: cx - spread * 0.51, y: h * 0.62 + bob(1.6))

                HeroPill(text: "Gemini", scheme: scheme)
                    .position(x: cx + spread * 0.96, y: h * 0.61 + bob(-1.9))

                // Centered shaded Canopy Pip cloud in place of Freefall's orange drop.
                PipHeroCloud(expression: .calm, width: 66)
                    .position(x: cx, y: h * 0.77 + bob(-1.4))
            }
        }
    }
}

// MARK: - 2. Share Hero (Active Window -> Flow -> Destination Pills)

private struct ShareHeroArt: View {
    let scheme: ColorScheme
    let floatPhase: Bool
    let reduceMotion: Bool

    private func bob(_ delta: CGFloat) -> CGFloat {
        reduceMotion ? 0 : (floatPhase ? delta : -delta)
    }

    var body: some View {
        HStack(spacing: 16) {
            ZStack {
                // Subtle veiled background rectangle symbolizing unshared apps staying private.
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.black.opacity(scheme == .dark ? 0.48 : 0.24))
                    .frame(width: 112, height: 68)
                    .offset(x: -24, y: -12)

                // Mini active window card.
                VStack(alignment: .leading, spacing: 0) {
                    MiniTrafficDots(size: 5.5)
                        .padding(.leading, 8)
                        .padding(.top, 7)
                    HStack(alignment: .top, spacing: 6) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(SetupHeroPalette.ink(scheme).opacity(0.08))
                            .frame(width: 34, height: 42)
                        VStack(alignment: .leading, spacing: 5) {
                            Capsule().fill(SetupHeroPalette.ink(scheme).opacity(0.14)).frame(width: 68, height: 4)
                            Capsule().fill(SetupHeroPalette.ink(scheme).opacity(0.11)).frame(width: 54, height: 4)
                            Capsule().fill(SetupHeroPalette.ink(scheme).opacity(0.11)).frame(width: 62, height: 4)
                            Capsule().fill(SetupHeroPalette.ink(scheme).opacity(0.09)).frame(width: 40, height: 4)
                        }
                    }
                    .padding(8)
                }
                .frame(width: 132, height: 78, alignment: .topLeading)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(SetupHeroPalette.cardFill(scheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(SetupHeroPalette.cardLine(scheme), lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(scheme == .dark ? 0.34 : 0.14), radius: 10, y: 5)

                HeroPill(text: "Active app", scheme: scheme, compact: true)
                    .offset(y: 42)

                PipHeroCloud(expression: .calm, width: 38, showRim: true)
                    .offset(x: -64, y: 24 + bob(-1.5))
            }
            .padding(.leading, 18)

            // Dotted directional flow arrow.
            HStack(spacing: 4) {
                ForEach(0..<4, id: \.self) { index in
                    Circle()
                        .fill(Color.white.opacity(scheme == .dark ? 0.72 : 0.92))
                        .frame(width: 4.5, height: 4.5)
                        .opacity(reduceMotion ? 0.9 : (floatPhase && index.isMultiple(of: 2) ? 0.45 : 0.95))
                }
                Image(systemName: "arrowtriangle.right.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.white.opacity(scheme == .dark ? 0.85 : 0.96))
            }

            // Stacked destination pills.
            VStack(alignment: .leading, spacing: 6) {
                HeroPill(text: "This Mac", icon: "desktopcomputer", scheme: scheme, compact: true)
                    .offset(y: bob(1.2))
                HeroPill(text: "Selected AI", icon: "sparkles", scheme: scheme, compact: true)
                    .offset(x: 10, y: bob(-1.0))
                HeroPill(text: "Consent first", icon: "hand.raised.fill", scheme: scheme, compact: true)
                    .offset(y: bob(1.0))
            }
        }
        .offset(y: -2)
    }
}

// MARK: - 3. Permissions Hero (Status-Neutral Capability Tiles)

private struct PermissionsHeroArt: View {
    let scheme: ColorScheme
    let floatPhase: Bool
    let reduceMotion: Bool

    private func bob(_ delta: CGFloat) -> CGFloat {
        reduceMotion ? 0 : (floatPhase ? delta : -delta)
    }

    var body: some View {
        ZStack {
            // Soft peeking Pip cloud anchors the brand behind the three tiles.
            PipHeroCloud(expression: .calm, width: 48)
                .offset(y: 44 + bob(-1.2))
                .opacity(0.92)

            HStack(spacing: 22) {
                capabilityTile(icon: "hand.tap.fill", word: "Act")
                    .offset(y: -4 + bob(1.6))
                capabilityTile(icon: "rectangle.dashed.badge.record", word: "See")
                    .offset(y: -12 + bob(-1.8))
                capabilityTile(icon: "mic.fill", word: "Hear")
                    .offset(y: -4 + bob(1.4))
            }
        }
    }

    private func capabilityTile(icon: String, word: String) -> some View {
        VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(SetupHeroPalette.cardFill(scheme))
                    .overlay(
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .stroke(SetupHeroPalette.pillBorder(scheme), lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(scheme == .dark ? 0.30 : 0.13), radius: 9, y: 4)
                Image(systemName: icon)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(SetupHeroPalette.ink(scheme))
            }
            .frame(width: 58, height: 58)

            HeroPill(text: word, scheme: scheme, compact: true)
        }
    }
}

// MARK: - 4. Voice Hero (Input-Only Voice & Written Replies)

private struct VoiceHeroArt: View {
    let scheme: ColorScheme
    let floatPhase: Bool
    let reduceMotion: Bool

    private let leftHeights: [CGFloat] = [10, 18, 28, 16, 24]
    private let rightHeights: [CGFloat] = [24, 16, 28, 18, 10]

    private func bob(_ delta: CGFloat) -> CGFloat {
        reduceMotion ? 0 : (floatPhase ? delta : -delta)
    }

    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width
            let h = proxy.size.height
            let cx = w * 0.5
            let spread = min(max(w * 0.29, 114), 174)

            ZStack {
                // Floating pills highlighting input-only voice & written replies.
                HeroPill(text: "Voice in", icon: "mic.fill", scheme: scheme, compact: true)
                    .position(x: cx - spread * 0.88, y: h * 0.26 + bob(-1.8))

                HeroPill(text: "Written replies", icon: "text.bubble.fill", scheme: scheme, compact: true)
                    .position(x: cx + spread * 0.86, y: h * 0.26 + bob(1.8))

                HeroPill(text: "Review text", scheme: scheme, compact: true)
                    .position(x: cx - spread * 0.82, y: h * 0.72 + bob(1.4))

                HeroPill(text: "No auto-listen", scheme: scheme, compact: true)
                    .position(x: cx + spread * 0.84, y: h * 0.72 + bob(-1.4))

                // Centered attentive Pip cloud flanked by decorative waveform bars.
                HStack(spacing: 14) {
                    waveform(heights: leftHeights, phaseFlip: false)
                    PipHeroCloud(expression: .listening, width: 62)
                        .offset(y: bob(-1.2))
                    waveform(heights: rightHeights, phaseFlip: true)
                }
                .position(x: cx, y: h * 0.52)
            }
        }
    }

    private func waveform(heights: [CGFloat], phaseFlip: Bool) -> some View {
        HStack(spacing: 4) {
            ForEach(heights.indices, id: \.self) { index in
                let base = heights[index]
                let animated: CGFloat = {
                    guard !reduceMotion else { return base }
                    let even = index.isMultiple(of: 2)
                    let expand = phaseFlip ? (floatPhase ? !even : even) : (floatPhase ? even : !even)
                    return expand ? base * 1.18 : base * 0.72
                }()
                Capsule()
                    .fill(
                        scheme == .dark
                            ? Color.white.opacity(0.68)
                            : Color.white.opacity(0.90)
                    )
                    .frame(width: 4, height: animated)
                    .shadow(color: Color.black.opacity(scheme == .dark ? 0.25 : 0.08), radius: 2, y: 1)
            }
        }
    }
}

// MARK: - 5. Practice Hero (Safe Disposable Sandbox Window + Pip)

private struct PracticeHeroArt: View {
    let scheme: ColorScheme
    let floatPhase: Bool
    let reduceMotion: Bool

    private func bob(_ delta: CGFloat) -> CGFloat {
        reduceMotion ? 0 : (floatPhase ? delta : -delta)
    }

    var body: some View {
        ZStack {
            // Compact mini sandbox window card.
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    MiniTrafficDots(size: 6.5)
                    Text("Practice: Sandbox")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(SetupHeroPalette.ink(scheme))
                        .padding(.leading, 4)
                    Spacer()
                }

                // Decorative read-only command preview bar.
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(SetupHeroPalette.mutedInk(scheme))
                    Text("Find sample note")
                        .font(.system(size: 11))
                        .foregroundStyle(SetupHeroPalette.mutedInk(scheme))
                    Spacer()
                }
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(scheme == .dark ? Color.white.opacity(0.06) : Color(setupHex: 0xF4F6F9))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(SetupHeroPalette.cardLine(scheme), lineWidth: 1)
                )

                HStack(spacing: 5) {
                    Circle()
                        .fill(SetupHeroPalette.actionBase.opacity(0.75))
                        .frame(width: 5, height: 5)
                    Text("Safe disposable target")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(SetupHeroPalette.mutedInk(scheme))
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 11)
            .frame(width: 268)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(SetupHeroPalette.cardFill(scheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(SetupHeroPalette.cardLine(scheme), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(scheme == .dark ? 0.34 : 0.14), radius: 14, y: 7)
            .offset(x: -24, y: 4)

            // Floating speech pill and smiling Pip cloud beside the sandbox window.
            HeroPill(text: "Dry run", icon: "play.fill", scheme: scheme, compact: true)
                .offset(x: 132, y: -28 + bob(1.5))

            PipHeroCloud(expression: .smiling, width: 58)
                .offset(x: 132, y: 20 + bob(-1.8))
        }
    }
}
