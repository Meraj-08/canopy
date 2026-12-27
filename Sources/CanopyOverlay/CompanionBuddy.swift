import CoreGraphics
import Foundation
#if canImport(SwiftUI)
import SwiftUI
#endif

public enum CompanionState: String, CaseIterable, Codable, Sendable {
    case idle
    case listening
    case thinking
    case acting
    case speaking
    case guiding
    case confirming
    case stopped

    public var badgeLabel: String {
        switch self {
        case .idle: "Ready"
        case .listening: "Listening…"
        case .thinking: "Planning…"
        case .acting: "Acting"
        case .speaking: "Speaking"
        case .guiding: "Guiding"
        case .confirming: "Confirm?"
        case .stopped: "Stopped"
        }
    }

    public var symbolName: String {
        switch self {
        case .idle: "leaf.fill"
        case .listening: "waveform"
        case .thinking: "sparkles"
        case .acting: "cursorarrow.click.2"
        case .speaking: "speaker.wave.2.fill"
        case .guiding: "hand.point.up.left.fill"
        case .confirming: "shield.lefthalf.filled"
        case .stopped: "stop.circle.fill"
        }
    }
}

package enum PipExpression: Sendable {
    case neutral, listening, micActivity, working, reply
}

public struct CompanionModel: Sendable, Equatable {
    public var state: CompanionState = .idle {
        didSet {
            if oldValue != state {
                micActive = false
                audioLevel = 0
            }
        }
    }
    /// Optional guidance metadata. The companion itself always stays top-center.
    public var guidanceTarget: CGPoint?
    @available(*, deprecated, message: "Use guidanceTarget for metadata. Overlay placement is fixed.")
    public var position: CGPoint {
        get { guidanceTarget ?? CGPoint(x: 120, y: 120) }
        set { guidanceTarget = newValue }
    }
    public var statusText: String = "Canopy ready"
    /// Latest bounded listening level. Replaced on each sample and cleared on state changes.
    public private(set) var audioLevel: Double = 0
    public var reduceMotion: Bool = false

    private var micActive = false
    private var showingReply = false
    private var showingVoiceFeedback = false

    private var presentingWrittenReply: Bool { showingReply || showingVoiceFeedback }

    package var conversationReply: String? { showingReply ? statusText : nil }

    package enum Outcome: Sendable {
        case finished, blocked, stopped, unverified
    }
    package private(set) var outcome: Outcome?

    package var expression: PipExpression {
        if presentingWrittenReply { return .reply }
        switch state {
        case .listening: return micActive && !reduceMotion ? .micActivity : .listening
        case .thinking, .acting: return .working
        default: return .neutral
        }
    }

    // Keep microphone disclosure visible even while presenting a written reply.
    var badge: String {
        guard presentingWrittenReply else { return state.badgeLabel }
        return state == .listening ? "Listening… · Reply" : "Reply"
    }

    var symbol: String {
        presentingWrittenReply && state != .listening ? "text.bubble.fill" : state.symbolName
    }

    public init() {}

    /// The protocol supplies text, not composition start/end events.
    public mutating func displayReply(_ text: String, listening: Bool) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        transition(to: listening ? .listening : .idle, text: text)
        showingReply = !micActive
    }

    /// Keep clarification visible over ongoing mic input until the next activity transition.
    package mutating func displayVoiceFeedback(_ text: String) {
        statusText = text
        showingVoiceFeedback = true
    }

    public mutating func transition(to newState: CompanionState, text: String? = nil, target: CGPoint? = nil) {
        outcome = nil
        showingReply = false
        showingVoiceFeedback = false
        self.state = newState
        if let text { self.statusText = text }
        if let target { guidanceTarget = target }
    }

    /// Only the structured task status determines the outcome. Summaries are display text.
    package mutating func finishTask(status: String, text: String, listening: Bool) {
        if status == "response" && showingReply { return }
        transition(to: listening ? .listening : .idle, text: text)
        switch status {
        case "completed": outcome = .finished
        case "blocked", "failed", "refused", "denied", "stale": outcome = .blocked
        case "unverified": outcome = .unverified
        case "stopped", "cancelled": outcome = .stopped
        default: break
        }
    }

    public mutating func updateAudioLevel(_ level: Double) {
        guard state == .listening else { return }
        audioLevel = level.isFinite ? min(1, max(0, level)) : 0
        // Hysteresis on the streamer's scaled RMS. This detects sound, not speech.
        micActive = audioLevel >= (micActive ? 0.05 : 0.10)
        if micActive {
            showingReply = false
            outcome = nil
        }
    }
}

#if canImport(SwiftUI)
public struct CompanionBuddyView: View {
    public let model: CompanionModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(model: CompanionModel) {
        self.model = model
    }

    public var body: some View {
        let pose = CompanionFacePose(model: model, reduceMotion: reduceMotion)
        VStack(spacing: 6) {
            CompanionCloud(expression: pose.expression, micStrength: pose.strength)
                .frame(width: 60, height: 45)
                .accessibilityHidden(true)
            statusPill
                .accessibilityHidden(true)
            statusCaption
        }
        .padding(.top, 10)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, alignment: .top)
    }

    private var statusPill: some View {
        ZStack {
            if model.state == .listening || model.state == .speaking {
                Circle()
                    .strokeBorder(accentColor.opacity(0.55), lineWidth: 1.5)
                    .frame(width: 25, height: 25)
            }
            Circle()
                .fill(accentColor)
                .frame(width: 22, height: 22)
            Image(systemName: model.symbol)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white)
        }
        .frame(width: 50, height: 32)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(accentColor.opacity(0.5), lineWidth: 1))
        .shadow(radius: 6)
    }

    // Let the text use the available width without stretching the capsule
    // or shrinking the type as the status and audio level change.
    private var statusCaption: some View {
        VStack(spacing: 1) {
            Text(model.badge)
                .font(.caption.bold())
            if !model.statusText.isEmpty && model.statusText != model.badge {
                Text(model.statusText)
                    .font(.caption.weight(.medium))
                    .lineLimit(2)
            }
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(.white)
        .compositingGroup()
        .shadow(color: .black, radius: 1)
        .shadow(color: .black.opacity(0.9), radius: 2, y: 1)
    }

    private var accentColor: Color {
        switch model.state {
        case .idle: .green
        case .listening: .cyan
        case .thinking: .purple
        case .acting: .blue
        case .speaking: .mint
        case .guiding: .teal
        case .confirming: .orange
        case .stopped: .red
        }
    }
}
#endif
