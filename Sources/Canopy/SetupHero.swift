import SwiftUI

// Original Canopy onboarding hero band and primary button styling.
// Inspired by Canopy's luminous blue Dock icon and warm dimensional Pip cloud.
// All hero art is decorative, non-interactive, and hidden from VoiceOver;
// every factual status and control lives in the step pages themselves.

private enum CanopyHeroPalette {
    // Coordinated brand accents (shared with Astra's onboarding shell).
    static let primaryBlue = Color(heroHex: 0x1557D8)
    static let darkAccentBlue = Color(heroHex: 0x428AFF)

    // Primary button stops verified against #FFFFFF text for WCAG AA (>= 4.5:1):
    // #1F63E8 -> 5.24:1, #1B5CE0 -> 5.75:1, #1557D8 -> 6.20:1,
    // #0F46B5 -> 8.19:1, #0D3C9B -> 9.83:1.
    static let buttonTopLight = Color(heroHex: 0x1F63E8)
    static let buttonTopDark = Color(heroHex: 0x1B5CE0)
    static let buttonMid = Color(heroHex: 0x1557D8)
    static let buttonBottom = Color(heroHex: 0x0F46B5)
    static let buttonPressedBottom = Color(heroHex: 0x0D3C9B)

    // Luminous blue Dock-inspired sky depth (no peach sunset, no orange glow).
    static let skyLight: [Color] = [
        Color(heroHex: 0x1342B8),
        Color(heroHex: 0x1D5CE0),
        Color(heroHex: 0x3578F0),
        Color(heroHex: 0x5B9BFF),
    ]

    static let skyDark: [Color] = [
        Color(heroHex: 0x081330),
        Color(heroHex: 0x0E2052),
        Color(heroHex: 0x142F75),
        Color(heroHex: 0x1C4196),
    ]

    static func sky(_ scheme: ColorScheme) -> LinearGradient {
        LinearGradient(
            colors: scheme == .dark ? skyDark : skyLight,
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static func glassSurface(_ scheme: ColorScheme, opacity: Double? = nil) -> Color {
        if let opacity {
            return scheme == .dark
                ? Color(heroHex: 0x142246).opacity(opacity)
                : Color.white.opacity(opacity)
        }
        return scheme == .dark
            ? Color(heroHex: 0x15254D).opacity(0.68)
            : Color.white.opacity(0.24)
    }

    static func cardSurface(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(heroHex: 0x111E3D).opacity(0.86)
            : Color.white.opacity(0.92)
    }

    static func glassStroke(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(heroHex: 0x80B3FF).opacity(0.28)
            : Color.white.opacity(0.46)
    }

    static func cardStroke(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(heroHex: 0x80B3FF).opacity(0.24)
            : Color.white.opacity(0.85)
    }

    static func cardInk(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(heroHex: 0xEDF3FF) : Color(heroHex: 0x10203E)
    }

    static func cardMutedInk(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(heroHex: 0x9CB4DC) : Color(heroHex: 0x526586)
    }

    static func pipShadow(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(heroHex: 0x040B1F).opacity(0.50)
            : Color(heroHex: 0x0A2463).opacity(0.32)
    }
}

private extension Color {
    init(heroHex rgb: UInt32) {
        self.init(
            .sRGB,
            red: Double((rgb >> 16) & 0xFF) / 255.0,
            green: Double((rgb >> 8) & 0xFF) / 255.0,
            blue: Double(rgb & 0xFF) / 255.0
        )
    }
}

// MARK: - Primary Button Style

/// Deep Canopy blue primary button with WCAG AA white text contrast,
/// subtle luminous hover bloom, pressed feedback, disabled state, and Reduce Motion support.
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
    @State private var isHovered = false

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
    }

