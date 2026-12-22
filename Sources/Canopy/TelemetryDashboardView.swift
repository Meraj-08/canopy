import AppKit
import CanopyEngine
import SwiftUI

/// The local records shown in Canopy's activity window.
@MainActor
public final class TelemetryDashboardModel: ObservableObject {
    @Published public private(set) var receipts = [RunReceipt]()
    @Published public private(set) var notice = ""
    /// True while a task is running. Only then does the window offer Stop.
    @Published public var isTaskActive = false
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

    /// Refreshes when a receipt that had to wait is saved, and shows a plain note if one could not be.
    func bind(to recorder: ActivityRecorder) {
        recorder.onChange = { [weak self, weak recorder] in
            self?.refresh()
            if let problem = recorder?.saveProblem { self?.notice = problem }
        }
    }

    public func syncFromLiveSession(spentUSD: Double, maxUSD: Double, redactionCount: Int) {
        refresh()
    }
}

private enum Look {
    static func dynamic(_ light: UInt32, _ dark: UInt32, lightAlpha: Double = 1, darkAlpha: Double = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let hex = isDark ? dark : light
            return NSColor(red: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: isDark ? darkAlpha : lightAlpha)
        })
    }

    static let canvas = dynamic(0xF4F5F8, 0x15171C)
    static let surface = dynamic(0xFFFFFF, 0x1E2128)
    static let border = dynamic(0x0F172A, 0xFFFFFF, lightAlpha: 0.09, darkAlpha: 0.09)
    static let primary = dynamic(0x11141A, 0xF2F4F8)
    static let secondary = dynamic(0x4F5868, 0xA1AAB9)
    static let danger = dynamic(0xC82333, 0xF87171)
    static let dangerFill = dynamic(0xC82333, 0xF87171, lightAlpha: 0.10, darkAlpha: 0.15)
    static let local = dynamic(0x14804A, 0x34D38B)
    static let caution = dynamic(0xB45309, 0xFBBF24)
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
                    .foregroundStyle(Look.secondary)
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
        .background(Look.canvas)
        .onAppear { model.refresh() }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("What Canopy did")
                    .font(.title2.bold())
                    .foregroundStyle(Look.primary)
                Text(model.isTaskActive ? "Working on a task now." : "A record of tasks run on this Mac.")
                    .foregroundStyle(Look.secondary)
            }
            Spacer()
            if model.isTaskActive {
                Button(action: onEmergencyStop) {
                    Label("Stop", systemImage: "stop.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Look.danger)
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(Look.dangerFill, in: Capsule())
                        .overlay(Capsule().stroke(Look.danger, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .padding(1)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "clock")
                .font(.system(size: 34))
                .foregroundStyle(Look.secondary)
            Text("Nothing here yet")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Look.primary)
            Text("When Canopy runs a task, you’ll see what it did, how long it took, what it cost, and which model helped.")
                .foregroundStyle(Look.secondary)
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
                    .foregroundStyle(headlineTint(receipt.phase))
                Spacer()
                Text(receipt.durationText)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(Look.secondary)
            }

            Text(receipt.summaryText)
                .font(.subheadline)
                .foregroundStyle(Look.primary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(alignment: .top, spacing: 20) {
                summaryItem("Cost", value: receipt.costText, tint: receipt.provenOnThisMac ? Look.local : Look.primary)
                summaryItem("Model", value: receipt.modelText, tint: Look.primary)
            }

            DisclosureGroup("Technical details") {
                VStack(alignment: .leading, spacing: 5) {
                    detail("Record", receipt.id.uuidString)
                    detail("State", receipt.phase.rawValue)
                    detail("Model name", receipt.route?.model ?? "Not recorded")
                    detail("Actions", "\(receipt.actions)")
                    detail("Observations", "\(receipt.observations)")
                    if let issue = receipt.issue {
                        detail("Reason", issue.rawValue)
                    }
                }
                .font(.caption.monospaced())
                .foregroundStyle(Look.secondary)
                .padding(.top, 6)
            }
            .font(.subheadline)
            .foregroundStyle(Look.secondary)
        }
        .padding(14)
        .background(Look.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Look.border, lineWidth: 1))
    }

    private func headlineTint(_ phase: Phase) -> Color {
        switch phase {
        case .blocked: Look.danger
        case .uncertain: Look.caution
        default: Look.primary
        }
    }

    private func summaryItem(_ label: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption)
                .foregroundStyle(Look.secondary)
            Text(value)
                .font(.body.weight(.medium))
                .foregroundStyle(tint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detail(_ label: String, _ value: String) -> some View {
        Text("\(label): \(value)")
            .textSelection(.enabled)
    }
}
