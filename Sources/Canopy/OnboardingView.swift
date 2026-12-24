import AppKit
import CanopyBrainClient
import CanopyDesktop
import SwiftUI

// Resolve the property wrapper on toolchains without the SwiftUI State macro plugin.
typealias SetupState<Value> = SwiftUI.State<Value>

extension Color {
    static func canopySetupBlue(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 66/255, green: 138/255, blue: 1)
            : Color(red: 21/255, green: 87/255, blue: 216/255)
    }
}

// Adapted from Freefall onboarding. See Resources/Freefall-LICENSE.txt.
struct OnboardingView: View {
    @ObservedObject var model: FirstRunSetupModel
    @ObservedObject var session: LiveSessionController
    var voiceLocales: [String]? = nil
    let close: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @SetupState private var conflict = false

    static func makeModel(autoResume: Bool = false, preferences: Preferences? = nil) -> FirstRunSetupModel {
        let deps = FirstRunDependencies(
            desktopPreflightProvider: {
                let probeSteps: [Intent] = [
                    .open(.textEdit, .left),
                    .inspect(.textEdit),
                    .read(.textEdit),
                    .open(.calculator, nil),
                ]
                return Preflight.check(probeSteps).map { finding in
                    let targetName: String
                    if finding.index >= 1, finding.index <= probeSteps.count {
                        targetName = probeSteps[finding.index - 1].summary
                    } else {
                        targetName = "Target \(finding.index)"
                    }
                    return NonmutatingDesktopProbeFinding(
                        targetName: targetName,
                        message: finding.message,
                        blocked: finding.blocked
                    )
                }
            },
            brokerCheckProvider: {
                guard let available = ExecutionBroker.sharedAvailability else {
                    return (nil, "Writer ownership will be checked when a task needs it.", nil)
                }
                if available {
                    return (
                        true,
                        "Single-writer execution broker initialized (no write grant admitted during preflight).",
                        nil
                    )
                }
                return (
                    false,
                    "Single-writer execution broker unavailable (read-only mode active).",
                    "Check permissions on ~/Library/Application Support/Canopy/Writer and recheck."
                )
            }
        )
        let model = FirstRunSetupModel(checkStoredKeys: false, dependencies: deps)
        model.beginSetup(autoResume: autoResume, preferences: preferences)
        return model
    }

    private var copy: (title: String, subtitle: String) {
        switch model.page {
        case .agent: ("Meet Pip, your Canopy guide", "Choose how Pip helps. You can connect a model later in Settings.")
        case .share: ("What gets shared", "Review who can receive your data. Continuing sends nothing.")
        case .permissions: ("Choose what to allow", "These permissions are optional. You can change them later.")
        case .voice: ("Type or speak", "Voice is optional input. Canopy replies in writing.")
        case .practice: ("Ready to finish", "Save your choices, then give Pip a request.")
        }
    }

    private var blue: Color { .canopySetupBlue(scheme) }

    var body: some View {
        VStack(spacing: 0) {
            SetupHero(page: model.page.rawValue, practiceStep: PracticeStep(model.practiceState).heroStep)
                .frame(maxWidth: .infinity).frame(height: 150).clipped().accessibilityHidden(true)
            progress.padding(.horizontal, 32).padding(.vertical, 16)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Text(copy.title).font(.system(size: 25, weight: .bold, design: .rounded)).tracking(-0.5)
                        .accessibilityAddTraits(.isHeader)
                    Text(copy.subtitle).font(.system(size: 14)).foregroundStyle(.secondary)
                    content.padding(.top, 9)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 32).padding(.bottom, 18)
            }
            .id(model.page)
            Divider()
            footer.padding(.horizontal, 32).padding(.vertical, 14)
        }
        .ignoresSafeArea(edges: .top)
        .frame(width: 540)
        .frame(minHeight: 460, idealHeight: 690, maxHeight: 800)
        .background(scheme == .dark ? Color(red: 0.065, green: 0.09, blue: 0.145) : Color(red: 0.97, green: 0.98, blue: 1))
        .tint(blue)
        .alert("Settings changed during setup", isPresented: $conflict) {
            Button("Close Setup") { close() }
        } message: {
            Text("Your current settings are unchanged. Reopen Setup to review them.")
        }
    }

    @ViewBuilder private var content: some View {
        switch model.page {
        case .agent: SetupAgentPage(model: model)
        case .share: SetupSharingPage(model: model)
        case .permissions: SetupPermissionsPage(model: model)
        case .voice: SetupVoicePage(model: model, choice: session.voiceChoice, supportedLocales: voiceLocales)
        case .practice:
            Text(model.legacyProviderChainString.isEmpty
                 ? "No model selected. Pip can follow direct commands. Connect a model in Settings for other requests."
                 : "Your model choice will apply to your next request.")
        }
    }

    private var progress: some View {
        let pages = SetupPage.allCases
        let current = pages.firstIndex(of: model.page) ?? 0
        return HStack(spacing: 8) {
            ForEach(pages.indices, id: \.self) { index in
                VStack(spacing: 7) {
                    Text(pages[index].progressTitle)
                        .font(.system(size: 12, weight: index == current ? .bold : .medium, design: .rounded))
                        .foregroundStyle(index == current ? blue : .secondary)
                    Capsule()
                        .fill(index == current ? blue : index < current ? blue.opacity(0.42) : .secondary.opacity(0.18))
                        .frame(height: 4)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(current + 1) of \(pages.count), \(copy.title)")
    }

    private var primary: String {
        switch model.page {
        case .share: "I understand"
        case .practice: model.disclosureCovered ? "Save & Finish" : "Review sharing"
        default: "Continue"
        }
    }

    private var footer: some View {
        VStack(spacing: 8) {
            if model.page == .practice {
                Text(session.canApplySetup
                     ? "Save applies your model and fallback choices to the next task."
                     : "Stop the active task or stream before saving.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack(spacing: 16) {
                if model.page != .agent {
                    Button { model.back() } label: { Label("Back", systemImage: "chevron.left") }
                        .keyboardShortcut(.cancelAction)
                }
                Button("Return to Assistant") { close() }
                    .help("Close without applying this draft. Resume from Setup.")
                Spacer()
                if model.page.canSkip {
                    Button("Skip") { model.advance(skipping: true) }
                        .accessibilityHint(model.page == .agent ? "Review sharing next" : "Review your choices")
                }
                Group {
                    if model.page == .practice && !model.practiceState.allMilestonesCompleted {
                        Button(primary) { finish() }
                            .font(.body.weight(.semibold))
                            .foregroundStyle(session.canApplySetup ? blue : .secondary)
                            .padding(.horizontal, 16).frame(height: 38)
                            .background(blue.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(blue.opacity(0.55)))
                    } else {
                        Button(primary) {
                            if model.page == .practice {
                                finish()
                            } else {
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { model.advance() }
                            }
                        }
                        .buttonStyle(SetupPrimaryStyle())
                    }
                }
                .disabled(model.page == .practice && !session.canApplySetup)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary.opacity(0.76))
        }
    }

    private func finish() {
        guard model.disclosureCovered else { model.advance(); return }
        if !session.applySetup(model) { conflict = true } else { close() }
    }
}

private extension SetupPage {
    var progressTitle: String {
        switch self {
        case .agent: "Model"
        case .share: "Sharing"
        case .permissions: "Access"
        case .voice: "Voice"
        case .practice: "Finish"
        }
    }
}
