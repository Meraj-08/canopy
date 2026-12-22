import Foundation
import CanopyEngine
import SwiftUI

extension RunReceipt {
    var outcomeText: String {
        switch phase {
        case .complete: "Task completed"
        case .stopped: "Task stopped"
        case .uncertain: "Task needs attention"
        case .blocked: "Task could not start"
        default: "Task recorded"
        }
    }

    var durationText: String {
        if durationMS < 1_000 {
            return "\(durationMS) ms"
        }
        return String(format: "%.1f s", Double(durationMS) / 1_000)
    }

    var costText: String {
        // A saved zero cannot tell a free local run from a plan with extra charges, so it is never shown as $0.00.
        guard let cost, cost.microUSD > 0 else { return "Cost unknown" }
        let amount = String(format: "$%.4f", Double(cost.microUSD) / 1_000_000)
        return cost.estimated ? "About \(amount)" : amount
    }

    var modelText: String {
        route?.model ?? "Not recorded"
    }

    var activityText: String {
        let actionWord = actions == 1 ? "action" : "actions"
        let observationWord = observations == 1 ? "observation" : "observations"
        return "\(actions) \(actionWord), \(observations) \(observationWord)"
    }
}

@MainActor
final class RunHistoryModel: ObservableObject {
    @Published var receipts = [RunReceipt]()
    @Published var unresolved = [UnresolvedEffectRecord]()
    @Published var notice = ""
    @Published var exportText = ""
    @Published var confirmClear = false
    let archive: ReceiptArchive

    init(archive: ReceiptArchive = ReceiptArchive()) {
        self.archive = archive
    }

    func refresh() {
        do {
            receipts = try archive.list()
            unresolved = try archive.unresolvedEffects()
            if unresolved.isEmpty {
                notice = receipts.isEmpty ? "No saved run timings." : ""
            } else {
                notice = ReceiptArchive.HistoryClearReport.warning(for: unresolved.count)
            }
        } catch {
            notice = error.localizedDescription
        }
    }

    func clear(acknowledgeUnresolved: Bool = false) {
        do {
            let report = try archive.clear(acknowledgeUnresolved: acknowledgeUnresolved)
            refresh()
            if let warning = report.warning { notice = warning }
        } catch {
            notice = error.localizedDescription
        }
    }

    func exportJSON() {
        do { exportText = String(decoding: try archive.exportJSON(), as: UTF8.self) }
        catch { notice = error.localizedDescription }
    }

    func exportMarkdown() {
        do { exportText = try archive.exportMarkdown() }
        catch { notice = error.localizedDescription }
    }
}

struct RunDetails: View {
    @StateObject private var model = RunHistoryModel()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("What Canopy did").font(.title2.bold())
            Text("Tasks saved on this Mac.").foregroundStyle(.secondary)
            if !model.notice.isEmpty { Text(model.notice).textSelection(.enabled) }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(model.receipts, id: \.id) { receipt in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(receipt.outcomeText).bold()
                                Spacer()
                                Text(receipt.durationText).monospacedDigit()
                            }
                            Text(receipt.activityText).font(.caption).foregroundStyle(.secondary)
                            HStack {
                                Text("Cost: \(receipt.costText)")
                                Text("Model: \(receipt.modelText)")
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            DisclosureGroup("Technical details") {
                                Text("Record: \(receipt.id.uuidString)")
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.vertical, 6)
                        Divider()
                    }
                }.padding(.trailing, 8)
            }
            if !model.unresolved.isEmpty {
                Text("Unresolved effects").font(.headline)
                ForEach(model.unresolved) { effect in
                    Text("\(effect.effectID) · \(effect.certainty.rawValue) · \(effect.reason)")
                        .font(.caption)
                }
            }
            if !model.exportText.isEmpty {
                ScrollView {
                    Text(model.exportText)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 120)
            }
            HStack {
                Button("Export JSON") { model.exportJSON() }
                    .disabled(model.receipts.isEmpty && model.unresolved.isEmpty)
                Button("Export Markdown") { model.exportMarkdown() }
                    .disabled(model.receipts.isEmpty && model.unresolved.isEmpty)
                Spacer()
                Button("Clear saved…") { model.confirmClear = true }
                    .disabled(model.receipts.isEmpty && model.unresolved.isEmpty)
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 560, height: 520)
        .onAppear(perform: model.refresh)
        .confirmationDialog(
            model.unresolved.isEmpty
                ? "Clear saved run timings?"
                : "Clear saved timings? Unresolved effects stay until you acknowledge them.",
            isPresented: $model.confirmClear
        ) {
            Button("Clear saved timings", role: .destructive) { model.clear() }
            if !model.unresolved.isEmpty {
                Button("Acknowledge unresolved and clear all", role: .destructive) {
                    model.clear(acknowledgeUnresolved: true)
                }
            }
        }
    }
}
