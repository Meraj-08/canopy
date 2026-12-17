import SwiftUI
import CanopyBrainClient

/// Built-in declarative routine descriptor matching Python `workflows.py`.
public struct CanopyRoutineItem: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let hindiTitle: String
    public let summary: String
    public let commandPrompt: String
    public let riskLevel: String
    public let estimatedSteps: Int
    public let requiresConfirmation: Bool

    public init(
        id: String,
        title: String,
        hindiTitle: String,
        summary: String,
        commandPrompt: String,
        riskLevel: String,
        estimatedSteps: Int,
        requiresConfirmation: Bool
    ) {
        self.id = id
        self.title = title
        self.hindiTitle = hindiTitle
        self.summary = summary
        self.commandPrompt = commandPrompt
        self.riskLevel = riskLevel
        self.estimatedSteps = estimatedSteps
        self.requiresConfirmation = requiresConfirmation
    }
}

/// Observable state for the multilingual Routine Library window (no `@State` macro).
@MainActor
public final class RoutineLibraryModel: ObservableObject {
    @Published public var routines: [CanopyRoutineItem] = [
        CanopyRoutineItem(
            id: "morning_standup",
            title: "Morning Standup Prep",
            hindiTitle: "सुबह की स्टैंडअप तैयारी",
            summary: "Collects open PRs, calendar agenda, and yesterday's notes into a clean summary.",
            commandPrompt: "Run morning standup prep workflow in preview mode",
            riskLevel: "Low",
            estimatedSteps: 4,
            requiresConfirmation: false
        ),
        CanopyRoutineItem(
            id: "inbox_triage",
            title: "Inbox Triage & Draft Replies",
            hindiTitle: "इनबॉक्स ट्रायएज और ड्राफ्ट रिप्लाई",
            summary: "Scans unread emails, labels newsletters, and prepares safe reply drafts without sending.",
            commandPrompt: "Triage my inbox and draft replies without sending",
            riskLevel: "Medium",
            estimatedSteps: 5,
            requiresConfirmation: true
        ),
        CanopyRoutineItem(
            id: "desktop_cleanup",
            title: "Desktop Screenshot Organizer",
            hindiTitle: "डेस्कटॉप स्क्रीनशॉट ऑर्गनाइज़र",
            summary: "Groups loose screenshots and PDFs into dated folders with full undo journal.",
            commandPrompt: "Organize desktop screenshots into dated folders",
            riskLevel: "Low",
            estimatedSteps: 3,
            requiresConfirmation: false
        ),
        CanopyRoutineItem(
            id: "pr_review_helper",
            title: "GitHub PR Diff Walkthrough",
            hindiTitle: "गिटहब पीआर डिफ वॉकथ्रू",
            summary: "Highlights risky changes, missing tests, and security edge cases on the open PR tab.",
            commandPrompt: "Review the active GitHub pull request and highlight edge cases",
            riskLevel: "Low",
            estimatedSteps: 4,
            requiresConfirmation: false
        )
    ]

    @Published public var searchQuery: String = ""
    @Published public var useHindiLabels: Bool = false
    @Published public var selectedRoutineId: String? = "morning_standup"
    @Published public var dryRunPreviewOnly: Bool = true

    public init() {}

    public var filteredRoutines: [CanopyRoutineItem] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return routines }
        return routines.filter {
            $0.title.lowercased().contains(q) ||
            $0.hindiTitle.lowercased().contains(q) ||
            $0.summary.lowercased().contains(q)
        }
    }

    public var selectedRoutine: CanopyRoutineItem? {
        routines.first { $0.id == selectedRoutineId } ?? filteredRoutines.first
    }
}

/// Native macOS SwiftUI view for browsing and launching Canopy's declarative
/// multilingual routines with mandatory dry-run preview toggle.
public struct RoutineLibraryView: View {
    @ObservedObject var model: RoutineLibraryModel
    let onLaunchRoutine: (CanopyRoutineItem, BrainExecutionMode) -> Void

    public init(
        model: RoutineLibraryModel,
        onLaunchRoutine: @escaping (CanopyRoutineItem, BrainExecutionMode) -> Void
    ) {
        self.model = model
        self.onLaunchRoutine = onLaunchRoutine
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Canopy Routine Library", systemImage: "sparkles.rectangle.stack")
                    .font(.title2.bold())
                Spacer()
                Toggle("हिन्दी / Hinglish", isOn: $model.useHindiLabels)
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            HStack(spacing: 10) {
                TextField("Filter routines…", text: $model.searchQuery)
                    .textFieldStyle(.roundedBorder)
                Toggle("Dry-Run Preview First", isOn: $model.dryRunPreviewOnly)
                    .controlSize(.small)
            }

            List(model.filteredRoutines) { item in
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(model.useHindiLabels ? item.hindiTitle : item.title)
                                .font(.headline)
                            Text(item.riskLevel)
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    (item.riskLevel == "Low" ? Color.green : Color.orange).opacity(0.18),
                                    in: Capsule()
                                )
                        }
                        Text(item.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("\(item.estimatedSteps) steps · \(item.requiresConfirmation ? "Confirm before write" : "Read-only / reversible")")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Button(model.dryRunPreviewOnly ? "Preview" : "Run") {
                        model.selectedRoutineId = item.id
                        let mode: BrainExecutionMode = model.dryRunPreviewOnly ? .dryRun : .drive
                        onLaunchRoutine(item, mode)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.vertical, 4)
            }
            .listStyle(.inset)
        }
        .padding(18)
        .frame(minWidth: 540, minHeight: 420)
    }
}
