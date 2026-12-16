import Foundation

enum WebTarget: String, CaseIterable, Identifiable {
    case maps = "Route"
    case music = "Music"
    case weather = "Weather"
    case video = "YouTube"
    case rail = "Trains"

    var id: String { rawValue }

    var seed: String {
        switch self {
        case .maps: "Bengaluru"
        case .music: "Royalty-free music"
        case .weather: "Bangalore weather now"
        case .video: "Varun Mayya Build What Moves India finale"
        case .rail: "Bengaluru to Mysore"
        }
    }

    var prompt: String {
        switch self {
        case .maps: "Starting point"
        case .music: "Pixabay"
        case .weather: "Weather search"
        case .video: "Channel or video"
        case .rail: "ixigo"
        }
    }

    var editable: Bool { self == .maps || self == .video || self == .weather }

    func destination(_ text: String) -> URL? {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !editable || (!query.isEmpty && query.count <= 512) else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        switch self {
        case .maps:
            components.host = "www.google.com"
            components.path = "/maps/dir/"
            components.queryItems = [
                URLQueryItem(name: "api", value: "1"),
                URLQueryItem(name: "origin", value: query),
                URLQueryItem(name: "destination", value: "Kempegowda International Airport, Bengaluru"),
                URLQueryItem(name: "travelmode", value: "driving")
            ]
        case .music:
            components.host = "pixabay.com"
            components.path = "/music/"
        case .weather:
            components.host = "www.google.com"
            components.path = "/search"
            components.queryItems = [URLQueryItem(name: "q", value: query)]
        case .video:
            components.host = "www.youtube.com"
            components.path = "/results"
            components.queryItems = [URLQueryItem(name: "search_query", value: query)]
        case .rail:
            components.host = "www.ixigo.com"
            components.path = "/by-train-rail/bengaluru-to-mysore-by-train"
        }
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    static func permitted(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host,
              !host.isEmpty, url.user == nil, url.password == nil else { return false }
        return true
    }

    static func humanCheck(_ url: URL?, title: String?) -> Bool {
        let path = url?.path.lowercased() ?? ""
        let title = title?.lowercased() ?? ""
        return path.hasPrefix("/sorry/") || path.contains("/captcha") ||
            ["verify you are human", "just a moment", "security check", "captcha", "unusual traffic"]
                .contains { title.contains($0) }
    }
}
