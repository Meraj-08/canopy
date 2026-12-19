import CanopyEngine
import SwiftUI

@MainActor
private final class HistoryModel: ObservableObject {
    @Published var receipts = [RunReceipt]()
    @Published var notice = ""
    @Published var confirmClear = false
    private let archive = ReceiptArchive()

    func refresh() {
        do {
            receipts = try archive.list()
            notice = receipts.isEmpty ? "No saved run timings." : ""
        } catch {
            notice = error.localizedDescription
        }
    }

    func clear() {
        do { try archive.clear(); refresh() }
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
            HStack {
                Button("Clear saved…") { model.confirmClear = true }.disabled(model.receipts.isEmpty)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 515, height: 475)
        .onAppear(perform: model.refresh)
        .confirmationDialog("Clear saved run timings?", isPresented: $model.confirmClear) {
            Button("Clear saved timings", role: .destructive) {
                model.clear()
            }
        }
    }
}
