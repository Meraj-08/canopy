import CanopyCore
import SwiftUI

/// The introduction: four short steps in one window. It draws what it is given
/// and reports what the user does.
struct OnboardingFlow: View {
    let screen: OnboardingScreen
    let send: (OnboardingAction) -> Void
    @KitState private var draft: OnboardingDraft
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(screen: OnboardingScreen, draft: OnboardingRequest? = nil,
         send: @escaping (OnboardingAction) -> Void) {
        self.screen = screen
        self.send = send
        _draft = .init(initialValue: OnboardingDraft(draft))
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar.zIndex(1)
            page
                .id(screen.step)
                .transition(.opacity)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            Rectangle().fill(.canopyHairline).frame(height: 1).accessibilityHidden(true)
            OnboardingFooter(screen: screen, draft: draft, send: send).zIndex(1)
        }
        .animation(Theme.Motion.panel(reduceMotion), value: screen.step)
        .frame(minWidth: Theme.Size.onboarding.width, minHeight: Theme.Size.onboarding.height)
        .background(.canopyCanvas)
        .sheet(item: Binding(get: { screen.models.askingChoice }, set: { if $0 == nil { send(.cancelUse) } })) { choice in
            OnboardingAgreement(choice: choice, send: send)
        }
    }

    private var topBar: some View {
        ZStack {
            StepDots(current: screen.step.rawValue, total: OnboardingStep.allCases.count, title: screen.step.title)
            HStack {
                Spacer()
                Text("Step \(screen.step.rawValue) of \(OnboardingStep.allCases.count)")
                    .font(.canopyCallout).foregroundStyle(.canopyTextTertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, Theme.Space.xxl)
        .frame(height: 44)
    }

    @ViewBuilder private var page: some View {
        switch screen.step {
        case .welcome: OnboardingWelcome(send: send)
        case .model: OnboardingModelPage(models: screen.models, send: send)
        case .permissions: OnboardingPermissionPage(permissions: screen.permissions, send: send)
        case .firstTask where screen.showsActivation: OnboardingActivation(screen: screen, send: send)
        case .firstTask: OnboardingTaskPage(task: screen.task, draft: $draft, send: send)
        }
    }
}

/// Row positions are relative to the content, so scrolling never resizes the viewport.
struct ModelRowEdges: PreferenceKey {
    static let space = "onboarding.modelContent"
    static let defaultValue: [CGFloat] = []
    static func reduce(value: inout [CGFloat], nextValue: () -> [CGFloat]) {
        value.append(contentsOf: nextValue())
    }

    static func viewport(_ available: CGFloat, edges: [CGFloat]) -> CGFloat {
        guard let last = edges.max(), last > available else { return available }
        return edges.filter { $0 <= available }.max() ?? available
    }
}

/// Pip beside the title. It stays put while the rest scrolls.
struct OnboardingPage<Content: View>: View {
    let look: MascotExpression
    let title: String
    let text: String
    @ViewBuilder let content: Content
    @KitState private var rowEdges: [CGFloat] = []
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.Space.l) {
                Pip(look, width: 64, isMoving: true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.canopyLargeTitle).foregroundStyle(.canopyText)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityFocused($titleFocused)
                    Text(text).font(.canopyBody).foregroundStyle(.canopyTextSecondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Space.xxl)
            .padding(.top, Theme.Space.s)
            .padding(.bottom, Theme.Space.l)
            GeometryReader { area in
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.m) { content }
                        .padding(.horizontal, Theme.Space.xxl)
                        .padding(.top, 3)
                        .padding(.bottom, Theme.Space.l)
                        .coordinateSpace(name: ModelRowEdges.space)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicatorsFlash(trigger: rowEdges)
                .frame(height: ModelRowEdges.viewport(area.size.height, edges: rowEdges))
                .onPreferenceChange(ModelRowEdges.self) { rowEdges = $0 }
            }
        }
        .onAppear { titleFocused = true }
    }
}