    private var fillGradient: LinearGradient {
        let top = colorScheme == .dark
            ? CanopyHeroPalette.buttonTopDark
            : CanopyHeroPalette.buttonTopLight
        let bottom = configuration.isPressed
            ? CanopyHeroPalette.buttonPressedBottom
            : CanopyHeroPalette.buttonBottom
        return LinearGradient(
            colors: [
                configuration.isPressed ? CanopyHeroPalette.buttonMid : top,
                bottom,
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var rimColor: Color {
        guard isEnabled else { return Color.white.opacity(0.08) }
        if colorScheme == .dark {
            return CanopyHeroPalette.darkAccentBlue.opacity(isHovered ? 0.72 : 0.48)
        }
        return Color.white.opacity(isHovered ? 0.34 : 0.22)
    }

    private var shadowColor: Color {
        colorScheme == .dark
            ? CanopyHeroPalette.darkAccentBlue
            : CanopyHeroPalette.primaryBlue
    }

    private var shadowOpacity: Double {
        guard isEnabled else { return 0 }
        if configuration.isPressed { return colorScheme == .dark ? 0.24 : 0.18 }
        if isHovered { return colorScheme == .dark ? 0.44 : 0.32 }
        return colorScheme == .dark ? 0.30 : 0.22
    }

    private var shadowRadius: CGFloat {
        if configuration.isPressed { return 4 }
        if isHovered { return 11 }
        return 7
    }

    var body: some View {
        configuration.label
            .font(.system(.body, weight: .bold))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 20)
            .frame(minHeight: 38)
            .background(shape.fill(fillGradient))
            .overlay(shape.stroke(rimColor, lineWidth: 0.9))
            .shadow(
                color: shadowColor.opacity(shadowOpacity),
                radius: shadowRadius,
                x: 0,
                y: configuration.isPressed ? 1 : 4
            )
            .scaleEffect(!reduceMotion && configuration.isPressed && isEnabled ? 0.985 : 1.0)
            .offset(y: (!reduceMotion && isHovered && isEnabled && !configuration.isPressed) ? -0.5 : 0)
            .opacity(isEnabled ? (configuration.isPressed ? 0.94 : 1.0) : 0.42)
            .contentShape(shape)
            .onHover { hovering in
                isHovered = hovering
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovered)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: configuration.isPressed)
    }
}

// MARK: - Hero Band

/// Full-width 150pt decorative desktop scene for Canopy's onboarding flow.
/// Expected `page` values: "agent", "share", "permissions", "voice", "practice".
/// `practiceStep` reflects real local practice progress:
/// 0 idle, 1 guiding, 2 preview, 3 working, 4 stopped, 5 verified, 6 undone.
struct SetupHero: View {
    let page: String
    var practiceStep: Int = 0

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var floatPhase = false

    var body: some View {
        ZStack {
            CanopyHeroBackdrop(scheme: colorScheme)
            heroScene
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(
                    colorScheme == .dark
                        ? Color(heroHex: 0x80B3FF).opacity(0.18)
                        : Color.white.opacity(0.28)
                )
                .frame(height: 0.5)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 3.6).repeatForever(autoreverses: true)) {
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
    private var heroScene: some View {
        switch page {
        case "agent":
            AgentDesktopScene(scheme: colorScheme, floatPhase: floatPhase, reduceMotion: reduceMotion)
        case "share":
            ShareBoundaryScene(scheme: colorScheme, floatPhase: floatPhase, reduceMotion: reduceMotion)
        case "permissions":
            PermissionsSurfaceScene(scheme: colorScheme, floatPhase: floatPhase, reduceMotion: reduceMotion)
        case "voice":
            VoiceToReplyScene(scheme: colorScheme, floatPhase: floatPhase, reduceMotion: reduceMotion)
        case "practice":
            PracticeSandboxScene(
                step: practiceStep,
                scheme: colorScheme,
                floatPhase: floatPhase,
                reduceMotion: reduceMotion
            )
        default:
            NativePipHero(activity: .idle, scale: 1.32, scheme: colorScheme)
        }
    }
}

// MARK: - Backdrop & Native Pip Wrapper

private struct CanopyHeroBackdrop: View {
    let scheme: ColorScheme

