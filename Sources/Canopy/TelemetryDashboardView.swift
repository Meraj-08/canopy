import CanopyEngine
import SwiftUI

/// The local records shown in Canopy's activity window.
@MainActor
public final class TelemetryDashboardModel: ObservableObject {
    @Published public private(set) var receipts = [RunReceipt]()
    @Published public private(set) var notice = ""
    @Published public var localOnlyMode = false
    @Published public var selectedTab = 0

    private let archive: ReceiptArchive

    public init(archive: ReceiptArchive = ReceiptArchive()) {
        self.archive = archive
    }

    public func refresh() {
        do {
            receipts = try archive.list()
            notice = ""
        } catch {
            receipts = []
            notice = error.localizedDescription
        }
    }

    public func syncFromLiveSession(spentUSD: Double, maxUSD: Double, redactionCount: Int) {
        refresh()
    }
}

/// A plain-language view of the records Canopy saved locally.
public struct TelemetryDashboardView: View {
    @ObservedObject var model: TelemetryDashboardModel
    let onEmergencyStop: () -> Void

    public init(model: TelemetryDashboardModel, onEmergencyStop: @escaping () -> Void = {}) {
        self.model = model
        self.onEmergencyStop = onEmergencyStop
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            header

            if !model.notice.isEmpty {
                Text(model.notice)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } else if model.receipts.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(model.receipts, id: \.id) { receipt in
                            receiptCard(receipt)
                        }
                    }
                    .padding(.bottom, 4)
                }
            }
        }
        .padding(24)
        .frame(minWidth: 560, minHeight: 420)
        .onAppear { model.refresh() }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("What Canopy did")
                    .font(.title2.bold())
                Text("A record of tasks run on this Mac.")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Stop", role: .destructive, action: onEmergencyStop)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "clock")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
            Text("Nothing here yet")
                .font(.title3.weight(.semibold))
            Text("When Canopy runs a task, you’ll see what it did, how long it took, what it cost, and which model helped.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func receiptCard(_ receipt: RunReceipt) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(receipt.outcomeText)
                    .font(.headline)
                Spacer()
                Text(receipt.durationText)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 20) {
                summaryItem("Cost", value: receipt.costText)
                summaryItem("Model", value: receipt.modelText)
            }

            Text(receipt.activityText)
                .font(.subheadline)
                .foregroundStyle(.secondary)

            DisclosureGroup("Technical details") {
                VStack(alignment: .leading, spacing: 5) {
                    detail("Record", receipt.id.uuidString)
                    detail("State", receipt.phase.rawValue)
                    detail("Actions", "\(receipt.actions)")
                    detail("Observations", "\(receipt.observations)")
                    if let issue = receipt.issue {
                        detail("Reason", issue.rawValue)
                    }
                }
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .padding(.top, 6)
            }
            .font(.subheadline)
        }
        .padding(16)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }

    private func summaryItem(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.body.weight(.medium))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detail(_ label: String, _ value: String) -> some View {
        Text("\(label): \(value)")
            .textSelection(.enabled)
    }
}
