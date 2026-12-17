import AppKit
import CanopyDesktop
import SwiftUI

@MainActor
final class PreflightReview: ObservableObject {
    @Published var findings: [PreflightFinding] = []
    @Published private(set) var permissions: PermissionDiagnostics?

    func refresh(_ steps: [Intent]) {
        permissions = PermissionDiagnostics.current()
        findings = Preflight.check(steps)
    }
}

struct PreflightView: View {
    let steps: [Intent]
    let display: CGDirectDisplayID?

    private var previewArea: CGRect? {
        let screen = if let display {
            NSScreen.screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display
            }
        } else { NSScreen.screens.first }
        guard let size = screen?.visibleFrame.size, size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: .zero, size: size)
    }
    @StateObject private var review = PreflightReview()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Preview workflow", systemImage: "checklist").font(.title2.bold())
                Spacer()
                Button("Refresh") { review.refresh(steps) }
            }
            Text("Checks the current Mac without running any commands. Focus, permissions and page contents can change during execution.")
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let permissions = review.permissions {
                        GroupBox("Permissions for this build") {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(PermissionDiagnostics.Capability.allCases) { capability in
                                    LabeledContent(capability.rawValue, value: permissions[capability].rawValue)
                                }
                                Text("Preview does not request access. A missing grant only matters for a step that needs it.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    ForEach(Array(steps.enumerated()), id: \.offset) { index, intent in
                        let items = review.findings.filter { $0.index == index + 1 }
                        VStack(alignment: .leading, spacing: 6) {
                            Text("\(index + 1).  " + intent.summary).bold().textSelection(.enabled)
                            if case .open(let app, let placement?) = intent, let work = previewArea {
                                PlacementPreview(app: app, placement: placement, work: work)
                            }
                            if items.isEmpty {
                                Label("No known blocker", systemImage: "checkmark.circle")
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                                Label(item.message, systemImage: item.blocked ? "exclamationmark.triangle" : "info.circle")
                                    .foregroundStyle(item.blocked ? Color.orange : Color.secondary)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Divider()
                    }
                }.padding(.trailing, 8)
            }
            HStack {
                let blocked = Set(review.findings.filter(\.blocked).map(\.index)).count
                Text(blocked == 0 ? "No known blockers" : "Steps needing attention · \(blocked)").bold()
                Spacer()
                Button("Back to review") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 510, height: 480)
            .onAppear { review.refresh(steps) }
    }
}

extension Workspace {
    func preflightSmokeTest() async {
        instructions = "Open Calculator\nInspect it\nDraft in TextEdit: Canopy preflight\nSave result as PDF"
        guard let steps = plan else { exit(1) }
        let front = NSWorkspace.shared.frontmostApplication
        let before = receipts.count
        let findings = Preflight.check(steps)
        guard !findings.contains(where: \.blocked),
              NSWorkspace.shared.frontmostApplication == front,
              receipts.count == before, !running else {
            print(findings.map(\.message))
            exit(1)
        }
        if !AXIsProcessTrusted() {
            let denied = Preflight.check([.open(.textEdit, nil), .read(.textEdit)])
            guard denied.contains(where: { $0.index == 2 && $0.blocked }) else { exit(1) }
            print("Identified the missing Accessibility grant without asking the OS for access.")
        }
        runSteps()
        await task?.value
        print(outcome, desktopStatus)
        guard receipts.first?.verifiedGoals == 4, receipts.first?.issue == nil,
              previousApp == .preview, outcome == "Complete" else { exit(1) }
        exit(0)
    }
}