    var body: some View {
        ZStack {
            CanopyHeroPalette.sky(scheme)

            // Crisp luminous upper-left bloom echoing the blue Dock icon lighting.
            RadialGradient(
                colors: [
                    Color(heroHex: scheme == .dark ? 0x428AFF : 0x9BC4FF)
                        .opacity(scheme == .dark ? 0.30 : 0.42),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.22, y: 0.10),
                startRadius: 10,
                endRadius: 280
            )

            // Subtle lower-center atmospheric lift beneath Pip.
            RadialGradient(
                colors: [
                    Color(heroHex: scheme == .dark ? 0x2F6BFF : 0xDCEBFF)
                        .opacity(scheme == .dark ? 0.26 : 0.38),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.50, y: 0.88),
                startRadius: 8,
                endRadius: 210
            )

            // Faint curved horizon depth arcs for clean original desktop atmosphere.
            Canvas { context, size in
                let lineColor = Color.white.opacity(scheme == .dark ? 0.065 : 0.11)
                let arc1 = Path(ellipseIn: CGRect(
                    x: -size.width * 0.18,
                    y: size.height * 0.62,
                    width: size.width * 1.36,
                    height: size.height * 1.5
                ))
                context.stroke(arc1, with: .color(lineColor), lineWidth: 1)

                let arc2 = Path(ellipseIn: CGRect(
                    x: -size.width * 0.06,
                    y: size.height * 0.76,
                    width: size.width * 1.12,
                    height: size.height * 1.25
                ))
                context.stroke(arc2, with: .color(lineColor.opacity(0.75)), lineWidth: 0.75)

                // Soft vertical perspective ticks suggesting a subtle desktop plane.
                let gridColor = Color.white.opacity(scheme == .dark ? 0.03 : 0.05)
                let columns = 8
                for i in 1..<columns {
                    let x = size.width * CGFloat(i) / CGFloat(columns)
                    var path = Path()
                    path.move(to: CGPoint(x: x, y: size.height * 0.78))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                    context.stroke(path, with: .color(gridColor), lineWidth: 0.6)
                }
            }
        }
    }
}

/// Hosts Canopy's real native `CanopyHUDCloud` with consistent soft blue-tinted depth.
/// No face restyling or hard sticker outline.
private struct NativePipHero: View {
    let activity: HUDActivity
    var scale: CGFloat = 1.32
    let scheme: ColorScheme

    var body: some View {
        CanopyHUDCloud(activity: activity)
            .scaleEffect(scale)
            .frame(width: 67.2 * scale, height: 50.4 * scale)
            .shadow(color: CanopyHeroPalette.pipShadow(scheme), radius: 14, x: 0, y: 7)
    }
}

private struct WindowChromeDots: View {
    var size: CGFloat = 5.5

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(Color(heroHex: 0xFF5F57)).frame(width: size, height: size)
            Circle().fill(Color(heroHex: 0xFEBC2E)).frame(width: size, height: size)
            Circle().fill(Color(heroHex: 0x28C840)).frame(width: size, height: size)
        }
    }
}

private func floatOffset(_ delta: CGFloat, phase: Bool, reduceMotion: Bool) -> CGFloat {
    reduceMotion ? 0 : (phase ? delta : -delta)
}

// MARK: - 1. Agent Scene (Clean Luminous Desktop + Prominent Pip)

private struct AgentDesktopScene: View {
    let scheme: ColorScheme
    let floatPhase: Bool
    let reduceMotion: Bool

