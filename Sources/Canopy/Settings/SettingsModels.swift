import CanopyBrainClient
import SwiftUI

extension SettingsScreen {
    @ViewBuilder var models: some View {
        #if DEBUG
        CardSection("Local agent session") {
            if content.claudeSDKSelected {
                SettingRow("Selected · Anthropic API billing", detail: "Checked on each task. Disconnect stops work and deselects Sonnet. Your key stays saved.") {
                    Button("Disconnect") { send(.claudeSDK(false)) }
                }
            } else {
                SettingRow("Run Claude Code through the Agent SDK for typed and spoken tasks",
                           detail: "First choose Anthropic Sonnet 5.6 with your API key and remove any backup. Requires Claude Code 2.1.358, Node and claude-agent-acp with SDK 0.3.232 on macOS 26C62. Sends requests and permitted context to Anthropic. API charges apply. No plan access or automatic switch.") {
                    Button("Use SDK until disconnected") { send(.claudeSDK(true)) }
                        .disabled(!content.canSelectClaudeSDK)
                }
            }
        }
        #else
        if content.claudeSDKSelected {
            SettingRow("Claude Code SDK unavailable", detail: "Disconnect the saved development choice before selecting another model.") {
                Button("Disconnect") { send(.claudeSDK(false)) }
            }
        }
        #endif
        if let name = content.retired {
            MessageCard("\(name) is no longer available", message: "Its company has retired it, so Pip can’t use it. Choose a new model.",
                        tone: .caution)
        } else if content.chooseAgain {
            MessageCard("Choose a model again", message: "Your saved models were changed outside Canopy, so Pip isn’t using them.", tone: .caution)
        } else if content.onlinePaused, let active = content.active {
            MessageCard("Keep everything on this Mac is on", message: "\(active.name) is online, so Pip can’t use it now. "
                        + "Choose a model on this Mac, or press Use to go online with \(active.name).", tone: .caution)
        }
        if let active = content.active, content.plans.contains(active.id) || !content.rows.contains(where: { $0.id == active.id }) {
            CardSection("Model Pip uses") {
                if content.plans.contains(active.id) {
                    SettingRow(active.name, detail: "Your plan, extra charges possible") {
                        Button("Stop using this plan") { send(.stopPlan) }
                    }
                } else {
                    SettingRow(active.name, detail: active.company ?? "Stays on this Mac. Free.") {
                        Tag(content.onlinePaused ? "Not in use" : "Selected", tone: content.onlinePaused ? .caution : .accent,
                            symbol: content.onlinePaused ? "pause.circle" : "checkmark")
                    }
                }
            }
        }
        switch content.discovery {
        case .looking:
            SettingRow("Looking for models on this Mac…") { BusyRing() }.canopyCard()
        case .failed:
            MessageCard("Couldn’t check for models", message: "Nothing changed. Try checking again.", tone: .caution) {
                Button("Try again") { send(.refresh) }
            }
        case .results:
            if content.rows.isEmpty {
                MessageCard("No model found yet.", message: "Add an API key, or install Ollama for a free model that stays on this Mac.") {
                    if !content.keyCompanies.isEmpty {
                        Menu("Add a key") {
                            ForEach(content.keyCompanies, id: \.self) { name in
                                Button(name) { keyCompany = name }
                            }
                        }.fixedSize()
                    }
                    Button("Get Ollama") { send(.getOllama) }
                }
            } else {
                if content.taskRunning { NextTaskNote() }
                CardSection("Available connections") {
                    ForEach(content.rows) { row in
                        if row.id != content.rows.first?.id { RowDivider() }
                        modelRow(row)
                    }
                }
            }
        }
        if content.codexMessage == CodexDevice.unsupportedAddress {
            MessageCard("ChatGPT plan", message: CodexDevice.unsupportedAddress, tone: .caution) {
                Button("Choose another model") { send(.chooseAnotherModel) }
                Button("Sign out") { signingOut = .codex }
            }
        } else if let message = content.codexMessage {
            MessageCard("ChatGPT plan", message: message)
        }
        if let message = content.planMessage { MessageCard(message: message, symbol: "info.circle") }
        if !content.planCompanies.isEmpty {
            CardSection("Your plans", footer: "Disconnect stops Canopy using a plan immediately. Sign out also ends the sign-in on this Mac.") {
                ForEach(content.planCompanies, id: \.self) { company in
                    if company != content.planCompanies.first { RowDivider() }
                    SettingRow(company) {
                        if content.endingPlans.contains(company) {
                            BusyRing()
                        } else {
                            if content.canDisconnect(company) {
                                Button("Disconnect") { send(.removePlan(company)) }.accessibilityLabel("Disconnect \(company) plan")
                            }
                            if let plan = ModelAccountCheck(company: company) {
                                Button("Sign out", role: .destructive) { signingOut = plan }.buttonStyle(.canopyDanger)
                                    .accessibilityLabel("Sign out of \(plan.toolName)")
                            }
                        }
                    }
                }
            }
        }
        if !content.keyCompanies.isEmpty {
            CardSection("API keys", note: "You pay per use") {
                ForEach(content.keyCompanies, id: \.self) { company in
                    if company != content.keyCompanies.first { RowDivider() }
                    let saved = content.savedKeys.contains(company)
                    SettingRow(company == "Anthropic" ? "Claude (Anthropic)" : company, detail: saved ? "Saved" : "Not added") {
                        Button(saved ? "Replace" : "Add") { keyCompany = company }
                            .accessibilityLabel(saved ? "Replace \(company) key" : "Add \(company) key")
                        if saved {
                            Button("Remove", role: .destructive) { deletion = .key(company) }.buttonStyle(.canopyDanger)
                                .accessibilityLabel("Remove \(company) key")
                        }
                    }
                }
            }
            .id(ScrollTarget.apiKeys)
        }
        if let active = content.active {
            let plan = content.plans.contains(active.id)
            CardSection(footer: plan ? "Canopy never moves from a plan to a paid key by itself." : nil) {
                // The menu gets its own line, so long model names are never cut off.
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    Text("If this model is unavailable").font(.canopyBody).accessibilityHidden(true)
                    Picker("If this model is unavailable", selection: alternative) {
                        Text("Stop and tell me").tag(String?.none)
                        if let saved = content.alternative, !content.alternatives.contains(where: { $0.id == saved.id }) {
                            Text(content.backupLabel).tag(Optional(saved.id))
                        }
                        ForEach(content.alternatives) { Text($0.name).tag(Optional($0.id)) }
                    }.labelsHidden().fixedSize()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                if !plan && active.company != nil {
                    RowDivider()
                    SettingRow("Spending limit per session", detail: "Pip stops at this amount. It is an estimate. It doesn’t cover plans.") {
                        Text(content.limit.formatted(.currency(code: "USD"))).monospacedDigit()
                        Stepper("Spending limit per session", value: $content.limit, in: 0.25...50, step: 0.25)
                            .labelsHidden().accessibilityValue(content.limit.formatted(.currency(code: "USD")))
                    }
                }
                if content.taskRunning { NextTaskNote() }
            }
        }
    }

