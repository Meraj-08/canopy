import CanopyDesktop
import Foundation
import Testing
@testable import Canopy

@MainActor
struct LiveWorkflowTests {
    private let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private var file: URL { directory.appending(path: "routines.json") }
    private var library: RoutineLibrary { RoutineLibrary(directory: directory) }

    @Test func importsOnlyExactTextForExplicitReview() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = "Draft in TextEdit: नमस्ते · Cafe\u{301} then open Safari\r\nInspect TextEdit"
        try library.save(name: "Bilingual", source: source)
        let bytes = try Data(contentsOf: file)
        let draft = GoalDraft()
        draft.text = "Unsubmitted goal"
        guard case .items(let items) = try library.review() else {
            Issue.record("Expected a readable original")
            return
        }
        let goal = try #require(items.first?.reviewGoal)
        #expect(draft.text == "Unsubmitted goal")
        draft.load(goal)
        #expect(Data(draft.text.utf8) == Data(source.utf8))
        #expect(draft.notice.contains("Review"))
        draft.text = "Edited"
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func unsupportedEntriesStayReadOnlyBesideImportableOnes() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try library.save(name: "Valid", source: "Open Calculator")
        try library.save(name: "Template", source: "Draft in TextEdit: {{input}}")
        try library.save(name: "Old", source: "Open TextEdit")
        let old = try String(contentsOf: file, encoding: .utf8)
            .replacingOccurrences(of: "Open TextEdit", with: "Move it left")
        let original = Data(old.utf8)
        try original.write(to: file)
        guard case .items(let items) = try library.review() else {
            Issue.record("An obsolete command must not hide other entries")
            return
        }
        #expect(items.compactMap(\.reviewGoal) == ["Open Calculator"])
        #expect(items.filter { $0.reviewGoal == nil }.map(\.source) ==
                ["Move it left", "Draft in TextEdit: {{input}}"])
        #expect(throws: RoutineLibrary.Failure.corrupt) { try library.list() }
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func unknownSchemasAndDamagedFilesExportOriginalBytes() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try library.save(name: "Known", source: "Open Calculator")
        let known = try String(contentsOf: file, encoding: .utf8)
        for value in [known.replacingOccurrences(of: "\"source\":", with: "\"mode\":\"drive\",\"source\":"),
                      #"{"version":2,"routines":[]}"#, "{", ""] {
            let original = Data(value.utf8)
            try original.write(to: file)
            guard case .original(let export) = try library.review() else {
                Issue.record("Unknown fields must not be silently discarded")
                return
            }
            #expect(export == original)
            #expect(try Data(contentsOf: file) == original)
        }
    }

    @Test func reviewCannotExportThroughASymlink() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try library.save(name: "Valid", source: "Open Calculator")
        let other = directory.appending(path: "private.json")
        try FileManager.default.moveItem(at: file, to: other)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
        #expect(throws: RoutineLibrary.Failure.unavailable) { try library.review() }
    }

    @Test func promptsAcceptFreeTextWithoutMutatingLegacyStorage() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try library.save(name: "Valid", source: "Open Calculator")
        let original = try Data(contentsOf: file)
        let prompts = RoutineLibrary(directory: directory, storage: .prompts)
        #expect(throws: RoutineLibrary.Failure.emptyPrompt) {
            try prompts.save(name: "Empty", source: "  \n ")
        }
        let source = "Find tomorrow’s two earliest trains.\nDraft a note."
        let prompt = try prompts.save(name: "Trains", source: source)
        #expect(try prompts.list().first?.source == source)
        try prompts.remove(id: prompt.id)
        #expect(try prompts.list().isEmpty)
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func staleLinksCannotChangeDraftOrSelectAWorkflow() throws {
        let draft = GoalDraft()
        draft.load("Reviewed draft")
        for link in ["canopy://run?command=Open%20Calculator&mode=drive", "canopy://compose",
                     "canopy://workflow/run", "CANOPY://routine/123?run=true",
                     "canopy:runSteps", "canopy://goal?text=Open%20Safari", "file:///tmp/routines.json"] {
            draft.openURL(try #require(URL(string: link)))
            #expect(draft.notice.contains("links"))
            #expect(draft.text == "Reviewed draft")
            #expect(!draft.prompts && !draft.history)
        }
    }

    // Guard the actual app target, including new files. The regression
    // executable intentionally retains its own fixed scenario interpreters.
    @Test func shippingUIOnlySubmitsExplicitLiveGoals() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let app = root.appending(path: "Sources/Canopy")
        let files = try FileManager.default.subpathsOfDirectory(atPath: app.path)
            .filter { $0.hasSuffix(".swift") }
        var sources = [String: String]()
        for file in files {
            sources[file] = try String(contentsOf: app.appending(path: file), encoding: .utf8)
        }
        let all = sources.values.joined(separator: "\n")
        for forbidden in ["WorkflowEditor", "Compose…", "runSteps", "Run workflow", "PlannerSheet",
                          "ExecutionEngine(", "runFixture(", "WorkflowPlan.parse",
                          "ControlRoom(", "onLaunchRoutine", "ExecutionBroker.local(instructions)",
                          "GuidanceSpeech", "AVSpeechSynthesizer", "playVoiceOut", "--workflow-test",
                          "handlesExternalEvents", "kAEGetURL"] {
            #expect(!all.contains(forbidden), "Retired entry point: \(forbidden)")
        }
        // Whole word: PreliminarySpeechCoordinator only times speech and never acts.
        #expect(all.range(of: #"\bCoordinator\("#, options: .regularExpression) == nil, "Retired entry point: Coordinator(")
        #expect(all.components(separatedBy: "LiveSessionController(").count == 2)
        #expect(all.contains("LiveSessionController(preferences: preferences, modelExists: RetiredModels.exists)"))
        #expect(!all.contains(".sendCommand("))
        // The menu bar and command panel submit through ConnectedPanel. Onboarding keeps its own preview submit.
        let submitters = ["WorkspaceView.swift", "Onboarding/OnboardingHost.swift", "Panel/ConnectedPanel.swift"]
        #expect(sources["CanopyApp.swift"]?.contains(".submitDraft(") == false)
        #expect(sources["CanopyApp.swift"]?.contains("openHistory: openHistory") == true)
        #expect(sources["CanopyApp.swift"]?.contains("openHistory: openWorkspace") == false)
        #expect(sources["CanopyAppDelegate.swift"]?.contains("self?.openHistory()") == true)
        #expect(all.components(separatedBy: ".submitDraft(").count == submitters.count + 1)
        for file in submitters {
            #expect(sources[file]?.components(separatedBy: ".submitDraft(").count == 2)
        }
        let controller = try #require(sources["LiveSessionController.swift"])
        #expect(controller.contains("sendCommand(draft.text, mode: activeMode)"))
        #expect(all.components(separatedBy: "sendCommand(").count == 3)
        let appNotesReview = try #require(sources["AppNotesReviewView.swift"])
        #expect(all.components(separatedBy: ".submitDraftWithAppNotes(").count == 2)
        #expect(appNotesReview.contains("Button(\"Send preview with selected notes\")"))
        #expect(appNotesReview.contains("Your planner, including any allowed cloud fallback, can receive them."))
        #expect(appNotesReview.contains("session.submitDraftWithAppNotes(review, selected: editor.selected)"))
        let workspace = try #require(sources["WorkspaceView.swift"])
        #expect(workspace.contains("Button(action: { submitGoal(nil) })"))
        #expect(workspace.contains("submitGoal(route.id)"))
        #expect(workspace.contains("session.submitDraft(destination: destination)"))
        #expect(workspace.components(separatedBy: "submitGoal").count == 7)
        #expect(!workspace.contains("onSubmit"))
        #expect(workspace.contains("RunDetails()"))
        #expect(workspace.contains(".onOpenURL { draft.openURL($0) }"))
        #expect(all.components(separatedBy: ".onOpenURL").count == 2)
        let review = try #require(sources["RoutineLibraryView.swift"])
        #expect(review.contains("draft.load("))
        #expect(!review.contains("liveSession") && !review.contains("submitGoal"))
        let bundle = try String(contentsOf: root.appending(path: "scripts/bundle.sh"), encoding: .utf8)
        #expect(!bundle.contains("CFBundleURL") && !bundle.contains("CanopySmoke"))
        let audio = try String(contentsOf: root.appending(path: "Sources/CanopyBrainClient/AudioCaptureStreamer.swift"),
                               encoding: .utf8)
        #expect(!audio.contains("AVAudioPlayerNode") && !audio.contains("playVoiceOut"))
    }
}