    var body: some View {
        ZStack {
            // Soft concentric depth rings behind Pip.
            Circle()
                .stroke(Color.white.opacity(scheme == .dark ? 0.08 : 0.16), lineWidth: 1)
                .frame(width: 170, height: 170)
                .offset(y: 6)
            Circle()
                .stroke(Color.white.opacity(scheme == .dark ? 0.05 : 0.10), lineWidth: 0.75)
                .frame(width: 248, height: 248)
                .offset(y: 6)

            // Recessed translucent desktop window cards flanking Pip for depth.
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(CanopyHeroPalette.glassSurface(scheme, opacity: scheme == .dark ? 0.42 : 0.16))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(CanopyHeroPalette.glassStroke(scheme).opacity(0.65), lineWidth: 0.75)
                )
                .frame(width: 132, height: 76)
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 3.5) {
                            ForEach(0..<3, id: \.self) { _ in
                                Circle().fill(Color.white.opacity(0.35)).frame(width: 4.5, height: 4.5)
                            }
                        }
                        Capsule().fill(Color.white.opacity(0.26)).frame(width: 72, height: 4)
                        Capsule().fill(Color.white.opacity(0.18)).frame(width: 56, height: 4)
                        Capsule().fill(Color.white.opacity(0.14)).frame(width: 64, height: 4)
                    }
                    .padding(10)
                }
                .offset(x: -146, y: 12 + floatOffset(1.4, phase: floatPhase, reduceMotion: reduceMotion))

            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(CanopyHeroPalette.glassSurface(scheme, opacity: scheme == .dark ? 0.42 : 0.16))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(CanopyHeroPalette.glassStroke(scheme).opacity(0.65), lineWidth: 0.75)
                )
                .frame(width: 132, height: 76)
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 3.5) {
                            ForEach(0..<3, id: \.self) { _ in
                                Circle().fill(Color.white.opacity(0.35)).frame(width: 4.5, height: 4.5)
                            }
                        }
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color.white.opacity(0.18))
                            .frame(width: 108, height: 22)
                        Capsule().fill(Color.white.opacity(0.20)).frame(width: 60, height: 4)
                    }
                    .padding(10)
                }
                .offset(x: 146, y: 12 + floatOffset(-1.4, phase: floatPhase, reduceMotion: reduceMotion))

            // Subtle miniature Dock strip along the bottom edge of the scene.
            HStack(spacing: 7) {
                ForEach(0..<5, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(
                            index == 2
                                ? Color.white.opacity(scheme == .dark ? 0.48 : 0.65)
                                : Color.white.opacity(scheme == .dark ? 0.18 : 0.28)
                        )
                        .frame(width: 14, height: 14)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule()
                    .fill(CanopyHeroPalette.glassSurface(scheme, opacity: scheme == .dark ? 0.50 : 0.20))
            )
            .overlay(
                Capsule()
                    .stroke(CanopyHeroPalette.glassStroke(scheme).opacity(0.75), lineWidth: 0.75)
            )
            .offset(y: 48)

            // Prominent real Canopy Pip cloud centerpiece.
            NativePipHero(activity: .idle, scale: 1.42, scheme: scheme)
                .offset(y: -8 + floatOffset(-2.0, phase: floatPhase, reduceMotion: reduceMotion))
        }
    }
}

// MARK: - 2. Share Scene (Scoped Foreground Window -> Boundary Conduit)

private struct ShareBoundaryScene: View {
    let scheme: ColorScheme
    let floatPhase: Bool
    let reduceMotion: Bool

    var body: some View {
        HStack(spacing: 18) {
            // Left: Background windows softly veiled behind one focused foreground window.
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color(heroHex: 0x061028).opacity(scheme == .dark ? 0.56 : 0.26))
                    .frame(width: 118, height: 74)
                    .offset(x: -24, y: -12)

                VStack(alignment: .leading, spacing: 0) {
                    WindowChromeDots(size: 5)
                        .padding(.leading, 9)
                        .padding(.top, 8)
                    HStack(alignment: .top, spacing: 7) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(CanopyHeroPalette.cardInk(scheme).opacity(0.08))
                            .frame(width: 34, height: 42)
                        VStack(alignment: .leading, spacing: 5) {
                            Capsule().fill(CanopyHeroPalette.cardInk(scheme).opacity(0.18)).frame(width: 72, height: 4)
                            Capsule().fill(CanopyHeroPalette.cardInk(scheme).opacity(0.12)).frame(width: 58, height: 4)
                            Capsule().fill(CanopyHeroPalette.cardInk(scheme).opacity(0.12)).frame(width: 66, height: 4)
                            Capsule().fill(CanopyHeroPalette.cardInk(scheme).opacity(0.09)).frame(width: 44, height: 4)
                        }
                    }
                    .padding(9)
                }
                .frame(width: 142, height: 80, alignment: .topLeading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(CanopyHeroPalette.cardSurface(scheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(
                            scheme == .dark ? CanopyHeroPalette.darkAccentBlue.opacity(0.75) : Color.white,
                            lineWidth: 1.5
                        )
                )
                .shadow(color: Color.black.opacity(scheme == .dark ? 0.34 : 0.16), radius: 12, y: 5)
            }
            .padding(.leading, 10)

            // Center: Real Pip cloud bridging the scoped window boundary.
            VStack(spacing: 5) {
                NativePipHero(activity: .sharing, scale: 1.18, scheme: scheme)
                    .offset(y: floatOffset(-1.6, phase: floatPhase, reduceMotion: reduceMotion))

                HStack(spacing: 4) {
                    ForEach(0..<4, id: \.self) { index in
                        Circle()
                            .fill(Color.white.opacity(scheme == .dark ? 0.78 : 0.90))
                            .frame(width: 4, height: 4)
                            .opacity(reduceMotion ? 0.85 : (floatPhase && index.isMultiple(of: 2) ? 0.42 : 0.95))
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.92))
                }
            }