    private var alternative: Binding<String?> {
        Binding(get: { content.alternative?.id }, set: { id in
            if id == content.alternative?.id { return }
            let row = content.alternatives.first { $0.id == id }
            // Another company would receive tasks too, so ask first.
            if let row, row.company != nil { backupDecision = row } else { send(.alternative(row)) }
        })
    }

    private func modelRow(_ row: ModelRow) -> some View {
        let company = row.company ?? row.name
        let plan = content.plans.contains(row.id)
        let recommendation = row.company == "Anthropic" ? nil : row.recommended
        let unverified = content.toolsUnverified.contains(row.id)
        return SettingRow(row.name, detail: [recommendation.map { "Recommended · \($0)" }, content.status(row)]
            .compactMap { $0 }.joined(separator: "\n")) {
            Group {
                if unverified {
                    Tag("Unavailable", tone: .caution)
                } else {
                switch row.state {
                case .checking: BusyRing()
                case .found where plan: Button("Check sign-in") { send(.check(row)) }.accessibilityLabel("Check sign-in for \(row.name)")
                case .signedOut, .blocked(.signedOut): Button("Sign in") { send(.signIn(row)) }.accessibilityLabel("Sign in to \(row.name)")
                case .notInstalled: Button("How to get it") { send(.help(row)) }.accessibilityLabel("How to get \(row.name)")
                case .notRunning, .blocked(.localServerOff): Button("How to start it") { send(.help(row)) }.accessibilityLabel("How to start \(row.name)")
                case .blocked(.badKey): Button("Replace key") { keyCompany = company }.accessibilityLabel("Replace \(company) key")
                case .found where row.company != nil && content.keyCompanies.contains(company):
                    Button("Add a key") { keyCompany = company }.accessibilityLabel("Add \(company) key")
                case .blocked(.chargesUnclear(canAccept: false)), .blocked(.modelRetired), .blocked(.priceUnknown), .blocked(.noModel):
                    Tag("Unavailable", tone: .caution)
                case .blocked(.chargesUnclear(canAccept: true)), .signedIn, .keySaved, .found, .working:
                    if content.active?.id == row.id && !content.onlinePaused {
                        Tag("Selected", tone: .accent, symbol: "checkmark")
                    } else if content.canChoose(row) {
                        Button("Use") {
                            if content.onlinePaused, row.id == content.active?.id, let shown = content.online, shown.companies != nil {
                                onlineDecision = shown
                            } else if row.company != nil { decision = row }
                            else { send(.use(row, shareText: false, creditNotice: nil)) }
                        }.accessibilityLabel("Use \(row.name)")
                    } else {
                        Button("Check again") { send(.refresh) }.accessibilityLabel("Check \(row.name) again")
                    }
                case .blocked: Button("Try again") { send(.check(row)) }.accessibilityLabel("Try \(row.name) again")
                case .unsupported: EmptyView()
                }
                }
            }
        }
        .background(row.id == content.active?.id ? Color.canopyAccentTint : Color.clear)
        .accessibilityElement(children: .contain)
    }
}

