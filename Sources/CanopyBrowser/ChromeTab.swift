import Foundation

/// Narrow grammar for a user-authored request. No model, page text or action
/// fallback participates in this route.
struct ChromeRequest: Codable, Equatable {
    enum Action: String, Codable { case read, scroll, follow }
    let action: Action
    let label: String?

    init?(_ input: BrowserUserInput) {
        let raw = input.rawText
        guard BrowserControlPolicy.safeUserText(raw, maxLength: 200) else { return nil }
        let text = raw.trimmingCharacters(in: .whitespaces)
        if text.wholeMatch(of: /(?i)(?:please )?read (?:this |the )?(?:page|tab)(?: in chrome)?/) != nil {
            action = .read
            label = nil
            return
        }
        guard let match = text.wholeMatch(of: /(?i)(?:please )?(scroll to|follow(?: the)? link|open(?: the)? link) "([^"]+)"(?: in chrome)?/),
              match.2.count <= 100 else { return nil }
        let name = String(match.2)
        guard name == name.split(whereSeparator: \.isWhitespace).joined(separator: " "),
              !name.isEmpty, Self.safeTarget(name) else { return nil }
        action = match.1.lowercased() == "scroll to" ? .scroll : .follow
        label = name
    }

    private static func safeTarget(_ value: String) -> Bool {
        BrowserControlPolicy.safeUserText(value) &&
        !BrowserControlPolicy.isCredentialText([value]) &&
        !BrowserControlPolicy.isRiskyControl(label: value, hints: [], isSubmit: false) &&
        BrowserControlPolicy.normalizeForRisk(value).range(of: #"(?i)\b(?:account|activate|cancel|accept|agree|consent|join|order|download|install|reset|revoke|execute|redeem|register|verify|auth|oauth|billing|admin|settings|session|private|secret|token|key)\b"#,
                    options: .regularExpression) == nil
    }

    static func address(_ raw: String, destination: Bool = false) -> URL? {
        guard raw.utf8.count <= 512,
              raw.wholeMatch(of: /https:\/\/[a-z0-9.-]+\/[a-zA-Z0-9\/_-]*/) != nil,
              let url = URL(string: raw, encodingInvalidCharacters: false), url.absoluteString == raw,
              let host = url.host, host.contains("."), !host.contains(".."), !host.hasSuffix("."),
              let suffix = host.split(separator: ".").last, suffix.allSatisfy(\.isLetter),
              !["local", "localhost", "internal"].contains(suffix), !raw.contains("xn--"),
              BrowserControlPolicy.permits(url, fixtureOrigin: nil), safeTarget(raw),
              !destination || url.path.wholeMatch(of: /\/(?:docs|help|guide|guides|learn|wiki)\/[a-zA-Z0-9\/_-]+/) != nil
        else { return nil }
        return url
    }
}

/// The browser supplies profile isolation through a single popup's native
/// port. IDs are scoped to that connection, never looked up in another profile.
struct ChromeBinding: Codable, Equatable {
    let window: Int
    let tab: Int
    let document: String?
    let url: String
    let destination: String?

    // Treat the browser's document token as opaque, including casing.
    private var validDocument: Bool {
        guard let document else { return false }
        return document.wholeMatch(of: /[a-fA-F0-9]{32}/) != nil || UUID(uuidString: document) != nil
    }

    func permits(_ request: ChromeRequest) -> Bool {
        guard window > 0, tab > 0, validDocument,
              let source = ChromeRequest.address(url) else { return false }
        if request.action != .follow { return destination == nil }
        guard let destination, destination != url,
              let target = ChromeRequest.address(destination, destination: true) else { return false }
        return BrowserControlPolicy.sameOrigin(source, target)
    }

    func verifies(_ result: Self) -> Bool {
        guard let destination else { return self == result }
        return result.window == window && result.tab == tab && result.url == destination &&
            result.destination == nil && result.validDocument && result.document != document
    }
}

@MainActor
final class ChromeExchange {
    struct Message: Codable {
        let phase: String
        var code: String?
        var binding: ChromeBinding?
        var ticket: String?
        var excerpt: String?
    }

    struct Reply: Codable {
        let phase: String
        var request: ChromeRequest?
        var ticket: String?
    }

    private enum State {
        case pairing, inspecting(ChromeBinding), reviewing(ChromeBinding, String), sent(ChromeBinding), closed
    }

    private var state = State.pairing
    private let request: ChromeRequest
    private let authorized: @MainActor () -> Bool
    let code: String
    let expires = ContinuousClock.now.advanced(by: .seconds(90))
    private(set) var outcome: String?
    private(set) var dispatched = false

    init(request: ChromeRequest, authorized: @escaping @MainActor () -> Bool) {
        self.request = request
        self.authorized = authorized
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        code = String((0..<12).map { _ in alphabet.randomElement()! })
    }

    func stop() { state = .closed }

    /// Every frame advances once or consumes the exchange, including malformed
    /// or out-of-order replies. The caller sends synchronously on the main actor.
    func receive(_ message: Message, now: ContinuousClock.Instant = .now) -> Reply? {
        let previous = state
        state = .closed
        guard now < expires, authorized(), !Task.isCancelled else { return nil }
        switch (previous, message.phase) {
        case (.pairing, "pair") where message.code == code:
            guard let initial = message.binding, initial.window > 0, initial.tab > 0,
                  initial.document == nil, initial.destination == nil,
                  ChromeRequest.address(initial.url) != nil else { return nil }
            state = .inspecting(initial)
            return Reply(phase: "inspect", request: request)
        case let (.inspecting(initial), "prepare"):
            guard let binding = message.binding, binding.window == initial.window, binding.tab == initial.tab,
                  binding.url == initial.url, binding.permits(request) else { return nil }
            let ticket = UUID().uuidString
            state = .reviewing(binding, ticket)
            return Reply(phase: "review", ticket: ticket)
        case let (.reviewing(binding, ticket), "approve"):
            guard message.ticket == ticket, message.binding == binding, binding.permits(request),
                  authorized(), ContinuousClock.now < expires else { return nil }
            dispatched = true
            state = .sent(binding)
            return Reply(phase: "dispatch")
        case let (.sent(binding), "result"):
            guard let result = message.binding, binding.verifies(result) else { return nil }
            let source = "Chrome · Window \(result.window) · Tab \(result.tab)\n\(result.url)"
            switch request.action {
            case .read:
                guard let excerpt = message.excerpt, !excerpt.isEmpty,
                      BrowserControlPolicy.safeUserText(excerpt),
                      !BrowserControlPolicy.isCredentialText([excerpt]) else { return nil }
                outcome = source + "\nPage text (untrusted)\n" + BrowserControlPolicy.sanitizeUntrustedExcerpt(excerpt)
            case .scroll: outcome = source + "\nHeading in view."
            case .follow: outcome = source + "\nDestination verified."
            }
            return Reply(phase: "done")
        default: return nil
        }
    }
}