            // Right: Abstract local/selected destination stack (no fake recipient names).
            VStack(spacing: 7) {
                destinationSlot(icon: "desktopcomputer", highlighted: true)
                destinationSlot(icon: "lock.shield.fill", highlighted: false)
            }
        }
    }

    private func destinationSlot(icon: String, highlighted: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.white.opacity(highlighted ? 0.96 : 0.82))
            VStack(alignment: .leading, spacing: 4) {
                Capsule()
                    .fill(Color.white.opacity(highlighted ? 0.56 : 0.34))
                    .frame(width: highlighted ? 48 : 36, height: 4)
                Capsule()
                    .fill(Color.white.opacity(highlighted ? 0.30 : 0.20))
                    .frame(width: highlighted ? 32 : 28, height: 3.5)
            }
        }
        .padding(.horizontal, 12)
        .frame(width: 106, height: 38, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(CanopyHeroPalette.glassSurface(scheme, opacity: highlighted ? (scheme == .dark ? 0.65 : 0.28) : (scheme == .dark ? 0.40 : 0.16)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(CanopyHeroPalette.glassStroke(scheme).opacity(highlighted ? 0.95 : 0.60), lineWidth: 0.9)
        )
    }
}

// MARK: - 3. Permissions Scene (Status-Neutral macOS Control Plates)

private struct PermissionsSurfaceScene: View {
    let scheme: ColorScheme
    let floatPhase: Bool
    let reduceMotion: Bool

    var body: some View {
        ZStack {
            // Subtle frosted tray anchoring the three capability plates.
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(CanopyHeroPalette.glassSurface(scheme, opacity: scheme == .dark ? 0.34 : 0.14))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(CanopyHeroPalette.glassStroke(scheme).opacity(0.65), lineWidth: 0.85)
                )
                .frame(width: 266, height: 74)
                .offset(y: 18)

            // Three status-neutral macOS capability tiles (no fake granted checkmarks).
            HStack(spacing: 18) {
                capabilityPlate(icon: "hand.tap.fill")
                    .offset(y: 18 + floatOffset(1.0, phase: floatPhase, reduceMotion: reduceMotion))
                capabilityPlate(icon: "rectangle.dashed")
                    .offset(y: 18 + floatOffset(-1.0, phase: floatPhase, reduceMotion: reduceMotion))
                capabilityPlate(icon: "mic.fill")
                    .offset(y: 18 + floatOffset(1.0, phase: floatPhase, reduceMotion: reduceMotion))
            }

            // Prominent real Pip cloud overseeing the three macOS controls.
            NativePipHero(activity: .idle, scale: 1.12, scheme: scheme)
                .offset(y: -38 + floatOffset(-1.6, phase: floatPhase, reduceMotion: reduceMotion))
        }
    }

    private func capabilityPlate(icon: String) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(CanopyHeroPalette.cardSurface(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(CanopyHeroPalette.cardStroke(scheme), lineWidth: 0.9)
                )
                .shadow(color: Color.black.opacity(scheme == .dark ? 0.30 : 0.14), radius: 8, y: 4)

            Image(systemName: icon)
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(
                    scheme == .dark ? CanopyHeroPalette.darkAccentBlue : CanopyHeroPalette.primaryBlue
                )
        }
        .frame(width: 58, height: 50)
    }
}

