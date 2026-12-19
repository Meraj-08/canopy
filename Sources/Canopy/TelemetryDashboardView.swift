import SwiftUI
import CanopyBrainClient

/// Live telemetry & safety state backing the native macOS Telemetry Dashboard.
///
/// Live instances start completely empty with zero invented providers or latency values.
/// Any sample/fixture data is gated behind `TelemetryDashboardModel.demoFixture()` and
/// explicitly marked with `isDemoFixture = true`.
@MainActor
public final class TelemetryDashboardModel: ObservableObject {
    public typealias ClockSample = TelemetryClockSample
    public typealias ProviderHealth = TelemetryProviderHealth

    public struct RedactionEvent: Identifiable, Sendable, Equatable {
        public let id = UUID()
        public let timestamp: Date
        public let category: String
        public let source: String
        public let count: Int

        public init(timestamp: Date = Date(), category: String, source: String, count: Int) {
            self.timestamp = timestamp
            self.category = category
            self.source = source
            self.count = count
        }
    }

    @Published public var clocks: [ClockSample] = []
    @Published public var providers: [ProviderHealth] = []
    @Published public var redactionLog: [RedactionEvent] = []
    @Published public var spentUSD: Double = 0.0
    @Published public var maxUSD: Double = 2.0
    @Published public var localOnlyMode: Bool = false
    @Published public var takeoverCount: Int = 0
    @Published public var selectedTab: Int = 0
    @Published public private(set) var isDemoFixture: Bool = false
    @Published public private(set) var aggregator = TelemetryAggregator()

    public init(isDemoFixture: Bool = false) {
        self.isDemoFixture = isDemoFixture
    }

    /// Explicit demo/fixture dashboard strictly separated from live telemetry state.
    public static func demoFixture() -> TelemetryDashboardModel {
        let model = TelemetryDashboardModel(isDemoFixture: true)
        model.clocks = [
            ClockSample(label: "Admission → Snapshot Ready", route: "demo:fixture", p50Ms: 8.4, p95Ms: 14.2, budgetMs: 30.0, sampleCount: 12, missingCount: 0, coldCount: 1, warmCount: 11, coldP50Ms: 14.2, warmP50Ms: 8.1),
            ClockSample(label: "Snapshot → First Model Output", route: "demo:fixture", p50Ms: 245.0, p95Ms: 410.0, budgetMs: 650.0, sampleCount: 12, missingCount: 0, coldCount: 1, warmCount: 11, coldP50Ms: 410.0, warmP50Ms: 235.0),
            ClockSample(label: "Native Commit → Observed Effect", route: "demo:fixture", p50Ms: 3.1, p95Ms: 6.4, budgetMs: 20.0, sampleCount: 12, missingCount: 0, coldCount: 1, warmCount: 11, coldP50Ms: 6.4, warmP50Ms: 3.0)
        ]
        model.providers = [
            ProviderHealth(id: "demo:fixture", name: "Demo Fixture Planner", tier: "DEMO ONLY (not live)", route: "demo:fixture", circuitOpen: false, latencyMs: 245.0, sampleCount: 12, missingCount: 0)
        ]
        return model
    }

    public func ingestAttempt(_ attempt: TelemetryAttemptRecord) {
        aggregator.ingestAttempt(attempt)
        refreshFromAggregator()
    }

    public func ingestEvents(_ events: [TelemetryTimingEvent], clockOrigin: String = "brain.monotonic") {
        aggregator.ingestEvents(events, clockOrigin: clockOrigin)
        refreshFromAggregator()
    }

    public func applySnapshot(clocks: [ClockSample], providers: [ProviderHealth]) {
        self.clocks = clocks
        self.providers = providers
    }

    private func refreshFromAggregator() {
        self.clocks = aggregator.clockSamples()
        self.providers = aggregator.providerHealth()
    }

    public func recordRedaction(category: String, source: String, count: Int = 1) {
        let event = RedactionEvent(category: category, source: source, count: count)
        redactionLog.insert(event, at: 0)
        if redactionLog.count > 100 {
            redactionLog.removeLast(redactionLog.count - 100)
        }
    }

    public func syncFromLiveSession(spentUSD: Double, maxUSD: Double, redactionCount: Int) {
        self.spentUSD = spentUSD
        self.maxUSD = max(0.01, maxUSD)
        let recorded = redactionLog.reduce(0, { $0 + $1.count })
        if redactionCount > recorded {
            recordRedaction(category: "privacy_shield", source: "live_frame", count: redactionCount - recorded)
        }
    }

    public var budgetRatio: Double {
        guard maxUSD > 0 else { return 0 }
        return min(1.0, max(0.0, spentUSD / maxUSD))
    }

    public var hasTimingMeasurements: Bool {
        clocks.contains(where: \.hasMeasurements)
    }
}

