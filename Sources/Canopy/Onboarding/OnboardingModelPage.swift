import CanopyBrainClient
import CanopyCore
import SwiftUI

/// Step 2. Rows, order and recommendation come from the connection service.
struct OnboardingModelPage: View {
    let models: OnboardingModels
    let send: (OnboardingAction) -> Void

    var body: some View {
        OnboardingPage(look: look, title: OnboardingStep.model.title,
                       text: text) {
            if let problem = models.problem {
                MessageCard(problem.title, message: problem.text, tone: .caution) {
                    ForEach(Array(problem.choices.enumerated()), id: \.offset) { index, choice in
                        Button(choice.title) { send(choice.action) }
                            .buttonStyle(CanopyButtonStyle(kind: index == 0 ? .secondary : .quiet))
                    }
                }
            }
            search
        }
        .announces(status)
    }

    private var text: String {
        switch models.search {
        case .found: "Pip needs an AI model. Here is what we found on this Mac."
        case .nothingFound: "No model found yet. Add an API key, or install Ollama for a free model that stays on this Mac."
        case .looking, .couldNotLook: "Pip needs an AI model."
        }
    }

    @ViewBuilder private var search: some View {
        switch models.search {
        case .looking:
            HStack(spacing: 10) {
                BusyRing(size: 16)
                Text("Looking for models on this Mac…").font(.canopyBody).foregroundStyle(.canopyText)
                Spacer(minLength: 0)
            }
            .padding(Theme.Space.l)
            .canopyCard()
            .accessibilityElement(children: .combine)
        case .nothingFound:
            CardSection {
                SettingRow("Ollama", detail: "Stays on this Mac. Free.", symbol: "desktopcomputer") {
                    Button("Get Ollama") { send(.getOllama) }.buttonStyle(.canopySecondary)
                }
                RowDivider(inset: 60)
                SettingRow("Use an API key", detail: "OpenAI, Anthropic, Google or OpenRouter. You pay them per use.",
                           symbol: "key") {
                    Button("Add a key") { send(.addKey(nil)) }.buttonStyle(.canopySecondary)
                }
            }
        case .couldNotLook:
            MessageCard("Pip couldn’t look for models", message: "Nothing was changed or sent.", tone: .caution) {
                Button("Try again") { send(.lookAgain) }.buttonStyle(.canopySecondary)
                Button("Add a key") { send(.addKey(nil)) }.buttonStyle(.canopyQuiet)
            }
        case .found(let choices):
            if models.problem == nil { above }
            CardSection {
                ForEach(choices) { choice in
                    if choice.id != choices.first?.id { RowDivider(inset: 60) }
                    OnboardingModelRow(choice: choice, reasonShown: choice.id == models.failed, send: send)
                        .background {
                            GeometryReader { row in
                                Color.clear.preference(key: ModelRowEdges.self,
                                    value: [row.frame(in: .named(ModelRowEdges.space)).maxY])
                            }
                        }
                        .id(choice.id)
                        .disabled(models.checking != nil && models.checking?.id != choice.id)
                }
            }
        }
    }

    /// The one line that matters now: the check, its result, or what a check asks.
    @ViewBuilder private var above: some View {
        if let checking = models.checking {
            HStack(spacing: Theme.Space.s) {
                BusyRing()
                Text("Checking \(checking.modelName)…").font(.canopyBodyMedium).foregroundStyle(.canopyText)
            }
            .padding(.horizontal, 2)
            .accessibilityElement(children: .combine)
        } else if let working = models.working {
            MessageCard(message: "Working. \(working.modelName) answered.", tone: .success)
        } else if !models.companiesToAsk.isEmpty {
            Text("Check sign-in asks \(models.companiesToAsk.formatted(.list(type: .or))) about your account only. No task or screen content is sent.")
                .font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)
        }
    }

    private var status: String? {
        if let problem = models.problem { return "\(problem.title). \(problem.text)" }
        if let checking = models.checking { return "Checking \(checking.modelName)" }
        if let working = models.working { return "Working. \(working.modelName) answered." }
        switch models.search {
        case .looking: return "Looking for models on this Mac"
        case .nothingFound: return "No model found yet"
        case .couldNotLook: return "Pip couldn’t look for models"
        case .found(let all): return all.count == 1 ? "1 choice" : "\(all.count) choices"
        }
    }

    private var look: MascotExpression {
        if models.problem != nil || models.search == .couldNotLook { return .blocked }
        if models.search == .looking || models.checking != nil { return .thinking }
        if models.search == .nothingFound { return .idle }
        return models.working != nil ? .done : .idle
    }
}

