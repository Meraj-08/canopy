import AppKit
import CanopyBrainClient
import CanopyDesktop
import SwiftUI

// Resolve the property wrapper on toolchains without the SwiftUI State macro plugin.
typealias SetupState<Value> = SwiftUI.State<Value>

// Adapted from Freefall onboarding. See Resources/Freefall-LICENSE.txt.
struct OnboardingView: View {
    @ObservedObject var model: FirstRunSetupModel
    @ObservedObject var session: LiveSessionController
    var voiceLocales: [String]? = nil
    let close: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @SetupState private var conflict = false

    static func makeModel(autoResume: Bool = false) -> FirstRunSetupModel {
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
        model.beginSetup(autoResume: autoResume)
        return model
    }

    private var copy: (tab: Int, title: String, subtitle: String) {
        switch model.page {
        case .agent: (0, "Pick a model", "Start with a local simulation or choose a provider for Canopy.")
        case .share: (0, "What gets shared", "Review who can receive your data. Continuing sends nothing.")
        case .permissions: (1, "Choose what to allow", "You can continue without granting access and change it later.")
        case .voice: (2, "Type or speak", "Voice is optional input. Canopy replies in writing.")
        case .practice: (3, "Try Canopy", "Practice is optional. Save your choices to return to the assistant.")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            SetupHero(page: model.page.rawValue)
                .frame(maxWidth: .infinity).frame(height: 150).clipped().accessibilityHidden(true)
            progress.padding(.horizontal, 32).padding(.vertical, 14)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Text(copy.title).font(.system(size: 26, weight: .bold)).tracking(-0.5)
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
        .background(scheme == .dark ? Color(red: 0.09, green: 0.1, blue: 0.12) : .white)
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
        case .voice: SetupVoicePage(model: model, supportedLocales: voiceLocales)
        case .practice: SetupPracticePage(model: model)
        }
    }

    private var progress: some View {
        HStack {
            Text("Canopy").font(.title3.bold())
            Spacer()
            HStack(spacing: 2) {
                ForEach(Array(["Agent", "Permissions", "Voice"].enumerated()), id: \.offset) { index, name in
                    HStack(spacing: 5) {
                        if index < copy.tab {
                            Image(systemName: "checkmark").font(.caption.bold())
                        } else {
                            Text(String(index + 1)).bold()
                        }
                        Text(name)
                    }
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 11).frame(height: 28)
                    .foregroundStyle(index == copy.tab ? Color.white : Color.primary)
                    .background(index == copy.tab ? Color(red: 0.79, green: 0.235, blue: 0.07) : .clear, in: Capsule())
                }
            }
            .padding(3).background(.primary.opacity(0.04), in: Capsule())
            .overlay(Capsule().stroke(.primary.opacity(0.13)))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(copy.tab == 3 ? "Optional practice" : "Step \(copy.tab + 1) of 3, \(copy.title)")
    }

    private var primary: String {
        switch model.page {
        case .share: "I understand"
        case .practice: "Save & Finish"
        default: "Continue"
        }
    }

    private var footer: some View {
        VStack(spacing: 8) {
            if model.page == .practice {
                Text(session.canApplySetup
                     ? "Saving replaces the planner and fallback for the next task."
                     : "Stop the active task or stream before saving.")
                    .font(.caption).foregroundStyle(.secondary)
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
                        .accessibilityHint(model.page == .agent ? "Review sharing next" : "Go to optional practice")
                }
                Button(primary) {
                    if model.page == .practice {
                        if !session.applySetup(model) { conflict = true } else { close() }
                    } else {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { model.advance() }
                    }
                }
                .buttonStyle(SetupPrimaryStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(model.page == .practice && !session.canApplySetup)
            }
            .buttonStyle(.borderless)
        }
    }
}
