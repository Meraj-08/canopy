import CanopySpeech
import CanopyBrainClient
import SwiftUI

struct WhisperSetupLabel {
    let action: String
    let accessibility: String

    init(model: WhisperModel, size: String, download: Bool) {
        action = download ? "Download and use" : "Verify and use"
        accessibility = action + " " + model.title + " (" + size + ")"
    }
}

extension SettingsScreen {
    @ViewBuilder var general: some View {
        CardSection("Setup status") {
            SettingRow("Intelligence", detail: content.active.map { $0.name + " · " + content.status($0) } ?? "No model selected") {
                Button("Manage") { page = .model }.accessibilityLabel("Manage intelligence")
            }
            RowDivider()
            SettingRow("Screen and controls", detail: accessSummary) {
                Button("Manage") { page = .privacy }.accessibilityLabel("Manage permissions")
            }
            RowDivider()
            SettingRow("Microphone", detail: content.permissions[.microphone] == .allowed
                       ? (content.listenOnOpen ? "Listening requested on open" : "Listening on open is off")
                       : "Access off. Typing is available.") {
                Button("Voice settings") { page = .voice }
            }
        }
        CardSection("Open Canopy") {
            ToggleRow("Open Canopy when I log in", detail: content.loginNote, isOn: $content.login)
            if content.loginRequiresApproval {
                RowDivider()
                SettingRow("Approve Canopy in System Settings") {
                    Button("Open Login Items") { send(.openLoginItems) }
                }
            }
            RowDivider()
            SettingRow("Shortcut to open Canopy", detail: content.shortcutNote) {
                Picker("Shortcut to open Canopy", selection: $content.shortcut) {
                    if content.shortcut == nil { Text("Not set").tag(String?.none) }
                    ForEach(content.shortcuts, id: \.self) { Text($0).tag(Optional($0)) }
                }.labelsHidden().fixedSize()
            }
            RowDivider()
            ToggleRow("Show Canopy on screen", isOn: $content.showPip)
        }
        CardSection {
            SettingRow("Show the introduction again") { Button("Show introduction") { send(.introduction) } }
            RowDivider()
            ToggleRow("Install updates automatically",
                      detail: content.canInstallUpdates
                        ? "Check GitHub daily when active. Download and verify stable releases when you quit."
                        : "Requires a writable, Developer ID signed installation of Canopy.",
                      isOn: $content.automaticUpdates)
                .disabled(!content.canInstallUpdates || (content.localOnly && !content.automaticUpdates))
            RowDivider()
            if let notice = content.installNotice {
                SettingRow("Update incomplete", detail: notice) {
                    Button("Dismiss") { send(.dismissInstallNotice) }
                }
                RowDivider()
            }
            SettingRow("Updates", detail: content.updateNote) {
                if content.checkingUpdate { BusyRing() }
                if content.updateReady { Button("Open download page") { send(.openRelease) } }
                else { Button("Check for updates") { send(.checkUpdates) }.disabled(content.checkingUpdate) }
            }.disabled(content.localOnly)
            RowDivider()
            SettingRow("Help", detail: "How Canopy works, and how to stop it") { Button("Open help") { send(.openHelp) } }
            RowDivider()
            SettingRow("About Canopy", detail: content.version) {
                Button("View licences") { send(.licences) }
                Button("View source") { send(.source) }
            }
        }
    }

    private var accessSummary: String {
        guard content.permissions[.accessibility] == .allowed else {
            return content.permissions[.accessibility] == .limited ? "Only selected apps are allowed." : "Review Accessibility."
        }
        if content.needsInputMonitoring { return "Review Input Monitoring for pointer tasks." }
        return content.permissions[.screenRecording] == .allowed
            ? "Screen Recording and Accessibility allowed." : "Accessibility allowed. Screen Recording off."
    }

    @ViewBuilder var accessControls: some View {
        CardSection("macOS permissions") {
            permission(.screenRecording, "See the window you choose for a task.")
            RowDivider()
            permission(.accessibility, "Find controls, click and type at your request.")
            RowDivider()
            permission(.microphone, "Optional. Typing is available without access.")
            if content.pointer {
                RowDivider()
                permission(.inputMonitoring, "Detect when you take over during pointer tasks.")
            }
            if let detail = content.speechAccess {
                RowDivider()
                SettingRow("Speech Recognition", detail: detail) {
                    Button("Manage…") { send(.openSpeechPermission) }.accessibilityLabel("Manage Speech Recognition")
                }
            }
            RowDivider()
            SettingRow("Check current access", detail: "Granting macOS access does not enable provider sharing.") {
                Button("Recheck") { send(.recheckAccess) }
            }
        }
    }

