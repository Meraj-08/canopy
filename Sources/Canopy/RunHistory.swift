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
        if durationMS >= 60_000 {
            let seconds = durationMS / 1_000
            return "\(seconds / 60) min \(seconds % 60) s"
        }
        return String(format: "%.1f s", Double(durationMS) / 1_000)
    }

    /// True only when the saved route points at this Mac's own loopback address.
    var ranOnThisMac: Bool {
        guard let endpoint = route?.endpoint, let host = URL(string: endpoint)?.host?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "::1"].contains(host)
    }

    var costText: String {
        switch cost?.basis {
        case .planExtraCharges: return "Your plan, extra charges possible"
        case .includedInPlan: return "Included in your plan"
        case .unknown: return "Cost unknown"
        case .estimate, nil:
            if let cost, cost.microUSD > 0 {
                let amount = String(format: "$%.4f", Double(cost.microUSD) / 1_000_000)
                return cost.estimated || cost.basis == .estimate ? "About \(amount)" : amount
            }
            // A saved zero cannot tell a free run from a plan with extra charges, so only a run on this Mac is called free.
            return ranOnThisMac ? "No charge, ran on this Mac" : "Cost unknown"
        }
    }

    var modelText: String {
        if ranOnThisMac { return "A model on this Mac" }
        guard let model = route?.model else { return "Not recorded" }
        return Self.friendlyModelName(model)
    }

    static func friendlyModelName(_ token: String) -> String {
        var name = token
        if let range = name.range(of: #"[-_]\d{8}$"#, options: .regularExpression) { name.removeSubrange(range) }
        let words = name.split(whereSeparator: { $0 == "-" || $0 == "_" }).map { word -> String in
            let text = String(word)
            return text.lowercased() == "gpt" ? "GPT" : text.prefix(1).uppercased() + text.dropFirst()
        }
        return words.isEmpty ? token : words.joined(separator: " ")
    }

    /// One plain sentence built only from facts the record holds: counts, the saved result and the saved reason.
    var summaryText: String {
        let changes = actions == 1 ? "1 change" : "\(actions) changes"
        var sentence: String
        switch dispatchCertainty {
        case .observedEffect: sentence = "Made \(changes) and checked the result."
        case .possiblySent: sentence = "Tried \(changes) but could not confirm the result."
        default: sentence = actions == 0 ? "Looked at your screen and changed nothing." : "Nothing was sent to your Mac."
        }
        if let reason = issue?.plainReason { sentence += " " + reason }
        return sentence
    }

    var activityText: String {
        let actionWord = actions == 1 ? "action" : "actions"
        let observationWord = observations == 1 ? "look at the screen" : "looks at the screen"
        return "\(actions) \(actionWord), \(observations) \(observationWord)"
    }
}

extension RunIssue {
    var plainReason: String? {
        switch self {
        case .cancelled: "You stopped it."
        case .timeout: "It took too long."
        case .declined: "You chose not to continue."
        case .permission: "A Mac permission was missing."
        case .missingApplication: "The app was not open."
        case .focusChanged: "The window changed while it worked."
        case .budget: "It reached its spending limit."
        default: nil
        }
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
