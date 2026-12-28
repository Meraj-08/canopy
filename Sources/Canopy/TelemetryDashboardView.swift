import AppKit
import CanopyBrainClient
import CanopyEngine
import Combine
import SwiftUI

/// The local records shown in Canopy's activity window.
@MainActor
public final class TelemetryDashboardModel: ObservableObject {
    @Published public private(set) var receipts = [RunReceipt]()
    @Published public private(set) var notice = ""
    /// Measured on this Mac since Canopy opened. Bounded, content-free, single monotonic clock.
    @Published var responseTimes = [TelemetryClockSample]()
    @Published var timingClockOrigin: String = ResponseTiming.clockOrigin
    @Published var timingCapacity: Int = ResponseTiming.limit
    @Published var watchLines = [String]()
    /// True while a task is running. Only then does the window offer Stop.
    @Published public var isTaskActive = false
    @Published public var localOnlyMode = false
    @Published public var selectedTab = 0

    private let archive: ReceiptArchive
    private var timingObserver: AnyCancellable?
    private var runningObserver: AnyCancellable?
    private weak var boundTiming: ResponseTiming?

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
        if let boundTiming {
            responseTimes = boundTiming.samples(includeCoreEmpty: true)
        }
    }

    /// Refreshes when a receipt that had to wait is saved, and shows a plain note if one could not be.
    func bind(to recorder: ActivityRecorder) {
        recorder.onChange = { [weak self, weak recorder] in
            self?.refresh()
            if let problem = recorder?.saveProblem { self?.notice = problem }
        }
    }

    /// Live-binds bounded production timing (including empty/missing core Stop and feedback rows).
    func bind(to timing: ResponseTiming) {
        boundTiming = timing
        timingClockOrigin = ResponseTiming.clockOrigin
        timingCapacity = ResponseTiming.limit
        responseTimes = timing.samples(includeCoreEmpty: true)
        timingObserver = timing.$revision.dropFirst().sink { [weak self, weak timing] _ in
            MainActor.assumeIsolated {
                guard let self, let timing else { return }
                self.responseTimes = timing.samples(includeCoreEmpty: true)
            }
        }
    }

    /// Live-binds both timing and active-task Stop availability to the running session.
    func bind(to session: LiveSessionController) {
        bind(to: session.responseTiming)
        isTaskActive = session.isRunning
        runningObserver = session.$isRunning.sink { [weak self] active in
            MainActor.assumeIsolated {
                self?.isTaskActive = active
            }
        }
    }

    public func syncFromLiveSession(spentUSD: Double, maxUSD: Double, redactionCount: Int) {
        refresh()
    }
}

private enum Look {
    static var canvas: Color { .canopyCanvas }
    static var surface: Color { .canopySurface }
    static var border: Color { .canopyBorder }
    static var primary: Color { .canopyText }
    static var secondary: Color { .canopyTextSecondary }
    static var danger: Color { .canopyDanger }
    static var dangerFill: Color { .canopyDangerTint }
    static var local: Color { .canopySuccess }
    static var caution: Color { .canopyCaution }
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

            if !model.responseTimes.isEmpty { responseTimes }
            if !model.watchLines.isEmpty { watchUse }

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
                Text("Activity details")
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

    private var responseTimes: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Response & Stop timing since Canopy opened")
                .font(.headline)
                .foregroundStyle(Look.primary)
            Text("Bounded to last \(model.timingCapacity) samples per metric (\(model.timingClockOrigin)). Display-sync timings are CA commit + display-link estimates; missing data stays unmeasured, never zero.")
                .font(.caption)
                .foregroundStyle(Look.secondary)
            ForEach(model.responseTimes) { sample in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(sample.label)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Look.primary)
                        if let stage = sample.stage {
                            Text(stage.title)
                                .font(.caption2)
                                .foregroundStyle(Look.secondary)
                        }
                    }
                    Text(sample.plainText)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(sampleTint(sample))
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func sampleTint(_ sample: TelemetryClockSample) -> Color {
        guard sample.hasMeasurements, let withinBudget = sample.withinBudget else {
            return Look.secondary
        }
        return withinBudget ? Look.local : Look.caution
    }

    private var watchUse: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Watch since Canopy opened")
                .font(.headline)
                .foregroundStyle(Look.primary)
            ForEach(model.watchLines, id: \.self) { line in
                Text(line)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(Look.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "clock")
                .font(.system(size: 34))
                .foregroundStyle(Look.secondary)
            Text("Nothing recorded yet.")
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

            if let when = receipt.whenText() {
                Text(when)
                    .font(.subheadline)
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