struct OnboardingWelcome: View {
    let send: (OnboardingAction) -> Void
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        VStack(spacing: Theme.Space.xl) {
            // Keep the halo outside the scroll view so it can fade behind the step dots.
            Pip(.idle, width: 104, isMoving: true, halo: true).padding(.top, Theme.Space.l)
            ScrollView {
                VStack(spacing: Theme.Space.xl) {
                    VStack(spacing: 6) {
                        Text(OnboardingStep.welcome.title).font(.canopyLargeTitle).foregroundStyle(.canopyText)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityFocused($titleFocused)
                        Text("Ask me for help with what’s on your Mac. You can speak or type.")
                            .font(.canopyBody).foregroundStyle(.canopyTextSecondary)
                    }
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    CardSection {
                        SettingRow("Work where you are", detail: "I can answer in writing, point things out, or help with a task.", symbol: "mic") {
                            Button("Set up Voice") { send(.openVoice) }.buttonStyle(.canopySecondary)
                        }
                        RowDivider(inset: 60)
                        SettingRow("You approve sensitive actions", detail: "I’ll ask before sending, deleting or making a purchase.", symbol: "hand.raised") { EmptyView() }
                        RowDivider(inset: 60)
                        SettingRow("Stop a task", detail: "Stop ends work and leaves an active mic on. Press Esc twice to end work and listening.", symbol: "stop.circle") {
                            HStack(spacing: Theme.Space.xs) { Keycap("Esc"); Keycap("Esc") }.accessibilityHidden(true)
                        }
                    }
                }
                .padding(.horizontal, Theme.Space.xxl)
                .padding(.bottom, Theme.Space.l)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .onAppear { titleFocused = true }
    }
}

/// Back and Skip on the left, one main button on the right.
struct OnboardingFooter: View {
    let screen: OnboardingScreen
    let draft: OnboardingDraft
    let send: (OnboardingAction) -> Void

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            if screen.step != .welcome && !isRunning {
                Button("Back") { send(.back) }.buttonStyle(.canopyQuiet)
            }
            if screen.step == .model, screen.models.working != nil, screen.models.checking == nil {
                Button("Finish setup") { send(.finish) }.buttonStyle(.canopyQuiet)
            } else if screen.step != .firstTask {
                Button("Skip setup") { send(.skipSetup) }.buttonStyle(.canopyQuiet)
                    .help("Canopy won’t show this again by itself. Everything is in Settings.")
            }
            if screen.step == .firstTask, !screen.showsActivation, let shortcut = screen.registeredShortcut, shortcut != .disabled {
                Keycap(shortcut.title).fixedSize().accessibilityLabel("Shortcut, \(shortcut.title)")
            }
            Spacer()
            main
        }
        .controlSize(.large)
        .padding(.horizontal, Theme.Space.l)
        .frame(minHeight: 60)
        .background(.canopyWell)
        .background(.canopyCanvas)
    }

    private var isRunning: Bool { screen.step == .firstTask && screen.task.isRunning }

    @ViewBuilder private var main: some View {
        switch screen.step {
        case .welcome: primary("Continue", .next)
        case .model:
            if screen.models.checking != nil {
                Text("Waiting for a reply…").font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
            } else if screen.models.working != nil {
                primary(screen.models.continueTitle, .next)
            } else {
                Button(screen.models.continueTitle) { send(.next) }.buttonStyle(.canopySecondary)
                    .help("Without a model, Canopy can still follow direct commands, like “open Safari”.")
            }
        case .permissions:
            if screen.permissions.accessibility.isAllowed {
                primary("Continue", .next)
            } else {
                Button("Continue without access") { send(.next) }.buttonStyle(.canopySecondary)
            }
        case .firstTask where screen.showsActivation: primary("Start Canopy", .activate)
        case .firstTask: task
        }
    }

    @ViewBuilder private var task: some View {
        if isRunning {
            StopButton { send(.stopTask) }
        } else if !screen.task.hasAccessibility {
            Button("Finish without a task") { send(.finish) }.buttonStyle(.canopyQuiet)
            primary("Review Accessibility", .fixAccessibility)
        } else if case .task = screen.task.phase {
            Button("Try another") { send(.tryAnotherTask) }.buttonStyle(.canopySecondary)
            primary("Finish", .finish)
        } else {
            Button("Finish without a task") { send(.finish) }.buttonStyle(.canopyQuiet)
            if screen.task.phase == .choosing {
                let request = draft.request(hasModel: screen.task.hasModel)
                Button("Start") {
                    if let request { send(.start(request)) }
                }
                    .buttonStyle(CanopyButtonStyle(kind: request == nil ? .secondary : .primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(request == nil)
            }
        }
    }

    private func primary(_ title: String, _ action: OnboardingAction) -> some View {
        Button(title) { send(action) }.buttonStyle(.canopyPrimary).keyboardShortcut(.defaultAction)
    }
}

extension View {
    /// Tells VoiceOver about a change that happened without the user's focus.
    func announces(_ words: String?) -> some View {
        onChange(of: words) { _, new in
            if let new { AccessibilityNotification.Announcement(new).post() }
        }
    }
}

private struct OnboardingActivation: View {
    let screen: OnboardingScreen
    let send: (OnboardingAction) -> Void

    var body: some View {
        OnboardingPage(look: .idle, title: OnboardingStep.firstTask.title,
                       text: "Open Canopy with your shortcut or from the menu bar.") {
            CardSection {
                SettingRow("Shortcut to open Canopy", detail: screen.shortcutStatus) {
                    Picker("Shortcut to open Canopy", selection: Binding(
                        get: { screen.preferredShortcut }, set: { send(.selectShortcut($0)) }
                    )) {
                        ForEach(AssistantShortcut.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.labelsHidden().fixedSize()
                }
                RowDivider()
                ToggleRow("Listen when I open Canopy", detail: screen.listeningDetail, isOn: Binding(
                    get: { screen.listenOnOpen }, set: { send(.listenOnOpen($0)) }
                ))
                RowDivider()
                SettingRow("Microphone and speech recognition") {
                    Button("Voice settings") { send(.openVoice) }.buttonStyle(.canopySecondary)
                }
            }
            Button("Try a task first") { send(.tryTask) }.buttonStyle(.canopyQuiet)
        }
        .announces(screen.listeningDetail)
    }
}
