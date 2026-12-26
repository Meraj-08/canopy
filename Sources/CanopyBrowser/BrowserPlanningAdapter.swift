import CanopyBrainClient
import Foundation

/// User-authored browser input. Untrusted page text must never be wrapped in this type.
public enum BrowserUserInput: Sendable, Equatable {
    case text(String)
    case reviewedTranscript(String)

    var rawText: String {
        switch self {
        case .text(let s), .reviewedTranscript(let s): s
        }
    }
}

/// Final outcome of a bounded multi-step planner run.
public struct BrowserPlanOutcome: Sendable, Equatable {
    public enum Status: Sendable, Equatable {
        case completed(String)
        case handoff(String)
    }

    public let status: Status
    public let steps: [BrowserStepSummary]
    public let finalObservation: DOMPageObservation?

    public init(status: Status, steps: [BrowserStepSummary], finalObservation: DOMPageObservation?) {
        self.status = status
        self.steps = steps
        self.finalObservation = finalObservation
    }
}

/// Production browser planning adapter bridging user commands and pluggable planner proposals
/// to `BrowserController`.
///
/// Enforces single-clause user grammar (including parity with `form_requests.json`),
/// sanitized secret-free observations, revision-token binding, monotonic untrusted-content tracking,
/// and strict delegation of every mutation/navigation through explicit user approval and readback.
@MainActor
public final class BrowserPlanningAdapter {
    private enum FormAction: String {
        case read = "read_form"
        case fill
        case check
        case uncheck
        case choose
    }

    /// Canonical patterns matching `brain/src/canopy_brain/form_requests.json` so the adapter works
    /// both in a bundled app without a repo checkout and when verified directly against the JSON file.
    private static let defaultFormPatterns: [String: String] = [
        "read_form": #"read (?:the|this) form"#,
        "fill": #"fill(?: in)? "(?P<field>[^"]+)" with "(?P<value>[^"]*)""#,
        "check": #"(?:check|tick) "(?P<field>[^"]+)""#,
        "uncheck": #"(?:uncheck|untick) "(?P<field>[^"]+)""#,
        "choose": #"(?:choose|select) "(?P<value>[^"]+)" (?:for|in) "(?P<field>[^"]+)""#
    ]

    public let controller: BrowserController
    private let formRules: [(FormAction, NSRegularExpression)]
    public private(set) var hasObservedUntrustedContent = false

    public init(controller: BrowserController, formRulesRoot: URL? = nil) throws {
        self.controller = controller
        let patterns: [String: String]
        if let root = formRulesRoot {
            let data = try Data(contentsOf: root.appendingPathComponent("brain/src/canopy_brain/form_requests.json"))
            patterns = try JSONDecoder().decode([String: String].self, from: data)
        } else {
            patterns = Self.defaultFormPatterns
        }
        var compiled: [(FormAction, NSRegularExpression)] = []
        let orderedKeys = ["read_form", "fill", "check", "uncheck", "choose"]
        for key in orderedKeys {
            guard let pattern = patterns[key], let action = FormAction(rawValue: key) else {
                throw BrowserControllerError.invalidRequest("Missing form grammar rule \(key).")
            }
            let icu = pattern.replacingOccurrences(of: "(?P<", with: "(?<")
            compiled.append((action, try NSRegularExpression(pattern: icu, options: .caseInsensitive)))
        }
        self.formRules = compiled
    }

    // MARK: - Single-Clause User Instruction Parsing

