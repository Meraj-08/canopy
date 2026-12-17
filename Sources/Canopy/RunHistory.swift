import AppKit
import CanopyEngine
import SwiftUI

extension Workspace {
    private static let historyPreference = "canopy.persistRunHistory"

    func loadRunHistory() {
        // Acceptance scenarios expect a fresh session with no user writes.
        guard !CommandLine.arguments.contains(where: { $0.hasSuffix("-test") }) else { return }
        recordingHistory = UserDefaults.standard.bool(forKey: Self.historyPreference)
        refreshHistory()
    }

    func setHistoryRecording(_ enabled: Bool) {
        recordingHistory = enabled
        UserDefaults.standard.set(enabled, forKey: Self.historyPreference)
        refreshHistory()
    }

    func refreshHistory() {
        do {
            archivedReceipts = try receiptArchive.list()
            archiveNotice = ""
        } catch {
            archivedReceipts = []
            archiveNotice = error.localizedDescription
        }
    }

    func record(_ receipt: RunReceipt) {
        receipts = [receipt] + receipts.prefix(19)
        guard recordingHistory else { return }
        do {
            try receiptArchive.append(receipt)
            refreshHistory()
        } catch {
            archiveNotice = error.localizedDescription
        }
    }

    func clearArchive() {
        do {
            try receiptArchive.clear()
            refreshHistory()
        } catch {
            archiveNotice = error.localizedDescription
        }
    }

    var displayedReceipts: [RunReceipt] {
        var ids = Set<UUID>()
        return Array((receipts + archivedReceipts).lazy.filter { ids.insert($0.id).inserted }.prefix(20))
    }

    func historySmokeTest() async {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Canopy-History-" + UUID().uuidString)
        receiptArchive = ReceiptArchive(directory: folder)
        // Use temporary storage and leave user preferences alone.
        recordingHistory = true
        instructions = "Open Calculator\nInspect it"
        runSteps()
        await task?.value
        do {
            let reopened = ReceiptArchive(directory: folder)
            let saved = try reopened.list()
            guard saved.count == 1, saved == receipts, saved.first?.verifiedGoals == 2,
                  NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.calculator" else { exit(1) }
            try reopened.clear()
            guard try reopened.list().isEmpty else { exit(1) }
            try? FileManager.default.removeItem(at: folder)
            print("Archived a real Calculator run, reopened the receipt and cleared the test archive.")
        } catch {
            print(error.localizedDescription)
            exit(1)
        }
        exit(0)
    }
}

struct RunHistoryControls: View {
    @ObservedObject var model: Workspace

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Toggle("Keep run timings on this Mac", isOn: Binding(
                    get: { model.recordingHistory },
                    set: { model.setHistoryRecording($0) }
                ))
                Spacer()
                Button("Clear saved…") { model.confirmClearHistory = true }
                    .disabled(model.archivedReceipts.isEmpty && model.archiveNotice.isEmpty)
            }
            if !model.archiveNotice.isEmpty {
                Text(model.archiveNotice).font(.caption).foregroundStyle(.orange)
            }
        }
        .confirmationDialog("Clear saved run timings?", isPresented: $model.confirmClearHistory) {
            Button("Clear saved timings", role: .destructive) { model.clearArchive() }
        }
    }
}
