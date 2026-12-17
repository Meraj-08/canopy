import SwiftUI
import CanopyBrainClient

/// Live telemetry & safety state backing the native macOS Telemetry Dashboard.
@MainActor
public final class TelemetryDashboardModel: ObservableObject {
    public struct ClockSample: Identifiable, Sendable, Equatable {
        public let id = UUID()
        public let label: String
        public let p50Ms: Double
        public let p95Ms: Double
        public let budgetMs: Double

        public init(label: String, p50Ms: Double, p95Ms: Double, budgetMs: Double) {
            self.label = label
            self.p50Ms = p50Ms
            self.p95Ms = p95Ms
            self.budgetMs = budgetMs
        }

        public var withinBudget: Bool { p95Ms <= budgetMs }
    }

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

    public struct ProviderHealth: Identifiable, Sendable, Equatable {
        public let id: String
        public let name: String
        public let tier: String
        public let circuitOpen: Bool
        public let latencyMs: Double

        public init(id: String, name: String, tier: String, circuitOpen: Bool, latencyMs: Double) {
            self.id = id
            self.name = name
            self.tier = tier
            self.circuitOpen = circuitOpen
            self.latencyMs = latencyMs
        }
    }

    @Published public var clocks: [ClockSample] = [
        ClockSample(label: "Capture → FrameGate", p50Ms: 8.4, p95Ms: 14.2, budgetMs: 30.0),
        ClockSample(label: "AX Tree Crawl", p50Ms: 11.2, p95Ms: 22.8, budgetMs: 45.0),
        ClockSample(label: "Privacy Shield Scrub", p50Ms: 1.9, p95Ms: 4.1, budgetMs: 15.0),
        ClockSample(label: "Policy Gate + HMAC", p50Ms: 0.4, p95Ms: 0.9, budgetMs: 5.0),
        ClockSample(label: "Model First-Token", p50Ms: 245.0, p95Ms: 410.0, budgetMs: 650.0),
        ClockSample(label: "CGEvent Dispatch", p50Ms: 3.1, p95Ms: 6.4, budgetMs: 20.0)
    ]

    @Published public var providers: [ProviderHealth] = [
        ProviderHealth(id: "gemini", name: "Gemini 2.5 Flash Live", tier: "Cloud Primary", circuitOpen: false, latencyMs: 245),
        ProviderHealth(id: "claude", name: "Claude 3.7 Sonnet", tier: "Cloud Fallback", circuitOpen: false, latencyMs: 390),
        ProviderHealth(id: "openai", name: "GPT-4o Realtime", tier: "Cloud Fallback", circuitOpen: false, latencyMs: 320),
        ProviderHealth(id: "ollama", name: "Ollama Local (Qwen2.5-VL)", tier: "100% Local Offline", circuitOpen: false, latencyMs: 180)
    ]

    @Published public var redactionLog: [RedactionEvent] = []
    @Published public var spentUSD: Double = 0.0
    @Published public var maxUSD: Double = 2.0
    @Published public var localOnlyMode: Bool = false
    @Published public var takeoverCount: Int = 0
    @Published public var selectedTab: Int = 0

    public init() {}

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
        if redactionCount > redactionLog.reduce(0, { $0 + $1.count }) {
            let delta = redactionCount - redactionLog.reduce(0, { $0 + $1.count })
            recordRedaction(category: "privacy_shield", source: "live_frame", count: delta)
        }
    }

    public var budgetRatio: Double {
        guard maxUSD > 0 else { return 0 }
        return min(1.0, max(0.0, spentUSD / maxUSD))
    }
}

/// Native macOS SwiftUI dashboard showing Canopy's 6-clock latency telemetry,
/// BudgetGuard cap, Privacy Shield redaction log, and cloud-to-local failover.
public struct TelemetryDashboardView: View {
    @ObservedObject var model: TelemetryDashboardModel
    let onEmergencyStop: () -> Void

    public init(model: TelemetryDashboardModel, onEmergencyStop: @escaping () -> Void = {}) {
        self.model = model
        self.onEmergencyStop = onEmergencyStop
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerBar
            budgetCard
            Picker("Section", selection: $model.selectedTab) {
                Text("6-Clock Latency").tag(0)
                Text("Providers").tag(1)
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

    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Label("Canopy Telemetry & Safety", systemImage: "waveform.path.ecg")
                    .font(.title2.bold())
                Text("Real-time 6-clock latency · HMAC Policy Gate · Local Privacy Shield")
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
        VStack(alignment: .leading, spacing: 8) {
            ForEach(model.clocks) { sample in
                HStack {
                    Circle()
                        .fill(sample.withinBudget ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(sample.label)
                        .font(.callout)
                    Spacer()
                    Text(String(format: "p50 %.1fms · p95 %.1fms", sample.p50Ms, sample.p95Ms))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(String(format: "(≤ %.0fms)", sample.budgetMs))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 4)
            }
        }
    }

    private var providersSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(model.providers) { provider in
                HStack {
                    Image(systemName: provider.circuitOpen ? "bolt.slash.fill" : "checkmark.circle.fill")
                        .foregroundStyle(provider.circuitOpen ? .red : .green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(provider.name).font(.callout.weight(.medium))
                        Text(provider.tier).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(String(format: "%.0f ms", provider.latencyMs))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(8)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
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
