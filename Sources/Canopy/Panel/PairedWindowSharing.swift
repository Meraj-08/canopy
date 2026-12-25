import CanopyBrainClient
import SwiftUI

/// The only place a window can be shared with a paired agent. It names the exact
/// window and agent first, and nothing the agent sends can open or answer it.
struct PairedWindowSharing: View {
    @ObservedObject var session: LiveSessionController
    @ObservedObject var consent: PairedObservationConsent
    @KitState private var offer: PairedObservationWindowOffer?
    @KitState private var notice: String?
    @KitState private var working = false

    enum Stage: Equatable {
        case hidden, idle, confirm, sharing

        /// Drive treats a click here as the user taking over, so it is not offered then.
        /// An existing share always keeps its stop button.
        init(agent: Bool, driving: Bool, available: Bool, offered: Bool, shared: Bool) {
            if shared { self = .sharing }
            else if !agent || driving || !available { self = .hidden }
            else { self = offered ? .confirm : .idle }
        }
    }

    static func question(window: String, agent: String) -> String {
        "Share “\(window)” with \(agent)? It can read the names of up to 12 controls in this window until you stop, switch windows or the task ends."
    }

    private var stage: Stage {
        Stage(agent: session.pairedObservationAgent != nil, driving: session.activeMode == .drive,
              available: session.pairedWindowAfterReadGateAvailable,
              offered: offer != nil && offer?.task == session.grant?.id,
              shared: session.pairedObservationWindow != nil)
    }

    var body: some View {
        if stage != .hidden {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                switch stage {
                case .hidden: EmptyView()
                case .idle:
                    Button("Share this window…") { prepare() }
                        .buttonStyle(.canopySecondary)
                        .disabled(working)
                case .confirm:
                    if let offer {
                        Text(verbatim: Self.question(window: offer.name, agent: offer.agent.label))
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button("Share") { share(offer) }.disabled(working)
                            Button("Not now") { self.offer = nil }
                        }
                        .buttonStyle(.canopySecondary)
                    }
                case .sharing:
                    if let shared = session.pairedObservationWindow?.offer {
                        Text(verbatim: "Sharing “\(shared.name)” with \(shared.agent.label)").font(.caption)
                    }
                    Button("Stop sharing") { session.stopPairedObservationWindow() }
                        .buttonStyle(.canopyDanger)
                }
                if let notice { Text(notice).font(.caption) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Space.l)
        }
    }

    private func prepare() {
        run {
            offer = await session.pairedObservationWindowOffer()
            return offer != nil
        }
    }

    private func share(_ accepted: PairedObservationWindowOffer) {
        run {
            defer { offer = nil }
            return await session.sharePairedObservationWindow(accepted)
        }
    }

    private func run(_ step: @escaping @MainActor () async -> Bool) {
        working = true
        notice = nil
        Task { @MainActor in
            if !(await step()) { notice = "Pip can’t share this window. Nothing was sent." }
            working = false
        }
    }
}