// MARK: - 4. Voice Scene (Input-Only Waveform -> Pip -> Written Reply Card)

private struct VoiceToReplyScene: View {
    let scheme: ColorScheme
    let floatPhase: Bool
    let reduceMotion: Bool

    private let waveHeights: [CGFloat] = [10, 20, 32, 18, 28, 14]

    var body: some View {
        HStack(spacing: 16) {
            // Left: Voice-in waveform bars.
            HStack(spacing: 4.5) {
                ForEach(waveHeights.indices, id: \.self) { index in
                    let base = waveHeights[index]
                    let height: CGFloat = {
                        guard !reduceMotion else { return base }
                        let grow = index.isMultiple(of: 2) ? floatPhase : !floatPhase
                        return grow ? base * 1.16 : base * 0.72
                    }()
                    Capsule()
                        .fill(Color.white.opacity(scheme == .dark ? 0.80 : 0.92))
                        .frame(width: 4.5, height: height)
                }
            }
            .frame(width: 68, height: 42)

            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color.white.opacity(0.76))

            // Center: Real attentive Pip cloud listening.
            NativePipHero(activity: .listening, scale: 1.28, scheme: scheme)
                .offset(y: floatOffset(-1.5, phase: floatPhase, reduceMotion: reduceMotion))

            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color.white.opacity(0.76))

            // Right: Written reply card (reinforcing text-out, never spoken audio out).
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "text.bubble.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(
                            scheme == .dark ? CanopyHeroPalette.darkAccentBlue : CanopyHeroPalette.primaryBlue
                        )
                    Capsule()
                        .fill(CanopyHeroPalette.cardInk(scheme).opacity(0.24))
                        .frame(width: 42, height: 4)
                }
                Capsule()
                    .fill(CanopyHeroPalette.cardInk(scheme).opacity(0.16))
                    .frame(width: 78, height: 4.5)
                Capsule()
                    .fill(CanopyHeroPalette.cardInk(scheme).opacity(0.12))
                    .frame(width: 60, height: 4.5)
                Capsule()
                    .fill(CanopyHeroPalette.cardInk(scheme).opacity(0.10))
                    .frame(width: 44, height: 4.5)
            }
            .padding(11)
            .frame(width: 106, height: 68, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(CanopyHeroPalette.cardSurface(scheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(CanopyHeroPalette.cardStroke(scheme), lineWidth: 0.9)
            )
            .shadow(color: Color.black.opacity(scheme == .dark ? 0.30 : 0.14), radius: 10, y: 4)
        }
    }
}

// MARK: - 5. Practice Scene (Live Progress-Driven Sandbox + Native Pip)

private struct PracticeSandboxScene: View {
    /// 0 idle, 1 guiding, 2 preview, 3 working, 4 stopped, 5 verified, 6 undone.
    let step: Int
    let scheme: ColorScheme
    let floatPhase: Bool
    let reduceMotion: Bool

    private var pipActivity: HUDActivity {
        switch step {
        case 1: return .guiding
        case 2: return .reviewing
        case 3: return .working
        case 4: return .stopped
        case 5: return .finished
        default: return .idle
        }
    }

    private var pipOffsetX: CGFloat {
        switch step {
        case 1, 3: return 118
        case 2: return 124
        case 4: return 138
        case 5: return 122
        case 6: return 132
        default: return 130
        }
    }

    private var accentColor: Color {
        switch step {
        case 4: return Color(heroHex: 0xD97706)
        case 5: return Color(heroHex: 0x10B981)
        default: return scheme == .dark ? CanopyHeroPalette.darkAccentBlue : CanopyHeroPalette.primaryBlue
        }
    }