struct OnboardingModelRow: View {
    let choice: OnboardingChoice
    /// The message above already says why this one failed.
    var reasonShown = false
    let send: (OnboardingAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingRow(choice.displayName, detail: choice.detail, symbol: symbol) {
                HStack(spacing: Theme.Space.s) {
                    if let tag { tag }
                    if let button {
                        Button(button.title) { send(button.action) }
                            .buttonStyle(.canopySecondary)
                            .accessibilityLabel("\(button.title), \(choice.displayName)")
                    }
                }
                .fixedSize()
            }
            if let reason = choice.row.recommended {
                Tag("Recommended: \(reason)", tone: .accent, symbol: "star.fill")
                    .padding(.leading, 60)
                    .padding(.bottom, 10)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var symbol: String {
        switch choice.kind {
        case .plan: "cloud"
        case .local: "desktopcomputer"
        case .key: "key"
        }
    }

    private var needsKey: Bool {
        guard choice.kind == .key else { return false }
        return switch choice.row.state {
        case .keySaved, .checking, .working, .blocked, .unsupported: false
        default: true
        }
    }

    private var tag: Tag? {
        if needsKey { return nil }
        return switch choice.row.state {
        case .found: Tag(choice.kind == .local ? "Found" : "Found on this Mac")
        case .signedIn: Tag("Signed in", tone: .success)
        case .signedOut: Tag("Signed out", tone: .caution)
        case .notInstalled: Tag("Not installed")
        case .notRunning: Tag("Not running", tone: .caution)
        case .keySaved: Tag("Key saved")
        case .checking: Tag("Checking")
        case .working: Tag("Working", tone: .success)
        case .blocked: Tag("Can’t be used now", tone: .caution)
        case .unsupported: Tag("Not available")
        }
    }

    private var button: (title: String, action: OnboardingAction)? {
        let id = choice.id
        if needsKey { return ("Add a key", .addKey(choice.row.company == nil ? nil : id)) }
        return switch choice.row.state {
        case .found: choice.kind == .plan ? ("Check sign-in", .checkSignIn(id)) : ("Use", .choose(id))
        case .signedIn, .keySaved: ("Use", .choose(id))
        case .signedOut: ("Sign in", .signIn(id))
        case .notInstalled: ("How to get it", .howToGet(id))
        case .notRunning: ("How to start it", .howToStart(id))
        case .blocked: reasonShown ? nil : ("See why", .showProblem(id))
        case .checking: ("Stop", .stopCheck(id))
        case .working, .unsupported: nil
        }
    }
}

/// Who receives what, asked there and then. The box starts empty every time,
/// and Return does nothing: agreeing takes the user's own press.
struct OnboardingAgreement: View {
    let choice: OnboardingChoice
    let send: (OnboardingAction) -> Void
    @KitState private var sendNamesAndText = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            Text("Use \(choice.modelName)?").font(.canopyTitle).foregroundStyle(.canopyText)
                .accessibilityAddTraits(.isHeader)
            Text("When you run a task, your request and the names of the buttons and fields in the app go to \(Text(choice.company).bold()).")
                .font(.canopyBody).foregroundStyle(.canopyText)
            Text("By default, Pip leaves out file and note names, page text and screenshots.")
                .font(.canopyBody).foregroundStyle(.canopyTextSecondary)
            Toggle("Also send file and note names and on-screen text to \(choice.company)", isOn: $sendNamesAndText)
                .toggleStyle(.checkbox)
                .font(.canopyBody).foregroundStyle(.canopyText)
                .overlay(alignment: .leading) {
                    if !sendNamesAndText {
                        RoundedRectangle(cornerRadius: 3).strokeBorder(.canopyTextSecondary)
                            .frame(width: 14, height: 14).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
            Text("Screenshots stay off unless you turn them on separately in Settings > Privacy.")
                .font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
            if let charge = choice.charge { MessageCard(message: charge, tone: .caution) }
            HStack(spacing: Theme.Space.s) {
                Spacer(minLength: Theme.Space.s)
                Button("Cancel") { send(.cancelUse) }.buttonStyle(.canopySecondary).keyboardShortcut(.cancelAction)
                Button("Use \(choice.modelName)") { send(.use(choice.id, sendNamesAndText: sendNamesAndText)) }
                    .buttonStyle(.canopyPrimary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(Theme.Space.xxl)
        .frame(width: 460)
        .background(.canopyCanvas)
    }
}