    var historyNote: String {
        content.saveHistory ? "Private tasks are never saved."
            : "Tasks are forgotten when Canopy closes. Watch and notes about apps need this on."
    }

    @ViewBuilder func permission(_ item: CanopyPermission, _ reason: String) -> some View {
        switch content.permissions[item] ?? .missing {
        case .allowed:
            SettingRow(item.rawValue, detail: reason) {
                Tag("Allowed", tone: .success)
                if item == .screenRecording {
                    Button("Revoke…", role: .destructive) { send(.revokeScreenPermission) }
                        .buttonStyle(.canopyDanger)
                        .accessibilityLabel("Manage or revoke \(item.rawValue) in System Settings")
                } else {
                    manage(item)
                }
            }
        case .denied, .revoked:
            SettingRow(item.rawValue, detail: (content.permissions[item] == .revoked ? "Access lost. " : "Access denied. ") + item.allowStep) {
                manage(item)
            }
        case .waiting(let step):
            SettingRow(item.rawValue, detail: "Check access in System Settings. \(step)") {
                Button("Open System Settings") { send(.openPermission(item)) }.accessibilityLabel("Open System Settings for \(item.rawValue)")
            }
        case .reopen:
            SettingRow(item.rawValue, detail: "macOS needs Canopy to reopen before this takes effect.") {
                Button("Reopen Canopy") { send(.reopen) }
            }
        case .limited:
            SettingRow(item.rawValue, detail: "Canopy can only use the apps you picked.") {
                manage(item)
            }
        case .lost, .missing:
            let lost = "macOS needs you to allow Canopy again. Remove the old Canopy entry, then press Allow."
            SettingRow(item.rawValue, detail: content.permissions[item] == .lost ? lost : reason) {
                if content.permissions[item] == .lost { manage(item) }
                Button("Allow") { send(.allow(item)) }.accessibilityLabel("Allow \(item.rawValue)")
            }
        }
    }

    private func manage(_ item: CanopyPermission) -> some View {
        Button("Manage…") { send(.openPermission(item)) }
            .accessibilityLabel("Manage " + item.rawValue + " in System Settings")
    }

    @ViewBuilder var safety: some View {
        MessageCard("Sensitive actions", message: "Review sends, purchases and deletions before confirming. Type passwords yourself.",
                    symbol: "lock.shield")
        CardSection("Pointer and keyboard") {
            ToggleRow("Let Canopy use my pointer and keyboard",
                      detail: "When off, Canopy works only inside the app you chose, and some tasks won’t be possible.",
                      isOn: $content.pointer)
            RowDivider()
            SettingRow("Action pace", detail: content.speed.summary) {
                SegmentPicker("Action pace", selection: $content.speed,
                              options: SettingsContent.Speed.allCases.map { .init($0, $0.rawValue) })
                    .frame(width: 240)
            }
            RowDivider()
            ToggleRow("Show Canopy’s cursor",
                      detail: "Shows a click-through cursor and action badge while Canopy acts. Hidden while guiding and when you stop or take over.",
                      isOn: $content.showAgentCursor)
            RowDivider()
            SettingRow("Taking over", detail: SettingsContent.takeoverText + " Sensitivity changes apply to the next connection.") {
                Picker("Taking over", selection: $content.steady) {
                    Text("Normal: a big pointer move takes over").tag(false)
                    Text("Steady hand: ignore small pointer shakes").tag(true)
                }.labelsHidden().frame(maxWidth: 330)
            }
        }
        CardSection {
            SettingRow("Emergency stop", detail: content.escapeMonitorActive
                       ? "Press Esc twice to end work and listening. Keyboard monitor active."
                       : "Global Esc twice is unconfirmed. Use Stop and switch off the mic.", symbol: "stop.circle") {
                Keycap("Esc")
                Keycap("Esc")
            }
        }
    }