extension SettingsContent {
    /// "ChatGPT plan (Codex)" becomes "Codex" and "Grok plan" becomes "Grok".
    static func toolName(_ rowName: String) -> String {
        if let open = rowName.lastIndex(of: "("), let close = rowName.lastIndex(of: ")"), open < close {
            return String(rowName[rowName.index(after: open)..<close])
        }
        return rowName.replacingOccurrences(of: " plan", with: "")
    }

    func canChoose(_ row: ModelRow) -> Bool {
        guard rows.contains(row), eligible.contains(row.id), !toolsUnverified.contains(row.id) else { return false }
        switch row.state {
        case .blocked(.chargesUnclear(canAccept: true)):
            return plans.contains(row.id) && creditNotices[row.id]?.isEmpty == false
        case .found: return !plans.contains(row.id) && row.company == nil
        case .blocked: return !plans.contains(row.id)
        case .signedIn, .working, .keySaved:
            guard plans.contains(row.id) else { return true }
            return row.company.map(agreements.contains) == true || creditNotices[row.id]?.isEmpty == false
        default: return false
        }
    }

    func status(_ row: ModelRow) -> String {
        let company = row.company ?? row.name
        if row.id == ModelAccountCheck.codex.rawValue, codexMessage == CodexDevice.unsupportedAddress {
            return "This account uses an unsupported address."
        }
        if toolsUnverified.contains(row.id), row.id == ModelAccountCheck.antigravity.rawValue {
            return "Antigravity is installed. " + ModelAccountCheck.antigravityUnavailable
        }
        if toolsUnverified.contains(row.id), row.id == ModelAccountCheck.codex.rawValue {
            return CodexDevice.unavailable
        }
        if toolsUnverified.contains(row.id) { return "Canopy can’t yet confirm that \(Self.toolName(row.name))’s own tools are off." }
        if let note = modelNotes[row.id] { return note }
        switch row.state {
        case .found where plans.contains(row.id):
            return "Found on this Mac. Asks \(company) about your account only. No task or screen content is sent."
        case .found where row.company != nil: return "Needs an API key from \(company)"
        case .found: return eligible.contains(row.id) ? "Stays on this Mac. Free." : "Found on this Mac. Not checked yet."
        case .signedIn: return "Signed in to \(company)"
        case .signedOut, .blocked(.signedOut): return "You’re signed out of \(company). Sign in again to keep using \(row.name)."
        case .notInstalled: return "Not installed"
        case .notRunning, .blocked(.localServerOff): return "\(row.name) isn’t running. Open it, then try again."
        case .keySaved: return "Key saved"
        case .checking: return "Checking \(row.name)…"
        case .working: return "Working. \(row.name) answered."
        case .blocked(.planUsedUp(let date)):
            return "You’ve used up your \(company) plan for now." + (date.map { " Resets \($0.formatted())." } ?? "")
        case .blocked(.chargesUnclear(canAccept: false)):
            return "Canopy can’t confirm what this plan would charge. Choose another model."
        case .blocked(.chargesUnclear(canAccept: true)): return "This plan could cost extra."
        case .blocked(.offline): return "Couldn’t reach \(row.name). Check your internet connection, then try again."
        case .blocked(.badKey): return "\(company) didn’t accept your key. Check it, or add a new one."
        case .blocked(.modelRetired(let name)): return "\(name) is no longer available. Choose a new model."
        case .blocked(.priceUnknown): return "Canopy doesn’t know what \(row.name) costs. Choose another model."
        case .blocked(.spendingLimit(let amount)): return "You reached your \(amount.formatted(.currency(code: "USD"))) limit. Change the limit below."
        default: return "Couldn’t check this model. Nothing changed. Choose another model."
        }
    }
}

