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

public struct CompanionModel: Sendable, Equatable {
    public var state: CompanionState = .idle
    /// Optional guidance metadata. The companion itself always stays top-center.
    public var guidanceTarget: CGPoint?
    @available(*, deprecated, message: "Use guidanceTarget for metadata. Overlay placement is fixed.")
    public var position: CGPoint {
        get { guidanceTarget ?? CGPoint(x: 120, y: 120) }
        set { guidanceTarget = newValue }
    }
    public var statusText: String = "Canopy ready"
    public var audioLevel: Double = 0.0 // 0.0 ... 1.0
    public var reduceMotion: Bool = false

    public init() {}

    public mutating func transition(to newState: CompanionState, text: String? = nil, target: CGPoint? = nil) {
        self.state = newState
        if let text { self.statusText = text }
        if let target { guidanceTarget = target }
        if newState != .listening && newState != .speaking {
            self.audioLevel = 0.0
        }
    }

    public mutating func updateAudioLevel(_ level: Double) {
        self.audioLevel = min(1.0, max(0.0, level))
    }
}

#if canImport(SwiftUI)
public struct CompanionBuddyView: View {
    public let model: CompanionModel

    public init(model: CompanionModel) {
        self.model = model
    }

    public var body: some View {
        VStack(spacing: 6) {
            CompanionCloud()
                .frame(width: 56, height: 42)
                .accessibilityHidden(true)
            statusPill
        }
        .padding(.top, 10)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, alignment: .top)
    }

    private var statusPill: some View {
        HStack(spacing: 8) {
            ZStack {
                if model.state == .listening || model.state == .speaking {
                    Circle()
                        .stroke(accentColor.opacity(0.45), lineWidth: 2)
                        .frame(
                            width: 28 + (model.reduceMotion ? 0 : CGFloat(model.audioLevel) * 14),
                            height: 28 + (model.reduceMotion ? 0 : CGFloat(model.audioLevel) * 14)
                        )
                }
                Circle()
                    .fill(accentColor)
                    .frame(width: 26, height: 26)
                Image(systemName: model.state.symbolName)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(model.state.badgeLabel)
                    .font(.caption2.bold())
                    .foregroundStyle(accentColor)
                if !model.statusText.isEmpty {
                    Text(model.statusText)
                        .font(.caption)
                        .lineLimit(1)
                        .foregroundStyle(.primary)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(accentColor.opacity(0.5), lineWidth: 1))
        .shadow(radius: 8)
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
