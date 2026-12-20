import WebKit

enum VideoError: String, Error, LocalizedError {
    case invalidTitle = "Enter the full video title."
    case absent = "No visible result matches that title."
    case ambiguous = "Multiple results match. Choose one manually."
    case stale = "Results changed. Check the title again."
    case unsafe = "Canopy can only open a regular YouTube watch link."
    case mismatch = "Could not verify the video ID and title."
    case challenge = "Complete the human check before continuing."
    var errorDescription: String? { rawValue }
}

struct VideoPreview: Equatable {
    let id = UUID()
    let navigationID: UUID
    let match: VideoResult
}

/// Read links in an isolated content world. Page data never becomes JavaScript,
/// a selector, a click event, or a command. Only a validated GET is possible.
struct VideoResult: Equatable {
    let source: URL
    let title: String
    let destination: URL

    static func normalize(_ title: String) -> String {
        title.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .precomposedStringWithCanonicalMapping.lowercased()
    }

    static func watchURL(_ href: String) -> URL? {
        // Check the literal authority and path before Foundation normalizes them.
        guard href.hasPrefix("https://www.youtube.com/watch?"),
              let url = URL(string: href, encodingInvalidCharacters: false), WebTarget.permitted(url),
              url.host == "www.youtube.com", url.port == nil, url.path == "/watch",
              let params = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              params.filter({ $0.name == "v" }).count == 1,
              let id = params.first(where: { $0.name == "v" })?.value, id.utf8.count == 11,
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
        else { return nil }
        // Discard list, tracking, autoplay and other parameters.
        return URL(string: "https://www.youtube.com/watch?v=" + id)
    }

    private struct Snapshot: Decodable {
        let url: String
        let title: String
        let challenge: Bool
        let overflow: Bool
        let links: [[String]]
    }

    @MainActor private static func snapshot(_ view: WKWebView) async throws -> Snapshot {
        let script = #"""
        (() => {
          const visible = e => {
            if (e.closest('[inert],[aria-hidden="true"]') ||
                !Array.from(e.getClientRects()).some(r => r.width > 0 && r.height > 0)) return false;
            for (let node = e; node; node = node.parentElement) {
              const style = getComputedStyle(node);
              if (style.visibility !== 'visible' || style.opacity === '0') return false;
            }
            return true;
          };
          const body = (document.body?.innerText ?? '').slice(0, 8000);
          const challenge = /verify (that )?you are (a )?human|unusual traffic from|confirm you.re not a bot/i.test(body)
            || Array.from(document.querySelectorAll('iframe[src*="captcha"],iframe[src*="challenges.cloudflare.com"],.g-recaptcha,#challenge-form')).some(visible);
          const links = [];
          const anchors = document.querySelectorAll('a[href]');
          if (!challenge && anchors.length <= 2000) {
            for (const e of anchors) {
              if (!visible(e)) continue;
              const text = e.innerText.trim();
              if (!text || text.length > 512) continue;
              // e.href alone would hide a normalized host, port or dot segment.
              // Keep rejected links in the match count so duplicates stay ambiguous.
              const raw = e.getAttribute('href');
              const original = raw.startsWith('/watch?') ? 'https://www.youtube.com' + raw : raw;
              links.push([text, original.length <= 4096 && original === e.href ? original : '']);
            }
          }
          return JSON.stringify({url: location.href, title: document.title,
                                 overflow: anchors.length > 2000, challenge, links});
        })()
        """#
        guard let before = view.url, !view.isLoading else { throw VideoError.stale }
        let string: String = try await withCheckedThrowingContinuation { continuation in
            view.evaluateJavaScript(script, in: nil, in: .defaultClient) { result in
                guard case .success(let value) = result, let string = value as? String else {
                    continuation.resume(throwing: VideoError.stale)
                    return
                }
                continuation.resume(returning: string)
            }
        }
        guard let state = try? JSONDecoder().decode(Snapshot.self, from: Data(string.utf8)),
              view.url == before, !view.isLoading, URL(string: state.url) == before else { throw VideoError.stale }
        if state.challenge || WebTarget.humanCheck(before, title: state.title) { throw VideoError.challenge }
        return state
    }

    @MainActor static func find(in view: WKWebView, query: String, title: String) async throws -> VideoResult {
        let needle = normalize(title)
        guard !needle.isEmpty, title.utf16.count <= 512 else { throw VideoError.invalidTitle }
        guard let url = view.url, WebJob.video(query).accepts(url) else { throw VideoError.stale }
        let state = try await snapshot(view)
        guard !state.overflow else { throw VideoError.ambiguous }
        let links = state.links.filter { $0.count == 2 && normalize($0[0]) == needle }
        guard let first = links.first else { throw VideoError.absent }
        guard links.count == 1 else { throw VideoError.ambiguous }
        guard let destination = watchURL(first[1]) else { throw VideoError.unsafe }
        return VideoResult(source: url, title: needle, destination: destination)
    }

    @MainActor func verify(in view: WKWebView) async throws {
        guard view.url == destination else { throw VideoError.mismatch }
        let state = try await Self.snapshot(view)
        let suffix = " - YouTube"
        let name = state.title.hasSuffix(suffix) ? String(state.title.dropLast(suffix.count)) : state.title
        guard Self.normalize(name) == title else { throw VideoError.mismatch }
    }
}
