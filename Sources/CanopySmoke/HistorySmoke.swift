import AppKit
import CanopyEngine

extension Workspace {
    func historySmokeTest() async {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Canopy-History-" + UUID().uuidString)
        receiptArchive = ReceiptArchive(directory: folder)
        // Use temporary storage and leave user preferences alone.
        recordingHistory = true
        instructions = "Open Calculator\nInspect it"
        runFixture()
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
