import CanopyBrainClient
import CanopySpeech
import Foundation
import Testing
@testable import Canopy

struct PanelSessionFactsTests {
    @Test func launchPreviewIsNotLabeledActAndGuideSubmitsGuide() {
        let launch = PanelModeChoice(returnMode: .dryRun, watching: false, active: .dryRun, watchOpen: false)
        #expect(launch.selection == .act)
        #expect(launch.actTitle == "Preview")
        #expect(launch.executionMode(for: .act) == .dryRun)
        #expect(launch.executionMode(for: .guide) == .guide)

        var drive = PanelModeChoice(returnMode: .drive, watching: false, active: .drive, watchOpen: false)
        #expect(drive.actTitle == "Drive")
        #expect(drive.executionMode(for: .guide) == .guide)
        drive.active = .guide
        #expect(drive.selection == .guide)
        #expect(drive.actTitle == "Drive")
        #expect(drive.executionMode(for: .act) == .drive)
    }

    @Test @MainActor func anOpenAliasIsNotSubmittedUntilTheCanonicalNameIsConfirmed() async {
        let draft = GoalDraft()
        var sent: [String] = []
        let started = PanelDraftGate.submit("open Aperçu", draft: draft, isPrivate: false, resolve: { name in
            name == "Aperçu" ? "open preview" : nil
        }, send: { sent.append(draft.text); return true })
        #expect(!started && sent.isEmpty)
        await draft.openLookup?.value
        #expect(draft.text == "open preview")
        #expect(draft.notice.contains("Review"))
        let confirmed = PanelDraftGate.submit(draft.text, draft: draft, isPrivate: false, resolve: { _ in nil },
                                               send: { sent.append(draft.text); return true })
        #expect(confirmed && sent == ["open preview"])
    }

    @Test @MainActor func aDiscardedVoiceSuggestionIsNotRestored() {
        let draft = GoalDraft()
        let discarded = PanelDraftGate.submit("click send", draft: draft, isPrivate: false, resolve: { _ in nil },
                                               keepAfterRefusal: { false }, send: {
            draft.text = ""
            return false
        })
        #expect(!discarded && draft.text.isEmpty)
        let refused = PanelDraftGate.submit("click send", draft: draft, isPrivate: false, resolve: { _ in nil },
                                             send: { false })
        #expect(!refused && draft.text == "click send")
    }

    @Test func aPreparedWatchJobSelectsWatchWithoutChangingExecutionMode() {
        let open = PanelModeChoice(returnMode: .drive, watching: false, active: .drive, watchOpen: true)
        #expect(open.selection == .watch)
        #expect(open.executionMode(for: .watch) == nil)
        #expect(open.executionMode(for: .act) == .drive)
    }