    var body: some View {
        ZStack {
            // Miniature sample-note desktop card responding to real practiceStep.
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    WindowChromeDots(size: 5.5)
                    Spacer()
                    statusSymbol
                }

                // Target line inside the sample note.
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(rowBackground)
                        .frame(height: 24)

                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(
                            rowBorderColor,
                            style: StrokeStyle(
                                lineWidth: step == 1 || step == 2 || step == 3 ? 1.5 : 0.8,
                                dash: step == 2 ? [4, 3] : []
                            )
                        )
                        .frame(height: 24)

                    HStack(spacing: 6) {
                        Capsule()
                            .fill(accentColor.opacity(step == 0 || step == 6 ? 0.30 : 0.90))
                            .frame(width: step == 3 && !reduceMotion && floatPhase ? 76 : (step == 5 ? 112 : 68), height: 4.5)
                        Spacer()
                        if step == 5 {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(Color(heroHex: 0x10B981))
                        } else if step == 4 {
                            Image(systemName: "stop.circle.fill")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(Color(heroHex: 0xD97706))
                        } else if step == 6 {
                            Image(systemName: "arrow.uturn.backward.circle.fill")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(CanopyHeroPalette.cardMutedInk(scheme))
                        }
                    }
                    .padding(.horizontal, 8)
                }

                // Secondary calm note lines.
                HStack(spacing: 6) {
                    Capsule().fill(CanopyHeroPalette.cardInk(scheme).opacity(0.14)).frame(width: 96, height: 4)
                    Capsule().fill(CanopyHeroPalette.cardInk(scheme).opacity(0.10)).frame(width: 48, height: 4)
                }
                Capsule().fill(CanopyHeroPalette.cardInk(scheme).opacity(0.09)).frame(width: 122, height: 4)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(width: 220, height: 84, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(CanopyHeroPalette.cardSurface(scheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(cardOuterBorder, lineWidth: step == 5 ? 1.4 : 0.9)
            )
            .shadow(color: Color.black.opacity(scheme == .dark ? 0.34 : 0.16), radius: 12, y: 5)
            .offset(x: -28, y: 2)

            // Guiding arrow (step 1) or Undo return arc (step 6).
            if step == 1 {
                Image(systemName: "arrow.left")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .offset(x: 92 + floatOffset(-2.0, phase: floatPhase, reduceMotion: reduceMotion), y: 2)
            } else if step == 6 {
                Image(systemName: "arrow.uturn.left")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.90))
                    .offset(x: 94, y: -12)
            }

            // Real expressive Pip cloud reflecting live practice progress.
            NativePipHero(activity: pipActivity, scale: 1.24, scheme: scheme)
                .offset(
                    x: pipOffsetX,
                    y: (step == 3 ? -4 : 4) + floatOffset(-1.5, phase: floatPhase, reduceMotion: reduceMotion)
                )
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: step)
    }

    @ViewBuilder
    private var statusSymbol: some View {
        switch step {
        case 1:
            Image(systemName: "hand.point.up.left.fill")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(accentColor)
        case 2:
            Image(systemName: "eye.fill")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(accentColor)
        case 3:
            Image(systemName: "ellipsis")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(accentColor)
        case 4:
            Image(systemName: "pause.fill")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(accentColor)
        case 5:
            Image(systemName: "checkmark")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(accentColor)
        case 6:
            Image(systemName: "arrow.uturn.backward")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(CanopyHeroPalette.cardMutedInk(scheme))
        default:
            EmptyView()
        }
    }

    private var rowBackground: Color {
        switch step {
        case 1, 3: return accentColor.opacity(scheme == .dark ? 0.20 : 0.10)
        case 2: return accentColor.opacity(scheme == .dark ? 0.12 : 0.06)
        case 4: return Color(heroHex: 0xD97706).opacity(scheme == .dark ? 0.18 : 0.10)
        case 5: return Color(heroHex: 0x10B981).opacity(scheme == .dark ? 0.18 : 0.10)
        default: return CanopyHeroPalette.cardInk(scheme).opacity(scheme == .dark ? 0.10 : 0.05)
        }
    }

    private var rowBorderColor: Color {
        switch step {
        case 1, 2, 3, 4, 5: return accentColor.opacity(0.65)
        default: return CanopyHeroPalette.cardInk(scheme).opacity(0.12)
        }
    }

    private var cardOuterBorder: Color {
        if step == 5 {
            return Color(heroHex: 0x10B981).opacity(0.55)
        }
        return CanopyHeroPalette.cardStroke(scheme)
    }
}
