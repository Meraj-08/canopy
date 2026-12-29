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
        case .idle, .reply: .idle
        case .listening, .microphone: .listening
        // Checking the microphone and asking for capture are not yet doing.
        case .preparing, .requesting, .requestingScreen, .thinking: .thinking
        case .working, .transcribing: .working
        case .guiding: .guiding
        case .watching, .sharing: .watching
        case .waiting, .reviewing: .waitingApproval
        // Verified-only success looks finished; typed replies and unverified outcomes never do.
        case .finished: .done
        case .unverified, .stoppedUnverified: .unverified
        case .blocked: .blocked
        case .stopped: .stopped
        case .noModel: .noModel
        }
    }
}
