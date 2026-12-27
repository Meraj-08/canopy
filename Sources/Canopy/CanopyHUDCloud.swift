import CanopyCore
import SwiftUI

/// Pip showing what the assistant is doing. New screens should use `Pip`.
struct CanopyHUDCloud: View {
    let activity: HUDActivity
    var animatesPoses = false
    /// Nil uses the discrete sound indication for reviewed voice.
    var liveMicrophoneLevel: Double? = nil

    var body: some View {
        let sound = activity == .microphone ? liveMicrophoneLevel ?? 1 : 0
        Pip(activity.look, width: 56 * 1.2, isMoving: animatesPoses, soundLevel: CGFloat(sound))
    }
}

extension HUDActivity {
    /// The one place that turns an activity into a look.
    var look: MascotExpression {
        switch self {
        case .idle: .idle
        case .listening, .microphone: .listening
        // Checking the microphone and asking for the screen are not yet doing.
        case .preparing, .requesting, .thinking: .thinking
        case .working, .transcribing: .working
        case .guiding: .guiding
        case .sharing: .watching
        case .waiting, .reviewing: .waitingApproval
        case .finished, .reply: .done
        // Not confirmed is not finished, so it must not look finished.
        case .blocked, .unverified: .blocked
        case .stopped: .stopped
        }
    }
}
