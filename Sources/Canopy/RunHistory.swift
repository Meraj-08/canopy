import CanopyEngine
import SwiftUI

@MainActor
private final class HistoryModel: ObservableObject {
    @Published var receipts = [RunReceipt]()
    @Published var unresolved = [UnresolvedEffectRecord]()
    @Published var notice = ""
    @Published var exportText = ""
    @Published var confirmClear = false
    private let archive = ReceiptArchive()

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
    @StateObject private var model = HistoryModel()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Saved run history").font(.title2.bold())
            Text("Timings and outcomes saved by earlier versions of Canopy.").foregroundStyle(.secondary)
            if !model.notice.isEmpty { Text(model.notice).textSelection(.enabled) }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(model.receipts, id: \.id) { receipt in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(receipt.phase.rawValue.capitalized).bold()
                                Spacer()
                                Text("\(receipt.actions) actions · \(receipt.observations) observations")
                            }
                            Text(receipt.summary).font(.caption)
                            Text("Dispatch · " + (receipt.dispatchCertainty?.rawValue ?? "unspecified"))
                                .font(.caption).foregroundStyle(.secondary)
                            if let route = receipt.route {
                                Text("Route · \(route.role.rawValue) \(route.id)").font(.caption)
                            }
                            if let cost = receipt.cost {
                                Text("Cost · \(cost.microUSD) microUSD").font(.caption)
                            }
                            if let issue = receipt.issue {
                                Text("Diagnostic · " + issue.rawValue).font(.caption).foregroundStyle(.secondary)
                            }
                            Grid(alignment: .leading, horizontalSpacing: 16) {
                                GridRow {
                                    Text("Step")
                                    Text("Status")
                                    Text("Actions")
                                    Text("Waiting")
                                    Text("Total")
                                }.foregroundStyle(.secondary)
                                ForEach(receipt.goals, id: \.index) { goal in
                                    GridRow {
                                        Text("\(goal.index)")
                                        Text(goal.phase.rawValue)
                                        Text("\(goal.actions)")
                                        Text("\(goal.waitingMS) ms")
                                        Text("\(goal.durationMS) ms")
                                    }
                                }
                            }.monospacedDigit()
                        }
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
