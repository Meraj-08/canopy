import CanopySpeech
import SwiftUI

/// Live requests use the menu's opt-in path. The composer's mic only makes drafts.
struct PipLiveVoiceControl: View {
    @Environment(\.pipTextZoom) private var zoom
    @ObservedObject private var session: LiveSessionController
    @ObservedObject private var choice: VoiceChoice
    // These publish independently of the session and both affect voiceStartIssue.
    @ObservedObject private var reviewed: VoiceSession
    @ObservedObject private var draft: GoalDraft
    private let openSettings: () -> Void

    init(session: LiveSessionController, openSettings: @escaping () -> Void) {
        self.session = session
        choice = session.voiceChoice
        reviewed = session.reviewedVoice
        draft = session.draft
        self.openSettings = openSettings
    }

    var issue: VoiceStartIssue? {
        guard !session.micEnabled else { return nil }
        if let issue = session.voiceStartIssue { return issue }
        if choice.selection.provider == .apple { return .reviewOnly }
        if choice.liveRoute() == nil { return .whisper }
        return nil
    }

    var label: String {
        guard session.micEnabled else { return LiveVoiceCopy.start }
        return session.confirmedVoice == nil ? "Cancel voice startup" : "End live voice"
    }

    var detail: String {
        if let issue { return issue.message }
        if session.micEnabled {
            let scope = session.isRunning || session.screenCaptureEnabled ? " Ending voice stops the whole session." : ""
            if session.voiceHandoff != nil { return "Reconnecting microphone…" }
            if session.hudControlsOnly { return "Mic on · " + HUDPresentation.controlsOnlyInstructions }
            guard session.confirmedVoice != nil else { return "Starting live voice… Microphone off." + scope }
            return "Listening. " + LiveVoiceCopy.requests + scope
        }
        return "Live voice sends “Canopy…” requests directly. Dictation makes a draft."
    }

    // Capture the direction at render time. A repeated End must never start the mic.
    var microphoneAction: () -> Void {
        let enable = !session.micEnabled
        let generation = session.mediaGeneration
        return {
            guard generation == session.mediaGeneration else { return }
            session.setMicrophoneEnabled(enable)
        }
    }

    func recover(_ page: SettingsScreen.Page) {
        if page == .voice {
            session.requestVoiceSettings()
        } else {
            session.voiceStartFailure = nil
            session.requestedSettingsPage = page
        }
        openSettings()
    }

    var body: some View {
        let blocker = issue
        let hint = detail
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                if blocker != .whisper && blocker != .reviewOnly && blocker != .helper {
                    Button(action: microphoneAction) {
                        Label(label, systemImage: session.micEnabled ? "stop.circle" : "waveform")
                    }
                    .disabled(blocker != nil && blocker?.settings == nil && blocker != .target)
                    .accessibilityHint(hint)
                }
                if let page = blocker?.settings {
                    Button(page == .voice ? LiveVoiceCopy.setup : "Open \(page.rawValue) settings…") {
                        recover(page)
                    }
                    .buttonStyle(.link)
                }
            }
            .controlSize(.small)
            Text(hint)
                .font(zoom.font(.caption, size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
