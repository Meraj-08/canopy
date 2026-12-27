import SwiftUI

struct HUDConnectionIndicator: View {
    @ObservedObject var health: LiveConnectionHealth
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if let indicator = health.indicator {
            Label(indicator.title, systemImage: indicator.icon)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background {
                    if reduceTransparency {
                        Capsule().fill(Color(nsColor: .windowBackgroundColor))
                    } else {
                        Capsule().fill(.regularMaterial)
                    }
                }
                .overlay { Capsule().strokeBorder(.primary.opacity(0.12)) }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(indicator.title)
                .allowsHitTesting(false)
        }
    }
}

extension LiveConnectionHealth.Indicator {
    var title: String {
        switch self {
        case .slow: "Slow connection"
        case .reconnecting: "Reconnecting…"
        case .recovered: "Connection recovered"
        }
    }

    var icon: String {
        switch self {
        case .slow: "exclamationmark.triangle"
        case .reconnecting: "arrow.clockwise"
        case .recovered: "checkmark.circle"
        }
    }
}
