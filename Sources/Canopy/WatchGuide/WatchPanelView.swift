import CanopyCore
import SwiftUI

/// Renders every Watch state in SPEC 3.6 using the design kit.
/// Watch reads local window status only and never clicks, types, or opens files.
struct WatchPanelView: View {
    let state: WatchScreenState
    var showPip: Bool = true
    let send: (WatchAction) -> Void

    var body: some View {
        VStack(spacing: 6) {
            if showPip {
                Pip(state.pipExpression, width: 58)
            }
            WatchPanelCard(state: state, send: send)
        }
    }
}

/// The Watch card without the floating Pip above it, for embedding in the panel.
struct WatchPanelCard: View {
    var verbChoice: Binding<Bool>?
    var hintChoice: Binding<Bool>?

    init(state: WatchScreenState, verbCheck: Binding<Bool>? = nil, hints: Binding<Bool>? = nil,
         send: @escaping (WatchAction) -> Void) {
        self.state = state
        self.verbChoice = verbCheck
        self.hintChoice = hints
        self.send = send
    }

    let state: WatchScreenState
    let send: (WatchAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            RowDivider(inset: 0)
            content
                .padding(Theme.Space.l)
            RowDivider(inset: 0)
            footer
        }
        .frame(width: Theme.Size.panelWidth)
        .canopyPanelSurface(shadow: true)
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: Theme.Space.s) {
            headerStatus
            if let app = state.appName {
                Text(app)
                    .font(.canopyCallout)
                    .foregroundStyle(.canopyTextSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Theme.Space.s)
            if let trailing = headerTrailing {
                Text(trailing)
                    .font(.canopyCaption)
                    .foregroundStyle(.canopyTextTertiary)
                    .accessibilityAddTraits(isLive ? .updatesFrequently : [])
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var isLive: Bool {
        switch state.phase {
        case .checking, .watching: true
        default: false
        }
    }

    @ViewBuilder private var headerStatus: some View {
        switch state.phase {
        case .choosingWindow:
            Tag("Watch", tone: .accent, symbol: "eye.fill")
        case .checking(let kind, _, _):
            livePill("Checking \(kind.title)")
        case .watching(let progress):
            livePill("Watching \(progress.kind.title)")
        case .finished(let outcome):
            Tag("\(outcome.kind.title) finished", tone: .success)
        case .failed(let outcome):
            Tag("\(outcome.kind.title) failed", tone: .danger)
        case .lost:
            Tag("Stopped watching", tone: .caution)
        case .timedOut:
            Tag("Time limit reached", tone: .caution, symbol: "clock.badge.exclamationmark")
        case .nothingRunning:
            Tag("Nothing running", tone: .neutral, symbol: "eye.slash")
        }
    }

    private func livePill(_ title: String) -> some View {
        HStack(spacing: 5) {
            LiveDot(tone: .accent)
            Text(title).font(.canopyCaption).lineLimit(1)
        }
        .foregroundStyle(.canopyAccentText)
        .padding(.horizontal, 8)
        .frame(minHeight: 20)
        .background(.canopyAccentTint, in: .capsule)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    private var headerTrailing: String? {
        switch state.phase {
        case .choosingWindow(let window):
            window == nil ? "No window" : "Up to \(state.limit.title)"
        case .checking:
            "00:00 / \(WatchGuideFormatting.clock(state.limit.seconds))"
        case .watching(let progress):
            "\(WatchGuideFormatting.clock(progress.elapsedSeconds)) / \(WatchGuideFormatting.clock(progress.limitSeconds))"
        case .finished(let outcome), .failed(let outcome):
            outcome.elapsedSeconds.map { "Took \(WatchGuideFormatting.duration($0))" }
        case .lost:
            nil
        case .timedOut(_, _, let elapsed):
            "\(WatchGuideFormatting.clock(elapsed)) / \(WatchGuideFormatting.clock(state.limit.seconds))"
        case .nothingRunning:
            nil
        }
    }

    // MARK: - Body

    @ViewBuilder private var content: some View {
        switch (state.phase, state.localizedNotice) {
        case (.lost, let message?), (.timedOut, let message?):
            MessageCard(message: message, tone: .caution)
        case (.nothingRunning, let message?):
            MessageCard(message: message, tone: .neutral, symbol: "eye.slash")
        default:
            phaseContent
        }
    }

    @ViewBuilder private var phaseContent: some View {
        switch state.phase {
        case .choosingWindow(let window):
            choosingBody(window: window)
        case .checking(let kind, let window, let failureOnly):
            watchingBody(WatchProgress(
                kind: kind,
                window: window,
                statusText: "Checking for a running \(kind.noun)…",
                percent: nil,
                elapsedSeconds: 0,
                limitSeconds: state.limit.seconds,
                failureOnly: failureOnly
            ), isChecking: true)
        case .watching(let progress):
            watchingBody(progress, isChecking: false)
        case .finished(let outcome):
            outcomeCard(
                title: outcome.headline ?? outcome.kind.finishedHeadline,
                detail: outcome.detail,
                tone: .success,
                symbol: "checkmark.circle.fill"
            )
        case .failed(let outcome):
            outcomeCard(
                title: outcome.headline ?? outcome.kind.failedHeadline,
                detail: outcome.detail,
                tone: .danger,
                symbol: "exclamationmark.octagon.fill"
            )
        case .lost:
            MessageCard(
                "Pip lost track of this window, so it stopped watching.",
                message: "Bring the window back on screen if you want to watch it again.",
                tone: .caution
            )
        case .timedOut:
            MessageCard(
                "Watch ended after \(state.limit.title).",
                message: "Check the window or start Watch again.",
                tone: .caution,
                symbol: "clock.badge.exclamationmark"
            )
        case .nothingRunning(let kind, _):
            MessageCard(
                "No \(kind.noun) is running in this window. Start it first, then ask again.",
                message: "Pip can watch only once the \(kind.noun) has started.",
                tone: .neutral,
                symbol: "eye.slash"
            )
        }
    }

    @ViewBuilder
    private func choosingBody(window: WatchWindowCandidate?) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            if let window {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Watch this \(state.selectedKind.noun) in \(window.appName)?")
                        .font(.canopyHeadline)
                        .foregroundStyle(.canopyText)
                        .accessibilityAddTraits(.isHeader)
                    if let title = window.windowTitle, !title.isEmpty {
                        Text(title)
                            .font(.canopyCallout)
                            .foregroundStyle(.canopyTextSecondary)
                            .lineLimit(1)
                    }
                }
            } else {
                MessageCard(
                    "Choose a window to watch",
                    message: "Click the app window you want Pip to watch, then check again.",
                    tone: .neutral,
                    symbol: "macwindow"
                )
            }

            SegmentPicker(
                "Watch kind",
                selection: Binding(
                    get: { state.selectedKind },
                    set: { send(.selectKind($0)) }
                ),
                options: WatchKind.allCases.map { SegmentPicker.Option($0, $0.title) }
            )
            .frame(maxWidth: .infinity, alignment: .leading)

            if window != nil {
                Picker("Time limit", selection: Binding(
                    get: { state.limit },
                    set: { send(.selectLimit($0)) }
                )) {
                    ForEach(WatchLimit.allCases, id: \.self) { limit in
                        Text(limit.title).tag(limit)
                    }
                }
                .pickerStyle(.menu)
            }

            CardSection {
                ToggleRow(
                    "Tell me only if it fails",
                    isOn: Binding(
                        get: { state.failureOnly },
                        set: { send(.setFailureOnly($0)) }
                    )
                )
                if let verbChoice, let hintChoice {
                    ToggleRow(WatchWords.closerLook, isOn: verbChoice)
                        .help(WatchWords.closerHelp)
                    ToggleRow(WatchWords.nextStep, isOn: hintChoice)
                }
            }

            Text("Pip reads the status text in this window, on this Mac, for up to \(state.limit.title). You can use other apps. Locking or sleeping stops Watch. \(WatchWords.keepOpen)")
                .font(.canopyCallout)
                .foregroundStyle(.canopyTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func watchingBody(_ progress: WatchProgress, isChecking: Bool) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: Theme.Space.s) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(progress.window.windowTitle ?? "Watching the \(progress.kind.noun) in \(progress.window.appName)")
                            .font(.canopyHeadline)
                            .foregroundStyle(.canopyText)
                            .lineLimit(1)
                        Text(WatchWords.localReading)
                            .font(.canopyCallout)
                            .foregroundStyle(.canopyTextSecondary)
                    }
                    Spacer(minLength: Theme.Space.s)
                    if let percent = progress.percent {
                        Tag("\(percent)%", tone: .neutral)
                    }
                }

                if let percent = progress.percent {
                    progressBar(percent: percent)
                }

                HStack(spacing: 6) {
                    if isChecking {
                        BusyRing(size: 13)
                    } else {
                        Image(systemName: "eye")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.canopyAccentText)
                            .accessibilityHidden(true)
                    }
                    Text(progress.statusText ?? "Watching the \(progress.kind.noun) in \(progress.window.appName)")
                        .font(.canopyCallout)
                        .foregroundStyle(.canopyText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.updatesFrequently)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .canopyCard()

            Text(state.notificationNote ?? "Watching the \(progress.kind.noun) in \(progress.window.appName) · \(WatchGuideFormatting.clock(progress.elapsedSeconds)) of \(WatchGuideFormatting.clock(progress.limitSeconds)). \(WatchWords.keepOpen)")
                .font(.canopyCaption)
                .foregroundStyle(.canopyTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func progressBar(percent: Int) -> some View {
        let fraction = CGFloat(min(100, max(0, percent))) / 100
        return GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.canopyWell)
                if fraction > 0 {
                    Capsule().fill(.canopyAccent)
                        .frame(width: max(6, geometry.size.width * fraction))
                }
            }
        }
        .frame(height: 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Progress")
        .accessibilityValue("\(percent) percent")
        .accessibilityAddTraits(.updatesFrequently)
    }

    private func outcomeCard(title: String, detail: String?, tone: Tone, symbol: String) -> some View {
        MessageCard(
            title,
            message: detail ?? "Pip reports only what the window shows.",
            tone: tone,
            symbol: symbol
        )
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: Theme.Space.s) {
            switch state.phase {
            case .choosingWindow(let window):
                Button("Cancel") { send(.dismiss) }
                    .buttonStyle(.canopyQuiet)
                    .controlSize(.small)
                Spacer()
                if window == nil {
                    Button("Check window") { send(.refreshWindow) }
                        .buttonStyle(.canopySecondary)
                        .controlSize(.small)
                }
                Button("Start watching") { send(.startWatching) }
                    .buttonStyle(.canopyPrimary)
                    .controlSize(.small)
                    .disabled(window == nil)

            case .checking(_, _, let failureOnly):
                watchingFooter(failureOnly: failureOnly)

            case .watching(let progress):
                watchingFooter(failureOnly: progress.failureOnly)

            case .finished:
                Button("Dismiss") { send(.dismiss) }
                    .buttonStyle(.canopyQuiet)
                    .controlSize(.small)
                Spacer()
                Button("Watch again") { send(.watchAgain) }
                    .buttonStyle(.canopySecondary)
                    .controlSize(.small)

            case .failed, .lost, .nothingRunning:
                Button("Dismiss") { send(.dismiss) }
                    .buttonStyle(.canopyQuiet)
                    .controlSize(.small)
                Spacer()
                Button("Watch again") { send(.watchAgain) }
                    .buttonStyle(.canopySecondary)
                    .controlSize(.small)

            case .timedOut:
                Button("Dismiss") { send(.dismiss) }
                    .buttonStyle(.canopyQuiet)
                    .controlSize(.small)
                Spacer()
                Button("Watch again") { send(.watchAgain) }
                    .buttonStyle(.canopyPrimary)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.canopyWell)
    }

    @ViewBuilder
    private func watchingFooter(failureOnly: Bool) -> some View {
        Text(failureOnly ? "Notify only if it fails" : "Notify on finish or failure")
            .font(.canopyCaption)
            .foregroundStyle(.canopyTextTertiary)
        Spacer()
        Button("Stop watching") { send(.stopWatching) }
            .buttonStyle(.canopySecondary)
            .controlSize(.small)
    }
}
