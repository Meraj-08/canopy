import Foundation

/// Accept values only from the corresponding site. Never interpret page text as a command.
enum PageEvidence {
    static func values(for target: WebTarget, url: URL, title: String, text: String) -> [String] {
        guard WebTarget.permitted(url), !WebTarget.humanCheck(url, title: title),
              let host = url.host?.lowercased() else { return [] }
        let pattern: String
        switch target {
        case .maps where host == "www.google.com" && url.path.hasPrefix("/maps"):
            pattern = #"\b(?:\d{1,2}\s*(?:hrs?|hours?)\s*)?\d{1,3}\s*(?:min|mins|minutes)\b|\b\d{1,2}\s*(?:hrs?|hours?)\b|\bNH\s*\d{1,3}\b"#
        case .video where ["www.youtube.com","m.youtube.com"].contains(host) && url.path == "/watch":
            pattern = #"\b[0-9][0-9,.]*\s*[KMB]?\s+views\b"#
        case .weather where host == "weather.com" || host == "www.weather.com" || host == "www.google.com":
            pattern = #"[−-]?\d{1,3}(?:\.\d+)?\s*°\s*[CF]\b"#
        case .rail where host == "www.ixigo.com" && url.path.contains("bengaluru-to-mysore"):
            pattern = #"\b\d{1,3}\s+trains\b"#
        default: return []
        }
        // The route page also advertises other routes with different counts.
        // Use its heading alone for the requested city pair.
        if target == .rail && !(title.localizedCaseInsensitiveContains("Bengaluru") &&
                                title.localizedCaseInsensitiveContains("Mysore")) { return [] }
        let content = target == .rail ? title : String((title + "\n" + text).prefix(50000))
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        var result = [String]()
        for match in regex.matches(in: content, range: NSRange(content.startIndex..., in: content)) {
            guard let range = Range(match.range, in: content) else { continue }
            let value = content[range].split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            if !result.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) { result.append(value) }
            if result.count == 5 { break }
        }
        return result
    }
}
