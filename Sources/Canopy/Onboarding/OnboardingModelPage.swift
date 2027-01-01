import CanopyBrainClient
import CanopyCore
import SwiftUI

/// Step 2. Rows, order and recommendation come from the connection service.
struct OnboardingModelPage: View {
    @KitState private var choosingAnother = false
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
            LocalModelManagerView()
            search
            switch models.visibleSearch {
            case .found, .nothingFound: ClientSignInSection(states: models.clients, pictured: true) { send(.client($0, $1)) }
            case .looking, .couldNotLook: EmptyView()
            }
        }
        .announces(status)
    }

    private var text: String {
        if let checking = models.checking { return "Checking \(checking.modelName)…" }
        return switch models.visibleSearch {
        case .found where models.working != nil: "Your model is ready. Continue to set up app access."
        case .found: "Choose a model to check that it answers. Canopy saves your choice only after a reply."
        case .nothingFound: "No model found yet. Add an API key, or install Ollama for a free model that stays on this Mac."
        case .looking, .couldNotLook: "Canopy needs an AI model."
        }
    }

    @ViewBuilder private var search: some View {
        switch models.visibleSearch {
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
                SettingRow("Use an API key", detail: "You pay the provider per use.",
                           symbol: "key") {
                    Button("Add a key") { send(.addKey(nil)) }.buttonStyle(.canopySecondary)
                }
            }
        case .couldNotLook:
            MessageCard("Canopy couldn’t look for models", message: "Nothing was changed or sent.", tone: .caution) {
                Button("Try again") { send(.lookAgain) }.buttonStyle(.canopySecondary)
                Button("Add a key") { send(.addKey(nil)) }.buttonStyle(.canopyQuiet)
            }
        case .found(let options):
            let choices = options.filter { $0.kind != .key || $0.row.state != .found }
            if models.problem == nil && models.checking == nil { above }
            if models.working != nil && !choosingAnother && models.problem == nil && models.checking == nil {
                SettingRow("Connect a different provider", detail: "Choose another plan, an API key or a local model.") {
                    Button("Choose provider…") { choosingAnother = true }.buttonStyle(.canopySecondary)
                }.canopyCard()
            } else {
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
                    ForEach(KeyConnection.missing(models.hasKey)) { provider in
                        RowDivider(inset: 60)
                        SettingRow(provider.rawValue, detail: provider.detail, symbol: "key") {
                            Button("Connect API key") { send(.addKey(provider.company)) }.buttonStyle(.canopySecondary)
                                .accessibilityLabel("Connect \(provider.rawValue) with an API key")
                                .disabled(models.checking != nil)
                        }
                        .id(provider.id)
                    }
                    RowDivider(inset: 60)
                    SettingRow("Use an API key", detail: "You pay the provider per use.", symbol: "key") {
                        Button("Choose provider…") { send(.addKey(nil)) }.buttonStyle(.canopySecondary)
                            .disabled(models.checking != nil)
                    }
                }
            }
        }
    }

    /// The result of the check, or what a sign-in check asks.
    @ViewBuilder private var above: some View {
        if let working = models.working {
            MessageCard(message: "Ready. \(working.displayName) answered.", tone: .success)
        } else if !models.companiesToAsk.isEmpty {
            Text("Signing in asks \(models.companiesToAsk.formatted(.list(type: .or))) about your account only. No task or screen content is sent.")
                .font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)
        }
    }

    private var status: String? {
        if let problem = models.problem { return "\(problem.title). \(problem.text)" }
        if let checking = models.checking { return "Checking \(checking.modelName)" }
        if let signing = models.choices.first(where: { $0.stage != nil }), let stage = signing.stage { return signing.signInProblem ?? stage.words(signing.company) }
        if let failed = models.choices.compactMap(\.signInProblem).first { return failed }
        if let working = models.working { return "Ready. \(working.displayName) answered." }
        switch models.visibleSearch {
        case .looking: return "Looking for models on this Mac"
        case .nothingFound: return "No model found yet"
        case .couldNotLook: return "Canopy couldn’t look for models"
        case .found(let all): return all.count == 1 ? "1 choice" : "\(all.count) choices"
        }
    }

    private var look: MascotExpression {
        if models.problem != nil || models.visibleSearch == .couldNotLook { return .blocked }
        if models.visibleSearch == .looking || models.checking != nil { return .thinking }
        if models.visibleSearch == .nothingFound { return .idle }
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
                    if choice.stage != nil || choice.row.state == .checking { BusyRing() }
                    if let tag { tag }
                    if let button {
                        Button(button.title) { send(button.action) }
                            .buttonStyle(.canopySecondary)
                            .accessibilityLabel("\(button.title), \(choice.displayName)")
                    }
                }
                .fixedSize()
            }
            if let plan = ModelAccountCheck(rawValue: choice.id) {
                SignInHelp(plan: plan, stage: choice.stage, failed: choice.signInProblem != nil,
                           openAgain: { send(.openSignInPage(choice.id)) }, useCode: { send(.useSignInCode(choice.id)) })
                    .padding(.leading, 52)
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
        if needsKey || choice.stage != nil { return nil }
        return switch choice.row.state {
        case .found: choice.kind == .plan ? nil : Tag("Found")
        case .signedIn: Tag("Signed in", tone: .success)
        case .signedOut: Tag("Signed out", tone: .caution)
        case .notInstalled: Tag("Not installed")
        case .notRunning: Tag("Not running", tone: .caution)
        case .keySaved: Tag("Key saved")
        case .checking: Tag("Checking")
        case .working: Tag("Ready", tone: .success)
        case .blocked: Tag("Can’t be used now", tone: .caution)
        case .unsupported: Tag("Not available")
        }
    }

    private var button: (title: String, action: OnboardingAction)? {
        let id = choice.id
        if needsKey { return ("Connect API key", .addKey(choice.row.company == nil ? nil : id)) }
        if choice.stage != nil { return ("Cancel", .cancelSignIn(id)) }
        return switch choice.row.state {
        case .found: choice.kind == .plan ? ("Sign in", .signIn(id)) : ("Use", .choose(id))
        case .signedIn, .keySaved: ("Use", .choose(id))
        case .signedOut: ("Sign in", .signIn(id))
        case .notInstalled: ("How to get it", .howToGet(id))
        case .notRunning: ("How to start it", .howToStart(id))
        // The row already says why, and only the company can change it.
        case .blocked(.chargesUnclear(canAccept: false)) where choice.signedIn: ("Check again", .signIn(id))
        // The row already says that the account check failed. That is not a failed model.
        case .blocked where choice.kind == .plan && choice.signInProblem != nil: ("Try again", .signIn(id))
        case .blocked: reasonShown ? nil : ("See why", .showProblem(id))
        case .checking: ("Stop", .stopCheck(id))
        case .working, .unsupported: nil
        }
    }
}

