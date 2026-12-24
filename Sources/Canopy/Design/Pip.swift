import CanopyCore
import SwiftUI

/// Pip, the small cloud. The only drawing of Pip in the app.
///
///     Pip(.idle)                              // 56 × 42
///     Pip(.watching, width: 120, halo: true)
///     Pip(.working, isMoving: true)           // still with Reduce Motion
///
/// Hidden from VoiceOver by default, because words beside it say the same
/// thing. Where Pip stands alone, add `.pipSpeaks(_:)`.
struct Pip: View {
    let look: MascotExpression
    var width: CGFloat
    var isMoving: Bool
    /// True while the microphone hears sound. Only `.listening` shows it.
    var hearsSound: Bool
    var halo: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ look: MascotExpression, width: CGFloat = 56, isMoving: Bool = false, hearsSound: Bool = false, halo: Bool = false) {
        self.look = look
        self.width = width
        self.isMoving = isMoving
        self.hearsSound = hearsSound
        self.halo = halo
    }

    var body: some View {
        let thinking = look == .thinking
        let sound = look == .listening && hearsSound && !reduceMotion
        PipPortrait(look: look, thought: thinking ? 1 : 0, sound: sound ? 1 : 0, width: width, isMoving: isMoving)
            .animation(reduceMotion ? nil : .easeInOut(duration: thinking ? 0.48 : 0.18), value: thinking)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: sound)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: look)
            .frame(width: width, height: width * 0.75)
            .background { if halo { PipHalo(isBroken: look == .noModel).frame(width: width * 1.9, height: width * 1.9) } }
            .accessibilityHidden(true)
    }
}

extension View {
    /// Gives a Pip that stands alone a name and its state as the value.
    func pipSpeaks(_ look: MascotExpression, name: String = "Pip") -> some View {
        accessibilityElement(children: .ignore)
            .accessibilityHidden(false)
            .accessibilityLabel(name)
            .accessibilityValue(look.label)
    }
}

/// A soft patch of sky. Broken into dashes when there is no model.
struct PipHalo: View {
    let isBroken: Bool

    /// Slows down as it nears nothing. A straight fade ends in a visible ring.
    static func falloff(_ strength: Double) -> [Gradient.Stop] {
        (0...12).map { step in
            let x = Double(step) / 12
            let ease = (1 - x * x) * (1 - x * x)
            return .init(color: PipColor.halo.opacity(strength * ease), location: x)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let side = geometry.size.width
            ZStack {
                Rectangle().fill(RadialGradient(stops: Self.falloff(isBroken ? 0.10 : 0.24),
                                                center: .center, startRadius: 0, endRadius: side * 0.5))
                if isBroken {
                    Circle().inset(by: side * 0.13)
                        .stroke(.canopyControlBorder.opacity(0.7),
                                style: StrokeStyle(lineWidth: max(1, side / 90), lineCap: .round, dash: [side / 28, side / 18]))
                }
            }
        }
        .allowsHitTesting(false)
    }
}

/// One frame of Pip. `thought` and `sound` follow the look directly, so an
/// interrupted change continues from where it was.
struct PipPortrait: View, Animatable {
    let look: MascotExpression
    nonisolated var thought: CGFloat
    nonisolated var sound: CGFloat
    var width: CGFloat = 56
    var isMoving = false

    nonisolated var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(thought, sound) }
        set { thought = newValue.first; sound = newValue.second }
    }

    var body: some View {
        let unit = width / 56
        let listening = look == .listening
        let thinking = look == .thinking
        let nod = listening ? sin(sound * .pi) : 0
        let tilt = listening ? -2 + 4 * sound : -4 * thought
        // Room for the headphones and bubbles inside the same frame.
        let fit: CGFloat = listening ? 0.835 : 1 - 0.14 * thought
        ZStack {
            if let motion = PipMotion(look: look) {
                if isMoving {
                    MovingPip(motion: motion, width: width).id(look)
                } else {
                    PipMotionPortrait(motion: motion, pose: motion.stillPose, width: width)
                }
            } else {
                if listening { PipHeadband(unit: unit) }
                PipBody(width: width)
                PipAttentiveFace(listening: listening, thought: thought, sound: sound, nod: nod, unit: unit)
                if listening { PipHeadphones(unit: unit) }
            }
        }
        .frame(width: width, height: width * 0.75)
        .scaleEffect(fit)
        .rotationEffect(.degrees(tilt))
        .offset(y: (listening ? 1 + nod : thinking ? 1.7 * thought : 0) * unit)
        .overlay {
            // The bubbles leave on their own, whatever Pip does next.
            if thought > 0 {
                PipBubbles(thought: thought, unit: unit)
                    .scaleEffect(0.86)
                    .rotationEffect(.degrees(-4))
                    .offset(y: 1.7 * unit)
            }
        }
    }
}

/// The cloud with its shadow, without a face.
struct PipBody: View {
    var width: CGFloat = 56
    var crownShift: CGFloat = 0
    var isPale = false

    var body: some View {
        let unit = width / 56
        CloudBody(crownShift: crownShift, isPale: isPale)
            .shadow(color: .black.opacity(0.24), radius: 1.7 * unit, y: 1.1 * unit)
            .compositingGroup()
            .opacity(0.9)
            .frame(width: width, height: width * 0.75)
    }
}