    @Test func theAssistantKeepsTranscriptReviewAndTheExpandedWatchPicker() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let hud = try String(contentsOf: root.appending(path: "Sources/Canopy/CanopyHUD.swift"), encoding: .utf8)
        let panel = try String(contentsOf: root.appending(path: "Sources/Canopy/Panel/ConnectedPanel.swift"), encoding: .utf8)
        #expect(hud.contains("Button(\"Use transcript\")"))
        #expect(hud.contains("Button(\"Discard transcript\")"))
        #expect(hud.contains("draft.notice"))
        #expect(hud.contains("watchPanel"))
        #expect(!hud.contains("if liveSession.pipWatch.phase != .closed"))
        #expect(panel.contains("if session.drivePause.reviewing"))
        #expect(panel.contains("session.confirmPausedTask()"))
        #expect(panel.contains("session.submitCommand(\"Resume\""))
        #expect(!panel.contains("submitReviewed(\"Resume\")"))
        #expect(panel.contains("openPip()"))
        #expect(panel.contains("if mode != .watch"))
    }

    @Test func watchHidesTheOrdinaryComposer() {
        var state = PanelState()
        #expect(!PanelPresentation(state: state, mode: .watch).showsComposer)
        state.task.state = .working
        #expect(!PanelPresentation(state: state, mode: .watch).showsComposer)
    }

    @Test @MainActor func driveWatchDoesNotSubmitOrdinaryTextAndContinueKeepsTheDraft() {
        let session = LiveSessionController(defaults: UserDefaults(suiteName: UUID().uuidString)!, foreground: { nil })
        session.selectMode(.drive)
        session.draft.text = "keep this correction"
        let link = PanelConnection(session: session, stopPending: false, mode: .watch,
                                   openPip: {}, openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {})
        _ = link.perform(.submit("rename the file on the desktop"))
        _ = link.perform(.tryAgain)
        #expect(session.activeMode == .drive)
        #expect(!session.isRunning)
        #expect(session.draft.text == "keep this correction")

        let acting = PanelConnection(session: session, stopPending: false, mode: .act,
                                     openPip: {}, openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {})
        _ = acting.perform(.continueTask)
        #expect(session.draft.text == "keep this correction")
        #expect(session.statusLine == "No paused Drive task in this conversation.")

        session.drivePause.hold(UUID(), now: .now - .seconds(301))
        let freshResume = session.drivePause.allowsResume(confirmed: false)
        #expect(!freshResume)
        #expect(session.drivePause.reviewing)
        _ = acting.perform(.continueTask)
        #expect(session.draft.text == "keep this correction")
    }

    @Test @MainActor func panelNamesCheckerBeforeRetryAndRemovesItOnRevocation() throws {
        let domain = "PanelChecker." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        let link = PanelConnection(session: session, stopPending: false, mode: .act,
                                   openPip: {}, openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {})
        let model = "gemini:gemini-3.5-flash-lite"
        #expect(session.preferences.update { $0.providerChain = model })
        #expect(session.preferences.update { $0.localOnly = false })
        #expect(session.setSharing(.text, company: "OpenAI", enabled: true))
        #expect(PanelCopy.recipients(link.state) == "A task may go to Google.")
        #expect(!session.discloseChecker(.openai, providers: [model]))
        let message = "A task may go to Google. OpenAI may check steps using text on screen."
        #expect(PanelCopy.recipients(link.state) == message)
        #expect(session.discloseChecker(.openai, providers: [model]))
        session.recordConnectedProviders([model])
        session.checkerCompany = .openai
        #expect(PanelCopy.recipients(link.state) == message)
        #expect(session.setSharing(.text, company: "OpenAI", enabled: false))
        #expect(PanelCopy.recipients(link.state) == "A task may go to Google.")
        #expect(session.setSharing(.text, company: "OpenAI", enabled: true))
        #expect(session.preferences.update { $0.localOnly = true })
        #expect(PanelCopy.recipients(link.state) == "Tasks stay on this Mac.")
    }

    @Test func extraRecipientsPreserveUnknownSlotsAndDoNotGrantSharing() {
        let saved = SavedRecipients(main: .company("Google"), backup: .unknown)
        let line = saved.line(planners: ["Google", "Anthropic"], checker: "OpenAI")
        #expect(!line.mayGrant && line.warning == RecipientLine.unknownWarning)
        #expect(line.text?.contains("Google or Anthropic") == true)
        #expect(line.text?.contains("OpenAI may check steps") == true)
        let local = SavedRecipients(main: .onThisMac)
        #expect(local.line(planners: [], checker: "OpenAI").text == "OpenAI may check steps using text on screen.")
        #expect(saved.line(planners: ["Google"], checker: "Google") == saved.line)
        #expect(!SavedRecipients().line(planners: ["Google"], checker: nil).mayGrant)
        let unknown = SavedRecipients(main: .unknown, backup: .onThisMac)
        let paired = unknown.line(planners: ["Google"], checker: "Google")
        #expect(!paired.mayGrant && paired.text?.contains("Google") == true)
    }

    @Test func aSavedChainNamesTheCompanyWhenNoPreferredModelIsSet() {
        let specs = PanelSessionFacts.savedSpecs(preferred: nil, fallback: nil,
                                                 providerChain: " anthropic:claude , openai:gpt")
        #expect(specs == ["anthropic:claude", "openai:gpt"])
        let saved = PanelSessionFacts.recipients(specs: specs, localOnly: false)
        #expect(saved.main == .company("Anthropic"))
        #expect(saved.backup == .company("OpenAI"))
        #expect(saved.line.text == "A task may go to Anthropic or OpenAI.")
        #expect(PanelSessionFacts.place(providerSpec: "vllm:local") == .onThisMac)
        let mixed = PanelSessionFacts.recipients(
            specs: ["ollama:llama", "openai:gpt", "custom:model"], localOnly: false)
        #expect(mixed.line.text == "A task may stay on this Mac, or go to OpenAI. Canopy can't tell every company.")
        #expect(PanelSessionFacts.savedRoute(preferred: "openai:gpt", providerChain: "anthropic:claude") == "openai:gpt")
    }

    @Test func aClosedWatchReturnsTheComposerAndATaskModeClearsThePicker() {
        let open = PanelModeChoice(returnMode: .drive, watching: false, active: .drive, watchOpen: true)
        #expect(open.selection == .watch)
        #expect(!PanelPresentation(state: PanelState(), mode: open.selection).showsComposer)
        let closed = PanelModeChoice(returnMode: .drive, watching: false, active: .drive, watchOpen: false)
        #expect(closed.selection == .act)
        #expect(PanelPresentation(state: PanelState(), mode: closed.selection).showsComposer)
        #expect(closed.executionMode(for: .act) == .drive)
    }

    @Test @MainActor func aClosedPanelCannotKeepAClickToTalkTake() throws {
        let talk = PanelTalk()
        let voice = VoiceSession()
        talk.cancel(voice)
        #expect(!talk.listening)
        #expect(!talk.acceptsTake)
        #expect(!talk.begin(voice) { _ in })
        talk.attach()
        #expect(talk.acceptsTake)
        talk.finish(voice)
        #expect(!voice.isActive)
        let panel = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/Canopy/Panel/ConnectedPanel.swift"), encoding: .utf8)
        #expect(panel.contains("voice.beginClick"))
        #expect(panel.contains("Button(\"Use transcript\")"))
        #expect(panel.contains("Button(\"Discard transcript\")"))
        let app = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/Canopy/CanopyApp.swift"), encoding: .utf8)
        #expect(app.contains("setMicrophoneEnabled"))
        #expect(app.contains("setScreenCaptureEnabled"))
        let speech = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/CanopySpeech/VoiceControls.swift"), encoding: .utf8)
        #expect(speech.contains("func beginClick") && speech.contains("stillHeld: nil"))
        #expect(panel.contains(".onDisappear { talk.cancel(session.reviewedVoice) }"))
        #expect(panel.contains("talk.attach()"))
        let steps = panel.range(of: "ScrollView")
        let prompt = panel.range(of: "You paused at least five minutes ago")
        #expect(steps != nil && prompt != nil && steps!.lowerBound < prompt!.lowerBound)
        #expect(panel.contains(".frame(maxHeight: 140)"))
        #expect(panel.contains("if session.lessonPaused"))
        #expect(panel.contains("session.toggleLessonPause()"))
        #expect(panel.contains("Button(\"Pause\")"))
        #expect(panel.contains("Button(\"You do it\")"))
        let hud = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/Canopy/CanopyHUD.swift"), encoding: .utf8)
        #expect(hud.contains("Button(\"Review voice suggestion\")"))
        #expect(hud.contains("liveSession.revealVoiceDraft()"))
        #expect(hud.contains("Check the suggested command before submitting."))
        #expect(hud.contains("Button(\"Discard\", action: liveSession.discardVoiceDraft)"))
    }

    @Test func clickToTalkStaysOffWhileHoldToTalkIsOn() {
        #expect(PanelVoiceClick.offers(holdToTalk: false, canRecord: true, running: false, listening: false))
        #expect(!PanelVoiceClick.offers(holdToTalk: true, canRecord: true, running: false, listening: false))
        #expect(PanelVoiceClick.offers(holdToTalk: false, canRecord: false, running: false, listening: true))
        #expect(!PanelVoiceClick.offers(holdToTalk: false, canRecord: true, running: true, listening: false))
    }

    @Test func everyExecutionModeStaysReachableBesideTheCurrentLabel() {
        #expect(PanelExecutionChoices.modes == [.dryRun, .guide, .background, .drive])
        #expect(PanelExecutionChoices.title(.dryRun) == "Preview")
        #expect(PanelExecutionChoices.title(.background) == "Background")
        #expect(PanelExecutionChoices.title(.drive) == "Drive")
    }

    @Test func theShownModelIsTheActiveRouteNotTheSavedCompany() {
        let saved = PanelSessionFacts.recipients(main: "openai:gpt", backup: nil, localOnly: false)
        let shown = PanelSessionFacts.model(connectedProviders: ["anthropic"], active: "anthropic:claude",
                                             connectedRoute: "openai:gpt", localOnly: false)
        #expect(saved.main == .company("OpenAI"))
        #expect(shown?.company == "Anthropic")
    }

    @Test func notesLineNamesTheAppForTheWholeTask() {
        #expect(PanelNotesLine.sentence(nil) == nil)
        #expect(PanelNotesLine.sentence("  ") == nil)
        #expect(PanelNotesLine.sentence("Editor") == "Using your notes for Editor")
        #expect(PanelNotesLine.notice(nil) == nil)
        #expect(PanelNotesLine.notice("  ") == nil)
        #expect(PanelNotesLine.notice("Your notes were not used for this task.")
                == "Your notes were not used for this task.")
    }

    @Test func savedCompaniesComeFromTheSpec() {
        #expect(PanelSessionFacts.place(providerSpec: nil) == .none)
        #expect(PanelSessionFacts.place(providerSpec: "openai:gpt") == .company("OpenAI"))
        #expect(PanelSessionFacts.place(providerSpec: "anthropic:claude") == .company("Anthropic"))
        #expect(PanelSessionFacts.place(providerSpec: "ollama:llama") == .onThisMac)
        #expect(PanelSessionFacts.place(providerSpec: "not a spec") == .unknown)
        #expect(PanelSessionFacts.place(providerSpec: "custom:model") == .unknown)
    }

    @Test func localOnlyKeepsKnownCompaniesOnThisMac() {
        let saved = PanelSessionFacts.recipients(main: "openai:gpt", backup: "ollama:llama", localOnly: true)
        #expect(saved.main == .onThisMac)
        #expect(saved.backup == .onThisMac)
        let unknown = PanelSessionFacts.recipients(main: "custom:model", backup: "anthropic:claude", localOnly: true)
        #expect(unknown.main == .unknown)
        #expect(unknown.backup == .onThisMac)
    }

    @Test func anEmptyProviderListIsDirectCommands() {
        let missing = PanelSessionFacts.model(connectedProviders: [], active: nil, connectedRoute: "openai:gpt", localOnly: false)
        #expect(missing == nil)
        let route = PanelSessionFacts.model(connectedProviders: ["openai"], active: nil, connectedRoute: "openai:gpt", localOnly: false)
        #expect(route?.company == "OpenAI")
        let active = PanelSessionFacts.model(connectedProviders: ["anthropic"], active: "anthropic:claude",
                                              connectedRoute: "openai:gpt", localOnly: false)
        #expect(active?.company == "Anthropic")
        #expect(active?.name == "claude")
    }

    @Test func aRunningSessionStaysRunningUntilTheTaskSaysOtherwise() {
        let idle = TaskView()
        let working = PanelSessionFacts.task(idle, sessionRunning: true)
        #expect(working.isRunning)
        let ended = TaskView(state: .ended(.stopped))
        #expect(PanelSessionFacts.task(ended, sessionRunning: false).end == .stopped)
    }
}