    /// Parses one user instruction into a typed `BrowserPlannedAction`.
    /// Rejects compound commands, newlines, secrets, and unsafe/obfuscated text.
    public func parse(_ input: BrowserUserInput) throws -> BrowserPlannedAction {
        let raw = input.rawText
        guard raw.utf16.count <= 4608,
              raw.rangeOfCharacter(from: .newlines) == nil,
              DOMFormPolicy.safe(raw),
              !RequestSecrets.blocks(raw),
              ScreenSecrets.area(raw, online: true) == raw else {
            throw BrowserControllerError.invalidRequest("That instruction contains unsupported or sensitive content.")
        }
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else {
            throw BrowserControllerError.invalidRequest("Enter one browser instruction.")
        }

        // 1. Canonical form grammar (`form_requests.json`).
        let fullRange = NSRange(text.startIndex..., in: text)
        for (action, regex) in formRules {
            guard let match = regex.firstMatch(in: text, range: fullRange), match.range == fullRange else { continue }
            func capture(_ name: String) -> String {
                let r = match.range(withName: name)
                guard r.location != NSNotFound, let swiftRange = Range(r, in: text) else { return "" }
                return String(text[swiftRange])
            }
            switch action {
            case .read:
                return .readForm
            case .fill:
                let field = capture("field").trimmingCharacters(in: .whitespaces)
                guard !field.isEmpty else { throw BrowserControllerError.invalidRequest("Name one field to fill.") }
                return .fillField(label: field, value: capture("value"))
            case .check:
                let field = capture("field").trimmingCharacters(in: .whitespaces)
                guard !field.isEmpty else { throw BrowserControllerError.invalidRequest("Name one field to check.") }
                return .setCheckbox(label: field, checked: true)
            case .uncheck:
                let field = capture("field").trimmingCharacters(in: .whitespaces)
                guard !field.isEmpty else { throw BrowserControllerError.invalidRequest("Name one field to uncheck.") }
                return .setCheckbox(label: field, checked: false)
            case .choose:
                let field = capture("field").trimmingCharacters(in: .whitespaces)
                let value = capture("value").trimmingCharacters(in: .whitespaces)
                guard !field.isEmpty, !value.isEmpty else {
                    throw BrowserControllerError.invalidRequest("Name one option and one field.")
                }
                return .chooseOption(label: field, option: value)
            }
        }

        // 2. Fixed single-clause commands.
        switch text.lowercased() {
        case "go back", "back":
            return .goBack
        case "zoom in":
            return .zoom(0.1)
        case "zoom out":
            return .zoom(-0.1)
        case "read page":
            return .readPage
        case "read status", "read updates":
            return .readSection("status")
        default:
            break
        }

        // 3. Interactive control activation with optional group disambiguation:
        //    click "Details", select tab "Schedule", toggle "Filters" in "Toolbar"
        if let match = text.wholeMatch(of: /(?i)(?:click|press|select tab|open tab|toggle|expand) "([^"]+)"(?: in "([^"]+)")?/) {
            let label = String(match.1).trimmingCharacters(in: .whitespaces)
            let group = match.2.map { String($0).trimmingCharacters(in: .whitespaces) }
            guard !label.isEmpty else {
                throw BrowserControllerError.invalidRequest("Name one visible control.")
            }
            return .clickControl(label: label, group: group?.isEmpty == true ? nil : group)
        }
        if let match = text.wholeMatch(of: /(?i)(?:click|press|select tab|open tab|toggle|expand) ([^";\n]+)/) {
            let label = String(match.1).trimmingCharacters(in: .whitespaces)
            guard !label.isEmpty,
                  label.range(of: #"(?i)\band\b"#, options: .regularExpression) == nil else {
                throw BrowserControllerError.invalidRequest("Enter one browser action at a time.")
            }
            return .clickControl(label: label, group: nil)
        }

        // 4. Navigation, search, scroll, and section readback.
        if let match = text.wholeMatch(of: /(?i)(open|follow result|follow link|scroll to|search|read section) (?:"([^"]+)"|([^"]+))/) {
            let verb = match.1.lowercased()
            let value = String(match.2 ?? match.3 ?? "").trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else {
                throw BrowserControllerError.invalidRequest("Provide a target for \(verb).")
            }
            switch verb {
            case "open":
                guard let url = URL(string: value, encodingInvalidCharacters: false) else {
                    throw BrowserControllerError.invalidRequest("Enter a valid HTTPS address.")
                }
                return .open(url.path.isEmpty ? url.appendingPathComponent("") : url)
            case "follow result", "follow link":
                return .followLink(value)
            case "scroll to":
                return .scrollTo(value)
            case "read section":
                return .readSection(value)
            case "search":
                guard value.count <= 200 else {
                    throw BrowserControllerError.invalidRequest("Search query is too long.")
                }
                return .search(value)
            default:
                break
            }
        }

        throw BrowserControllerError.invalidRequest("Unsupported browser instruction. Enter one clear action.")
    }

    // MARK: - Single-Step Execution

    /// Parses and executes a single user instruction through `BrowserController`.
    public func execute(
        _ input: BrowserUserInput,
        authorized: @MainActor () -> Bool,
        approve: @MainActor (BrowserActionReview) async -> Bool
    ) async throws -> BrowserStepResult {
        let action = try parse(input)
        return try await executeAction(action, authorized: authorized, approve: approve)
    }

    /// Executes one validated `BrowserPlannedAction` through `BrowserController`.
    public func executeAction(
        _ action: BrowserPlannedAction,
        authorized: @MainActor () -> Bool,
        approve: @MainActor (BrowserActionReview) async -> Bool
    ) async throws -> BrowserStepResult {
        try Task.checkCancellation()
        guard !controller.stopped else { throw BrowserControllerError.stopped }
        guard authorized() else { throw BrowserControllerError.unauthorized }

        let result: BrowserStepResult
        switch action {
        case .open(let url):
            result = try await controller.open(url, authorized: authorized, approve: approve)

        case .followLink(let name):
            result = try await controller.followLink(named: name, authorized: authorized, approve: approve)

        case .clickControl(let label, let group):
            result = try await controller.clickControl(named: label, group: group, authorized: authorized, approve: approve)

        case .search(let query):
            result = try await controller.search(query, authorized: authorized, approve: approve)

        case .goBack:
            result = try await controller.goBack(authorized: authorized, approve: approve)

        case .scrollTo(let section):
            result = try await controller.scrollTo(section, authorized: authorized)

        case .zoom(let delta):
            result = try await controller.zoom(delta: delta, authorized: authorized)

        case .readPage:
            result = try await controller.readPage(authorized: authorized)

        case .readSection(let section):
            result = try await controller.readSection(section, authorized: authorized)

        case .readForm:
            let obs = try await controller.observe(authorized: authorized)
            hasObservedUntrustedContent = true
            guard !obs.hasCredentials else { throw BrowserControllerError.credentials }
            guard obs.complete, !obs.fields.isEmpty else {
                throw BrowserControllerError.unavailable("No complete form was found on this page.")
            }
            let summary = obs.fields.map { field -> String in
                guard field.gate == nil, !field.label.isEmpty else { return "Restricted field" }
                let state: String
                if let checked = field.checked {
                    state = checked ? "checked" : "unchecked"
                } else if field.kind == .choice, let selected = field.selected.first {
                    state = selected
                } else {
                    state = field.filled ? "filled" : "empty"
                }
                return "\(field.label) · \(state)" + (field.required ? " · required" : "")
            }.joined(separator: "\n")
            let readback = BrowserReadback(
                origin: obs.origin,
                path: obs.path,
                title: obs.title,
                summary: summary,
                domChanged: false,
                urlChanged: false,
                liveRegions: obs.liveRegions,
                excerpt: summary,
                untrusted: true
            )
            result = BrowserStepResult(action: .readForm, summary: summary, readback: readback, observation: obs)

        case .fillField(let label, let value):
            result = try await executeSingleFieldEdit(
                label: label,
                kindCheck: { $0.kind == .text || $0.kind == .multiline },
                valueBuilder: { _ in .text(value) },
                authorized: authorized,
                approve: approve
            )

        case .setCheckbox(let label, let checked):
            result = try await executeSingleFieldEdit(
                label: label,
                kindCheck: { $0.kind == .checkbox || ($0.kind == .radio && checked) },
                valueBuilder: { _ in .checked(checked) },
                authorized: authorized,
                approve: approve
            )

        case .chooseOption(let label, let option):
            result = try await executeSingleFieldEdit(
                label: label,
                kindCheck: { $0.kind == .choice },
                valueBuilder: { field in
                    let wanted = BrowserTargetResolver.normalizeTitle(option)
                    let matches = field.options.filter { BrowserTargetResolver.normalizeTitle($0) == wanted }
                    guard matches.count == 1, let exact = matches.first else {
                        throw BrowserControllerError.invalidRequest("Could not match one exact option “\(option)” for “\(field.label)”.")
                    }
                    return .option(exact)
                },
                authorized: authorized,
                approve: approve
            )
        }

        hasObservedUntrustedContent = true
        return result
    }

    private func executeSingleFieldEdit(
        label: String,
        kindCheck: (DOMFormField) -> Bool,
        valueBuilder: (DOMFormField) throws -> DOMFormEntry.Value,
        authorized: @MainActor () -> Bool,
        approve: @MainActor (BrowserActionReview) async -> Bool
    ) async throws -> BrowserStepResult {
        let obs = try await controller.observe(authorized: authorized)
        hasObservedUntrustedContent = true
        guard !obs.hasCredentials else { throw BrowserControllerError.credentials }
        guard obs.complete, !obs.fields.isEmpty else {
            throw BrowserControllerError.unavailable("Form is incomplete or unavailable.")
        }
        let targetName = BrowserTargetResolver.normalizeTitle(label)
        let matches = obs.fields.filter { BrowserTargetResolver.normalizeTitle($0.label) == targetName }
        guard matches.count == 1, let field = matches.first else {
            throw matches.isEmpty
                ? BrowserControllerError.absent("Could not find exact form field “\(label)”.")
                : BrowserControllerError.ambiguous("Multiple form fields match “\(label)”.")
        }
        guard field.gate == nil else {
            throw BrowserControllerError.gated("Field “\(field.label)” cannot be edited automatically.")
        }
        guard kindCheck(field) else {
            throw BrowserControllerError.invalidRequest("That action does not match the type of field “\(field.label)”.")
        }
        let value = try valueBuilder(field)
        return try await controller.fillForm(
            entries: [DOMFormEntry(field: field.id, value: value)],
            expectedRevision: obs.revisionToken,
            authorized: authorized,
            approve: approve
        )
    }

    // MARK: - Bounded Planner Proposal Loop

    /// Executes a single planner proposal after verifying its revision token matches the fresh observation.
    public func executeProposal(
        _ proposal: BrowserPlanProposal,
        expectedRevision: String,
        authorized: @MainActor () -> Bool,
        approve: @MainActor (BrowserActionReview) async -> Bool
    ) async throws -> BrowserStepResult {
        guard case .action(let action, let revisionToken) = proposal else {
            throw BrowserControllerError.invalidRequest("Proposal does not contain an executable action.")
        }
        guard revisionToken == expectedRevision, controller.isCurrentRevision(revisionToken) else {
            throw BrowserControllerError.stale("Planner proposal referenced a stale DOM revision.")
        }
        return try await executeAction(action, authorized: authorized, approve: approve)
    }

    /// Runs a bounded observe -> propose -> approve -> execute -> readback loop with a pluggable proposer.
    ///
    /// The proposer receives ONLY sanitized, secret-free `DOMPageObservation` snapshots and compact history.
    /// Every mutation or navigation remains strictly gated by revision binding, origin lock, user approval,
    /// authorization, stop, and independent DOM readback.
    public func runPlan(
        goal: String,
        proposer: any BrowserActionProposer,
        maxSteps: Int = 8,
        authorized: @MainActor () -> Bool,
        approve: @MainActor (BrowserActionReview) async -> Bool
    ) async throws -> BrowserPlanOutcome {
        let trimmedGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedGoal.isEmpty,
              BrowserControlPolicy.safeUserText(trimmedGoal, maxLength: 1024) else {
            throw BrowserControllerError.invalidRequest("Provide a clear, non-sensitive browser goal.")
        }
        let bound = max(1, min(12, maxSteps))
        var history: [BrowserStepSummary] = []

        for _ in 0..<bound {
            try Task.checkCancellation()
            guard !controller.stopped else { throw BrowserControllerError.stopped }
            guard authorized() else { throw BrowserControllerError.unauthorized }

            let observation: DOMPageObservation
            do {
                observation = try await controller.observe(authorized: authorized)
            } catch BrowserControllerError.challenge {
                return BrowserPlanOutcome(
                    status: .handoff(BrowserControllerError.challenge.localizedDescription),
                    steps: history,
                    finalObservation: controller.lastObservation
                )
            }
            hasObservedUntrustedContent = true

            if observation.hasCredentials {
                return BrowserPlanOutcome(
                    status: .handoff(BrowserControllerError.credentials.localizedDescription),
                    steps: history,
                    finalObservation: observation
                )
            }

            let proposal = try await proposer.propose(goal: trimmedGoal, observation: observation, history: history)

            try Task.checkCancellation()
            guard !controller.stopped else { throw BrowserControllerError.stopped }
            guard authorized() else { throw BrowserControllerError.unauthorized }

            guard controller.isCurrentRevision(observation.revisionToken) else {
                throw BrowserControllerError.stale("Page changed while the planner was deciding.")
            }
            switch proposal {
            case .complete(let summary):
                let safeSummary = BrowserControlPolicy.sanitizeUntrustedExcerpt(summary, limit: 500)
                return BrowserPlanOutcome(
                    status: .completed(safeSummary.isEmpty ? "Goal completed." : safeSummary),
                    steps: history,
                    finalObservation: observation
                )
            case .handoff(let reason):
                let safeReason = BrowserControlPolicy.sanitizeUntrustedExcerpt(reason, limit: 500)
                return BrowserPlanOutcome(
                    status: .handoff(safeReason.isEmpty ? "Handing control back to you." : safeReason),
                    steps: history,
                    finalObservation: observation
                )
            case .action:
                let step = try await executeProposal(
                    proposal,
                    expectedRevision: observation.revisionToken,
                    authorized: authorized,
                    approve: approve
                )
                history.append(BrowserStepSummary(
                    action: step.action,
                    summary: step.summary,
                    origin: step.readback.origin,
                    path: step.readback.path,
                    domChanged: step.readback.domChanged,
                    urlChanged: step.readback.urlChanged
                ))
            }
        }

        return BrowserPlanOutcome(
            status: .handoff("Reached step limit (\(bound)). Review the page before continuing."),
            steps: history,
            finalObservation: controller.lastObservation
        )
    }
}