struct ModelAgreement: View {
    let row: ModelRow
    let notice: String?
    var asBackup = false
    var endsLocalOnly = false
    var sharing: SettingsContent? = nil
    let approve: (Bool, String?) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let company = row.company {
            VStack(alignment: .leading, spacing: 16) {
                Text(asBackup ? "Use \(row.name) as a backup?" : "Use \(row.name)?").font(.canopyTitle)
                MessageCard("What \(company) receives", message: sharing?.sharingDisclosure(company) ?? OnlineSharing.defaultDisclosure(company),
                            symbol: "hand.raised.fill")
                if endsLocalOnly {
                    Text("This turns off “Keep everything on this Mac”.").foregroundStyle(.canopyTextSecondary)
                }
                if let notice { MessageCard(message: notice, tone: .caution) }
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Use \(row.name)") { approve(false, notice); dismiss() }.buttonStyle(.canopyPrimary)
                }
            }.padding(24).frame(width: 500).background(.canopyCanvas)
        }
    }
}

/// Before saved online models are used again.
struct OnlineAgreement: View {
    let companies: [String]
    var sharing: SettingsContent? = nil
    let approve: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Go online again?").font(.canopyTitle)
            ForEach(companies, id: \.self) { company in
                MessageCard("What \(company) receives", message: sharing?.sharingDisclosure(company) ?? OnlineSharing.defaultDisclosure(company), symbol: "hand.raised.fill")
            }
            Text("This turns off “Keep everything on this Mac”.").foregroundStyle(.canopyTextSecondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Go online") { approve(); dismiss() }.buttonStyle(.canopyPrimary)
            }
        }.padding(24).frame(width: 500).background(.canopyCanvas)
    }
}

struct SettingsKeyEntry: View {
    let company: String
    let save: (String, String) -> Void
    @KitState private var secret = ""
    @Environment(\.dismiss) private var dismiss

    static func submit(_ value: inout String, company: String, save: (String, String) -> Void) {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        value = ""
        if !key.isEmpty { save(company, key) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("\(company) API key").font(.canopyTitle)
            SecureField("Enter your \(company) key", text: $secret)
            HStack {
                Spacer()
                Button("Cancel") { secret = ""; dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save key") {
                    Self.submit(&secret, company: company, save: save)
                    dismiss()
                }.disabled(secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .buttonStyle(.canopyPrimary)
            }
        }.padding(24).frame(width: 400).onDisappear { secret = "" }
    }
}

struct NextTaskNote: View {
    var body: some View {
        Text("Applies to your next task").foregroundStyle(.canopyTextSecondary)
    }
}