    @ViewBuilder var voice: some View {
        MessageCard("Live microphone", message: "Choose a live model and allow microphone access to speak. Stop ends a task. Switch off the mic to end listening.", symbol: "mic")
        CardSection {
            ToggleRow("Listen when I open Canopy", detail: "Start listening on a deliberate open when a supported window and verified live model are ready. Apple Speech creates drafts for review.", isOn: $content.listenOnOpen)
        }
        if content.canDownloadWhisper { whisperSetup }
        if let note = content.voiceNote { MessageCard(message: note, symbol: "info.circle") }
        CardSection("Microphone") {
            if !content.microphones.isEmpty {
                SettingRow("Input device") {
                    Picker("Input device", selection: $content.microphone) {
                        Text("System default").tag(String?.none)
                        ForEach(content.microphones) { option in
                            Text(option.name).tag(Optional(option.id))
                        }
                    }.labelsHidden().frame(maxWidth: 245)
                }
                RowDivider()
            }
            if let note = content.microphoneNote {
                SettingRow(note) { EmptyView() }
                RowDivider()
            }
            permission(.microphone, "For live listening and reviewed voice typing")
        }
        if content.needsVoicePlanner {
            MessageCard("Choose a model for answers", message: "Whisper turns speech into text. Canopy needs a separate model for answers and planned tasks.", symbol: "cpu") {
                Button("Intelligence settings") { page = .model }
            }
        }
        if content.permissions[.accessibility] != .allowed || content.needsInputMonitoring {
            MessageCard("Using other apps", message: "Check Accessibility for the app you want to use. Act with pointer control also needs Input Monitoring.", symbol: "macwindow") {
                Button("Permissions") { page = .privacy }
            }
        }
        CardSection("Review before sending", footer: "Use the panel mic or enable hold to talk to dictate a draft. Check the text and send it yourself. Apple Speech works only for drafts. Choosing Off or Apple also turns off live voice.") {
            SettingRow("Voice typing") {
                Picker("Voice typing", selection: $content.speech) {
                    Text("Off").tag(SettingsContent.Speech.off)
                    Text("Apple (on this Mac)").tag(SettingsContent.Speech.apple)
                        .disabled(!content.appleAvailable || content.language == .hinglish)
                    Text("Whisper (on this Mac)").tag(SettingsContent.Speech.whisper).disabled(!content.whisperInstalled)
                }.labelsHidden().fixedSize()
            }
            RowDivider()
            SettingRow("Language", detail: content.language == .hinglish ? "Hinglish uses Whisper." : nil) {
                Picker("Language", selection: $content.language) {
                    ForEach(SettingsContent.Language.allCases, id: \.self) {
                        Text($0.rawValue).tag($0).disabled($0 == .hinglish && content.speech == .apple)
                    }
                }.labelsHidden().fixedSize()
            }
            RowDivider()
            ToggleRow("Hold the shortcut to talk", isOn: $content.holdToTalk).disabled(content.speech == .off)
        }
    }

