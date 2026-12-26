import Foundation

/// The same single-clause grammar as canopy_brain.instant_shortcuts.
/// Only user input is parsed. DOM labels are opaque lookup keys.
struct DOMFormPlanner {
    enum Action: String, Decodable { case read = "read_form", fill, check, uncheck, choose }

    let rules: [Action: NSRegularExpression]

    init(root: URL) throws {
        let data = try Data(contentsOf: root.appendingPathComponent("brain/src/canopy_brain/form_requests.json"))
        let patterns = try JSONDecoder().decode([String: String].self, from: data)
        var rules = [Action: NSRegularExpression]()
        for (name, pattern) in patterns {
            guard let action = Action(rawValue: name) else { throw WebTaskError.invalidRequest }
            let icu = pattern.replacingOccurrences(of: "(?P<", with: "(?<")
            rules[action] = try NSRegularExpression(pattern: icu, options: .caseInsensitive)
        }
        self.rules = rules
    }

    func plan(_ request: String) throws -> (Action, String, String) {
        guard request.utf16.count <= 4608, request.rangeOfCharacter(from: .newlines) == nil,
              DOMFormPolicy.safe(request) else { throw DOMFormError.invalidEntry(0) }
        let text = request.trimmingCharacters(in: .whitespaces)
        let range = NSRange(text.startIndex..., in: text)
        for (action, rule) in rules {
            guard let match = rule.firstMatch(in: text, range: range), match.range == range else { continue }
            func capture(_ name: String) -> String {
                guard let range = Range(match.range(withName: name), in: text) else { return "" }
                return String(text[range])
            }
            if action == .read { return (.read, "", "") }
            let field = BrowserTargetResolver.normalizeTitle(capture("field"))
            guard !field.isEmpty else { break }
            return (action, field, action == .fill || action == .choose ? capture("value") : "")
        }
        throw DOMFormError.invalidEntry(0)
    }

    @MainActor
    func execute(_ request: String, on page: BrowserPage, expectedURL: URL,
                 authorized: @MainActor () -> Bool = { true },
                 approve: @MainActor (DOMFormReview) async -> Bool) async throws -> String {
        let (action, name, value) = try plan(request)
        guard authorized(), page.target == .form, let bound = page.tabIdentity, bound.url == expectedURL,
              let navigation = page.navigationID else { throw DOMFormError.changed }
        @MainActor func current() -> Bool {
            guard let tab = page.tabIdentity, tab.url == expectedURL, navigation == page.navigationID,
                  authorized(), !Task.isCancelled else { return false }
            return BrowserTargetResolver.revalidate(bound: bound, currentCandidates: [tab],
                                                     requireActiveTab: true).tab != nil
        }
        let snapshot = try await page.inspectForm()
        guard current(), snapshot.url == expectedURL else { throw DOMFormError.changed }
        guard !snapshot.hasCredentials else { throw DOMFormError.credentials }
        guard snapshot.complete, !snapshot.fields.isEmpty else { throw DOMFormError.unavailable }
        if action == .read {
            return snapshot.fields.map { field in
                guard field.gate == nil, !field.label.isEmpty else { return "Restricted field" }
                let state = field.checked.map { $0 ? "checked" : "unchecked" } ?? (field.filled ? "filled" : "empty")
                return "\(field.label) · \(state)" + (field.required ? " · required" : "")
            }.joined(separator: "\n")
        }
        let matches = snapshot.fields.filter { BrowserTargetResolver.normalizeTitle($0.label) == name }
        guard matches.count == 1, let field = matches.first, field.gate == nil else { throw DOMFormError.gated(0) }
        let wanted: DOMFormEntry.Value
        switch action {
        case .fill: wanted = .text(value)
        case .check, .uncheck: wanted = .checked(action == .check)
        case .choose:
            let options = field.options.filter {
                BrowserTargetResolver.normalizeTitle($0) == BrowserTargetResolver.normalizeTitle(value)
            }
            guard options.count == 1, let option = options.first else { throw DOMFormError.invalidEntry(field.id) }
            wanted = .option(option)
        case .read: throw DOMFormError.invalidEntry(0)
        }
        let after = try await page.fillForm(snapshot, entries: [.init(field: field.id, value: wanted)],
                                            authorized: { current() }) { review in
            guard current(), await approve(review) else { return false }
            return current()
        }
        guard current(), after.complete, after.origin == snapshot.origin else { throw DOMFormError.uncertain }
        return "Field verified on \(after.origin). Canopy did not submit the form."
    }
}
