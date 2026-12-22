import CanopyCore
import SwiftUI

/// The introduction: four short steps in one window. It draws what it is given
/// and reports what the user does.
struct OnboardingFlow: View {
    let screen: OnboardingScreen
    let send: (OnboardingAction) -> Void
    @KitState private var draft: OnboardingRequest
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(screen: OnboardingScreen, draft: OnboardingRequest = .init(text: "", mode: .act),
         send: @escaping (OnboardingAction) -> Void) {
        self.screen = screen
        self.send = send
        _draft = .init(initialValue: draft)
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
        case .welcome: OnboardingWelcome()
        case .model: OnboardingModelPage(models: screen.models, send: send)
        case .permissions: OnboardingPermissionPage(permissions: screen.permissions, send: send)
        case .firstTask: OnboardingTaskPage(task: screen.task, draft: $draft, send: send)
        }
    }
}

/// Pip beside the title. It stays put while the rest scrolls.
struct OnboardingPage<Content: View>: View {
    let look: MascotExpression
    let title: String
    let text: String
    @ViewBuilder let content: Content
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
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.m) { content }
                    .padding(.horizontal, Theme.Space.xxl)
                    // Room for focus rings and the shadow of a card.
                    .padding(.top, 3)
                    .padding(.bottom, Theme.Space.l)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .onAppear { titleFocused = true }
    }
}

struct OnboardingWelcome: View {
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
                        Text("Tell me what you need, and I’ll do it in the apps on your Mac.")
                            .font(.canopyBody).foregroundStyle(.canopyTextSecondary)
                    }
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    CardSection {
                        SettingRow("Things you can undo, I just do.", symbol: "arrow.uturn.backward") { EmptyView() }
                        RowDivider(inset: 60)
                        SettingRow("Before I send, delete, pay or use a password, I ask.", symbol: "hand.raised") { EmptyView() }
                        RowDivider(inset: 60)
                        SettingRow("Press Esc twice to stop me at any time.", symbol: "stop.circle") {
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
    let draft: OnboardingRequest
    let send: (OnboardingAction) -> Void

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            if screen.step != .welcome && !isRunning {
                Button("Back") { send(.back) }.buttonStyle(.canopyQuiet)
            }
            if screen.step != .firstTask {
                Button("Skip setup") { send(.skipSetup) }.buttonStyle(.canopyQuiet)
                    .help("Canopy won’t show this again by itself. Everything is in Settings.")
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

    private var isRunning: Bool {
        guard screen.step == .firstTask, case .task(let task) = screen.task.phase else { return false }
        if case .ended = task.state { return false }
        return task.blocker == nil
    }

    @ViewBuilder private var main: some View {
        switch screen.step {
        case .welcome: primary("Get started", .next)
        case .model:
            if screen.models.working != nil {
                primary("Continue", .next)
            } else {
                Button("Skip for now") { send(.next) }.buttonStyle(.canopySecondary)
                    .help("Without a model, Pip can still follow direct commands, like “open Safari”.")
            }
        case .permissions: primary("Continue", .next)
        case .firstTask: task
        }
    }

    @ViewBuilder private var task: some View {
        if isRunning {
            StopButton { send(.stopTask) }
        } else if !screen.task.hasAccessibility {
            primary("Finish", .finish)
        } else if case .task = screen.task.phase {
            Button("Try another") { send(.tryAnotherTask) }.buttonStyle(.canopySecondary)
            primary("Finish", .finish)
        } else {
            Button("Finish without a task") { send(.finish) }.buttonStyle(.canopyQuiet)
            if screen.task.phase == .choosing {
                primary("Start", .start(request)).disabled(request.text.isEmpty)
            }
        }
    }

    private var request: OnboardingRequest {
        OnboardingRequest(text: draft.text.trimmingCharacters(in: .whitespacesAndNewlines),
                          mode: screen.task.hasModel ? draft.mode : .act)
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