    private var whisperSetup: some View {
        CardSection("Speech recognition", footer: "Whisper runs on this Mac. Setup never starts listening.") {
            if content.whisperBusy {
                SettingRow("Preparing Whisper") {
                    Button("Cancel") { send(.cancelWhisper) }.accessibilityLabel("Cancel Whisper")
                }
            } else {
                Text("Start with Whisper Base. Canopy verifies and tests each model on this Mac before switching. Downloads come from Hugging Face.")
                    .font(.callout).foregroundStyle(.secondary)
                if content.canImportWhisperBase {
                    SettingRow("Already have ggml-base.bin?", detail: "Canopy copies the file and leaves the original in place.") {
                        Button("Import Whisper Base…") { send(.importWhisperBase) }
                    }
                    RowDivider()
                }
                ForEach(WhisperModel.allCases) { model in
                    let size = model == .base ? content.whisperSize :
                        ByteCountFormatter.string(fromByteCount: model.byteCount, countStyle: .file)
                    SettingRow(model.title, detail: size) {
                        if content.activeWhisper == model {
                            Text("In use")
                        } else if case let .prepareWhisper(selected, download)? = content.setupRequest(for: model) {
                            let label = WhisperSetupLabel(model: selected, size: size, download: download)
                            Button(label.action) {
                                send(.prepareWhisper(selected, download: download))
                            }.accessibilityLabel(label.accessibility)
                        } else {
                            Text("Check speech launch settings")
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder var privacy: some View {
        CardSection {
            ToggleRow("Keep everything on this Mac", detail: "Only models on this Mac can be used.",
                      isOn: Binding(get: { content.localOnly }, set: { on in
                          // Going online again with saved online models names every company first.
                          if !on, let shown = content.online, shown.companies != nil { onlineDecision = shown }
                          else { send(.localOnly(on)) }
                      }))
        }
        CardSection {
            ToggleRow("Local planning in Act",
                      detail: "For front-window tasks, Canopy keeps a connection to your model on this Mac. It uses task details, controls and permitted text or pictures. Any backup must be local. Approvals and Stop still apply.",
                      isOn: $content.localPlanner)
                .disabled(!content.localPlanner && !content.localPlannerOffered)
        }
        if !content.recipients.isEmpty || content.backupRecipientUnknown {
            ForEach(content.recipients, id: \.self) { company in
                if content.plannerRecipients.contains(company) {
                    OnlineSharing(company: company, text: sharing(company, \.shareText),
                                  pictures: sharing(company, \.sharePictures), nextTask: content.taskRunning,
                                  switches: content.sharingSwitches && SharingCompany(name: company) != nil)
                    if company == SharingCompany.openai.name, content.liveViewOffered {
                        CardSection {
                            ToggleRow("Live view", detail: LiveViewWords.detail, isOn: $content.liveView)
                        }
                    }
                } else {
                    CardSection("Step checks by \(company)") {
                        ToggleRow("Send names and text on screen to \(company)",
                                  detail: "Only for checking steps with window sharing on.",
                                  isOn: sharing(company, \.shareText))
                    }
                }
            }
            if content.backupRecipientUnknown {
                MessageCard("Backup model", message: "Canopy can’t tell which company your backup model uses.", tone: .caution,
                            symbol: "questionmark.circle") {
                    Button("Remove backup") { send(.alternative(nil)) }
                }
            }
        } else {
            MessageCard("On this Mac", message: "No online model is receiving your tasks.", tone: .success, symbol: "desktopcomputer")
        }
        ForEach(content.savedOnly + content.recipients, id: \.self) { company in
            let saved = content.savedOnly.contains(company)
            let pictures = content.sharePictures.contains(company) && !content.plannerRecipients.contains(company)
            if saved || pictures || content.shareNotes.contains(company) {
                CardSection("Saved choices for \(company)") {
                    if saved && content.shareText.contains(company) {
                        ToggleRow("Names and text on screen", isOn: sharing(company, \.shareText))
                    }
                    if pictures {
                        ToggleRow("Window pictures", isOn: sharing(company, \.sharePictures))
                    }
                    if content.shareNotes.contains(company) {
                        ToggleRow("App notes", isOn: sharing(company, \.shareNotes))
                    }
                }
            }
        }
    }

    @ViewBuilder var memory: some View {
        CardSection("App learning") {
            ToggleRow("Learn scrolling and window placement",
                      detail: "Only for local Act tasks in this conversation. Verified action names expire after 30 minutes. Turning this off clears them.",
                      isOn: $content.learnAppHints)
            RowDivider()
            SettingRow("Keep hints in memory on this Mac") {
                Button("Forget hints") { send(.forgetAppHints) }.disabled(!content.hasAppHints)
            }
        }.disabled(!content.canChangeAppHints)
        CardSection("Notes about apps") {
            ForEach(content.notes, id: \.self) { name in
                SettingRow(name) { Button("Edit note") { send(.editNote(name)) }.accessibilityLabel("Edit note for \(name)") }
                RowDivider()
            }
            SettingRow("Review notes and optional window preferences before using them.") { Button("Add note") { send(.addNote) } }
        }
        CardSection("Delete my history, notes and keys") {
            ViewThatFits(in: .horizontal) {
                HStack { removalButtons }
                VStack(alignment: .leading) { removalButtons }
            }.padding(12)
        }
    }

    @ViewBuilder private var removalButtons: some View {
        ForEach([Removal.history, .notes, .keys], id: \.title) { item in
            Button("Delete \(item.title)…", role: .destructive) { deletion = item }.buttonStyle(.canopyDanger)
        }
    }

    private func sharing(_ company: String, _ key: WritableKeyPath<SettingsContent, Set<String>>) -> Binding<Bool> {
        Binding(get: { content[keyPath: key].contains(company) }, set: { enabled in
            guard content.recipients.contains(company) || (!enabled && content.savedOnly.contains(company)) else { return }
            if enabled { content[keyPath: key].insert(company) } else { content[keyPath: key].remove(company) }
        })
    }

    @ViewBuilder var history: some View {
        CardSection("Tasks on this Mac") {
            ToggleRow("Save my tasks in history", detail: historyNote, isOn: $content.saveHistory)
            RowDivider()
            SettingRow("Task history", detail: "Review what Canopy did and which steps it checked.", symbol: "clock.arrow.circlepath") {
                Button("Open history") { send(.history) }.buttonStyle(.canopyPrimary)
            }
        }
        CardSection {
            SettingRow("Delete saved tasks", detail: "Keeps your notes and API keys.") {
                Button("Clear history…", role: .destructive) { deletion = .history }.buttonStyle(.canopyDanger)
            }
        }
    }

    @ViewBuilder var advanced: some View {
        if ClaudeExternalAgentController.available {
            CardSection("For developers and problem solving") {
                ToggleRow("Let other AI tools use Canopy", isOn: $content.externalTools)
                if content.externalTools {
                    RowDivider()
                    SettingRow("Claude Code and MCP", detail: "Pair a local tool, then check its access.") {
                        Button("Show setup steps") { send(.configureTools) }
                    }
                }
            }
        }
        CardSection("Paired agent observation",
                    footer: "Off by default. Only one paired agent can read your current task’s steps and results at a time. It can read a window only after you share that window from the command panel. Everything it reads is saved in History.") {
            if let block = content.pairedObservationBlock {
                SettingRow("Observation paused", detail: block, symbol: "pause.circle") { EmptyView() }
                if !content.pairedAgents.isEmpty { RowDivider() }
            }
            if content.pairedAgents.isEmpty {
                SettingRow("No paired agent waiting",
                           detail: "When a paired agent asks to observe, it appears here so you can allow or stop it.") { EmptyView() }
            } else {
                ForEach(content.pairedAgents) { agent in
                    if agent.id != content.pairedAgents.first?.id { RowDivider() }
                    pairedAgentRow(agent)
                }
            }
        }
        CardSection("Diagnostics") {
            SettingRow("Copy a problem report", detail: "Review it first. No tasks, content, keys or paths.") {
                Button("Preview report") { send(.previewReport) }
            }
            RowDivider()
            SettingRow("Activity details", detail: content.hasActivity ? "Steps, timing, model and cost on this Mac." : "Nothing recorded yet.") {
                Button("View activity") { send(.activity) }
            }
            RowDivider()
            SettingRow("Restart Canopy’s helper", detail: "Available when Canopy is idle.") {
                Button("Restart helper") { send(.restart) }.disabled(!content.canRestartHelper)
            }
        }
    }

    private func pairedAgentRow(_ agent: SettingsContent.PairedAgentRow) -> some View {
        let other = content.pairedAgents.first { $0.allowed && $0.id != agent.id }
        let detail = agent.allowed
            ? "Can read steps and results for this agent’s current task."
            : other.map { "Revoke \($0.label) first to allow this agent." }
                ?? "Off. Turn on to let this agent read its current task."
        return SettingRow("Let \(agent.label) see the current task", detail: detail) {
            if agent.allowed {
                Button("Revoke", role: .destructive) { send(.revokeObservation(agent.id)) }
                    .buttonStyle(.canopyDanger)
                    .accessibilityLabel("Revoke observation for \(agent.label)")
            }
            Toggle("Let \(agent.label) see the current task", isOn: Binding(
                get: { agent.allowed },
                set: { send(.setObservation(agent.id, $0)) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .tint(.canopyAccentFill)
            .disabled(!agent.allowed && (other != nil || content.pairedObservationBlock != nil))
        }
    }
}

enum LiveViewWords {
    static let detail = "OpenAI’s live model watches the shared window to check steps, suggest actions in Act "
        + "and answer questions. This uses your OpenAI key and adds to the cost, within your spending limit."
}

struct OnlineSharing: View {
    let company: String
    @Binding var text: Bool
    @Binding var pictures: Bool
    var nextTask = false
    var switches = true

    static func defaultDisclosure(_ company: String) -> String {
        "When you run a task, your request and the names of the buttons and fields in the app go to \(company). "
            + "By default, Canopy leaves out file and note names, page text and screenshots."
    }

    static func disclosure(company: String, text: Bool, pictures: Bool) -> String {
        let basic = "\(company) receives your request and the names of buttons and fields"
        switch (text, pictures) {
        case (false, false):
            return defaultDisclosure(company)
        case (true, false):
            return "\(basic), plus names, file names and text on screen. Screenshots stay on this Mac."
        case (false, true):
            return "\(basic), plus screenshots of the window Canopy is using. These may show file names, note names and page text."
        case (true, true):
            return "\(basic), plus names, file names, text on screen and screenshots of the window Canopy is using."
        }
    }

    var body: some View {
        MessageCard("What \(company) receives",
                    message: Self.disclosure(company: company, text: text, pictures: pictures),
                    symbol: "hand.raised.fill")
        if switches {
            CardSection {
                ToggleRow("Send names and text on screen to \(company)", detail: "Includes file and note names.", isOn: $text)
                RowDivider()
                ToggleRow("Send pictures of the window to \(company)", detail: "Only the window Canopy is using.", isOn: $pictures)
            }
        }
        if nextTask { NextTaskNote() }
    }
}
