import AppKit
import CanopyDesktop
import PDFKit

extension Workspace {
    func documentSmokeTest() async {
        let phrase = "Canopy test · नमस्ते · then open Safari"
        instructions = "Draft in TextEdit: " + phrase + "\nSave result as PDF\nInspect Preview"
        runFixture()
        await task?.value
        print(outcome, desktopStatus)
        guard outcome == "Complete", previousApp == .preview, receipts.first?.verifiedGoals == 3,
              receipts.first?.actions == 4, desktopStatus.contains(" × "),
              let range = desktopStatus.range(of: #"Canopy-[0-9A-F-]+\.pdf"#, options: .regularExpression),
              let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { exit(1) }
        let file = root.appendingPathComponent("Canopy/Exports").appendingPathComponent(String(desktopStatus[range]))
        guard let pdf = PDFDocument(url: file), pdf.pageCount == 1, let text = pdf.string,
              text.contains("Canopy test"), text.contains("then open Safari") else { exit(1) }
        print("Reopened PDF and verified selectable text and Preview delivery.")
        if !AXIsProcessTrusted() {
            instructions = "Read Preview\nSave result to TextEdit"
            runFixture()
            await task?.value
            guard outcome == "Incomplete", desktopStatus.contains("Accessibility"),
                  receipts.first?.actions == 0, receipts.first?.issue == .permission, localExcerpt == nil else { exit(1) }
            print("Denied read blocked downstream writes.")
        } else {
            print("Test positive read access separately with a reviewed document.")
        }
        exit(0)
    }
}