/// Native macOS SwiftUI dashboard showing Canopy's boundary latency telemetry,
/// BudgetGuard cap, Privacy Shield redaction log, and observed provider health.
public struct TelemetryDashboardView: View {
    @ObservedObject var model: TelemetryDashboardModel
    let onEmergencyStop: () -> Void

    public init(model: TelemetryDashboardModel, onEmergencyStop: @escaping () -> Void = {}) {
        self.model = model
        self.onEmergencyStop = onEmergencyStop
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.isDemoFixture {
                demoBanner
            }
            headerBar
            budgetCard
            Picker("Section", selection: $model.selectedTab) {
                Text("Boundary Latency").tag(0)
                Text("Providers (\(model.providers.count))").tag(1)
                Text("Privacy Shield (\(model.redactionLog.count))").tag(2)
            }
            .pickerStyle(.segmented)

            Group {
                if model.selectedTab == 0 {
                    clocksSection
                } else if model.selectedTab == 1 {
                    providersSection
                } else {
                    redactionsSection
                }
            }
            .frame(minHeight: 240)
        }
        .padding(20)
        .frame(minWidth: 560, minHeight: 460)
    }

    private var demoBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "flask.fill")
                .foregroundStyle(.orange)
            Text("DEMO FIXTURE — Synthetic sample data only. Not live measurements.")
                .font(.caption.weight(.semibold))
            Spacer()
        }
        .padding(8)
        .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
    }

    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Label("Canopy Telemetry & Safety", systemImage: "waveform.path.ecg")
                    .font(.title2.bold())
                Text("Monotonic boundary timing · HMAC Policy Gate · Local Privacy Shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("100% Local Only", isOn: $model.localOnlyMode)
                .toggleStyle(.switch)
                .controlSize(.small)
            Button("Kill Switch", role: .destructive, action: onEmergencyStop)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
    }

    private var budgetCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Session BudgetGuard")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(String(format: "$%.4f / $%.2f USD", model.spentUSD, model.maxUSD))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(model.budgetRatio > 0.85 ? .red : .secondary)
            }
            ProgressView(value: model.budgetRatio)
                .tint(model.budgetRatio > 0.85 ? .red : .green)
            HStack {
                Label("Human Takeovers: \(model.takeoverCount)", systemImage: "hand.raised.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Label("Esc×2 Armed", systemImage: "shield.checkerboard")
                    .font(.caption2)
                    .foregroundStyle(.green)
            }
        }
        .padding(12)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private var clocksSection: some View {
        Group {
            if model.clocks.isEmpty || !model.hasTimingMeasurements {
                VStack(spacing: 8) {
                    Image(systemName: "clock.badge.questionmark")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("No measurements")
                        .font(.headline)
                    Text("Boundary timings appear here after real actions or planner calls are recorded on a monotonic clock.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(model.clocks) { sample in
                            HStack(alignment: .top) {
                                Circle()
                                    .fill(statusColor(for: sample))
                                    .frame(width: 8, height: 8)
                                    .padding(.top, 5)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(sample.label)
                                        .font(.callout)
                                    Text(sample.provenanceSummary)
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                                Spacer()
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(sample.displaySummary)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    if let budgetMs = sample.budgetMs {
                                        Text(String(format: "≤ %.0fms budget", budgetMs))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
        }
    }

    private func statusColor(for sample: TelemetryClockSample) -> Color {
        guard let withinBudget = sample.withinBudget else { return .secondary }
        return withinBudget ? .green : .orange
    }

    private var providersSection: some View {
        Group {
            if model.providers.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "server.rack")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("No measurements")
                        .font(.headline)
                    Text("No providers have been observed yet in this session.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(model.providers) { provider in
                            HStack {
                                Image(systemName: provider.circuitOpen ? "bolt.slash.fill" : "checkmark.circle.fill")
                                    .foregroundStyle(provider.circuitOpen ? .red : .green)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(provider.name).font(.callout.weight(.medium))
                                    Text("\(provider.tier) · route: \(provider.route) · n=\(provider.sampleCount)\(provider.missingCount > 0 ? " · missing=\(provider.missingCount)" : "")")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(provider.displayLatency)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(8)
                            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
        }
    }

    private var redactionsSection: some View {
        Group {
            if model.redactionLog.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "lock.shield")
                        .font(.largeTitle)
                        .foregroundStyle(.green)
                    Text("No secrets leaked. Privacy Shield is actively scanning frames and AX fields.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(model.redactionLog) { entry in
                            HStack {
                                Text(entry.category.uppercased())
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.18), in: Capsule())
                                Text("Redacted \(entry.count) item(s) in \(entry.source)")
                                    .font(.caption)
                                Spacer()
                                Text(entry.timestamp, style: .time)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }
}