/// Who receives what, asked there and then. Sharing more has its own switches,
/// off until the user turns them on. Return does nothing: agreeing takes the user's own press.
struct OnboardingAgreement: View {
    let choice: OnboardingChoice
    let send: (OnboardingAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            Text("Use \(choice.modelName)?").font(.canopyTitle).foregroundStyle(.canopyText)
                .accessibilityAddTraits(.isHeader)
            Text("When you run a task, your request and the names of the buttons and fields in the app go to \(Text(choice.company).bold()).")
                .font(.canopyBody).foregroundStyle(.canopyText)
            Text("By default, Canopy leaves out file and note names, page text and screenshots.")
                .font(.canopyBody).foregroundStyle(.canopyTextSecondary)
            if let charge = choice.charge { MessageCard(message: charge, tone: .caution) }
            HStack(spacing: Theme.Space.s) {
                Spacer(minLength: Theme.Space.s)
                Button("Cancel") { send(.cancelUse) }.buttonStyle(.canopySecondary).keyboardShortcut(.cancelAction)
                Button("Use \(choice.modelName)") { send(.use(choice.id, sendNamesAndText: false)) }
                    .buttonStyle(.canopyPrimary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(Theme.Space.xxl)
        .frame(width: 460)
        .background(.canopyCanvas)
    }
}
