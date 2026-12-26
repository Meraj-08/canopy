import Foundation
import CoreGraphics

public enum Placement: String, Sendable, CaseIterable {
    case left, right, center, maximize
    case topLeft = "top left", topRight = "top right", bottomLeft = "bottom left", bottomRight = "bottom right"

    public func frame(in work: CGRect) -> CGRect {
        let half = floor(work.width / 2)
        switch self {
        case .left: return CGRect(x: work.minX, y: work.minY, width: half, height: work.height)
        case .right: return CGRect(x: work.minX + half, y: work.minY, width: work.width - half, height: work.height)
        case .center: return work.insetBy(dx: floor(work.width / 8), dy: floor(work.height / 8))
        case .maximize: return work
        case .topLeft, .topRight, .bottomLeft, .bottomRight:
            // Coordinates are in Accessibility space, with the origin at the top left.
            let top = self == .topLeft || self == .topRight
            let left = self == .topLeft || self == .bottomLeft
            let row = floor(work.height / 2)
            return CGRect(x: work.minX + (left ? 0 : half), y: work.minY + (top ? 0 : row),
                          width: left ? half : work.width - half, height: top ? row : work.height - row)
        }
    }
}

public enum MacApp: String, CaseIterable, Sendable {
    case calculator = "Calculator", textEdit = "TextEdit", preview = "Preview", safari = "Safari"
    case mail = "Mail", numbers = "Numbers", excel = "Microsoft Excel"
    case finder = "Finder", notes = "Notes", chrome = "Google Chrome", calendar = "Calendar"
    case photos = "Photos", maps = "Maps", chess = "Chess", clock = "Clock", music = "Music"

    case freeform = "Freeform", booth = "Photo Booth", photoshop = "Photoshop", chatGPT = "ChatGPT"

    var aliases: [String] {
        let other: [MacApp: [String]] = [
            .freeform: ["फ्रीफॉर्म"], .booth: ["photobooth","फोटो बूथ"], .photoshop: ["adobe photoshop","फोटोशॉप"],
            .chatGPT: ["chat gpt","चैटजीपीटी"], .calculator: ["कैलकुलेटर","कैलकुलेटर ऐप","कैलक्युलेटर","कैल्कुलेटर","कैलकुलेटर्स"],
            .textEdit: ["text edit","टेक्स्ट एडिट","टेक्स्टएडिट"], .preview: ["प्रीव्यू"],
            .safari: ["सफारी"], .finder: ["फाइंडर"], .notes: ["नोट्स"], .chrome: ["chrome","क्रोम","गूगल क्रोम"],
            .calendar: ["कैलेंडर"], .photos: ["फोटोज","फोटो"], .maps: ["मैप्स"], .chess: ["शतरंज"],
            .excel: ["excel"], .clock: ["घड़ी"], .music: ["म्यूजिक"]
        ]
        return [rawValue.lowercased()] + (other[self] ?? [])
    }

    public var bundle: String {
        switch self {
        case .freeform: "com.apple.freeform"
        case .booth: "com.apple.PhotoBooth"
        case .chatGPT: "com.openai.codex"
        case .photoshop: "com.adobe.Photoshop"
        case .calculator: "com.apple.calculator"
        case .chrome: "com.google.Chrome"
        case .calendar: "com.apple.iCal"
        case .finder: "com.apple.finder"
        case .mail: "com.apple.mail"
        case .clock: "com.apple.clock"
        case .music: "com.apple.Music"
        case .numbers: "com.apple.iWork.Numbers"
        case .excel: "com.microsoft.Excel"
        default: "com.apple." + rawValue
        }
    }
}

public enum Intent: Sendable, Equatable {
    case open(MacApp, Placement?)
    case game, poster, browser
    case minimize(MacApp)
    case inspect(MacApp)
    case trains, weather(String), route(String), video(String)
    case draft(String), saveResult
    case read(MacApp), pdf(String), savePDF
    case native(MacApp, ControlOperation, String)

    public var summary: String {
        switch self {
        case .open(let app, let side): "Open " + app.rawValue + (side.map { " · " + $0.rawValue } ?? "")
        case .inspect(let app): "Read the front window size and position of " + app.rawValue
        case .minimize(let app): "Minimize focused window of " + app.rawValue
        case .browser: "Open browser workspace"
        case .trains: "Read Bengaluru to Mysore train count on ixigo"
        case .weather(let city): "Read temperatures on Google · " + city
        case .route(let origin): "Read Bengaluru airport route on Maps from " + origin
        case .video(let query): "Search YouTube for " + query
        case .draft(let body): "Create a new TextEdit file · " + body
        case .saveResult: "Save the preceding result to a new TextEdit file"
        case .read(let app): "Read a visible excerpt from " + app.rawValue + " locally"
        case .pdf(let text): "Create a PDF and open Preview · " + text
        case .savePDF: "Export the preceding result to a new PDF and open Preview"
        case .native(let app, let operation, let label):
            switch operation {
            case .search(let query): "Set " + app.rawValue + " search field to " + query
            case .press: "Press " + label + " in " + app.rawValue
            case .scrollDown: "Scroll down in " + app.rawValue
            case .scrollUp: "Scroll up in " + app.rawValue
            }
        case .game: "Rock paper scissors"
        case .poster: "Poster studio"
        }
    }
}

public enum CommandError: LocalizedError {
    case unsupported, ambiguous
    public var errorDescription: String? {
        switch self {
        case .unsupported: "Unsupported request. Try Open Calculator or Move TextEdit left."
        case .ambiguous: "Name the app first, for example Move TextEdit right."
        }
    }
}

public enum Commands {
    public static func parse(_ input: String, previous: MacApp? = nil) throws -> [Intent] {
        if let goals = try workflow(input) { return goals }
        var cleaned = input.lowercased().components(separatedBy: CharacterSet(charactersIn: ",.!?।-"))
            .joined(separator: " ").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        for join in [" and then ", " and ", " then ", " और फिर ", " और ", " फिर ", " aur "] {
            cleaned = cleaned.replacingOccurrences(of: join, with: "|")
        }
        let pieces = cleaned.components(separatedBy: "|")
        guard (1...5).contains(pieces.count) else { throw CommandError.unsupported }
        var last = previous
        return try pieces.map { piece in
            let phrase = piece.hasPrefix("please ") ? String(piece.dropFirst(7)) : piece
            if ["open browser workspace","open web workspace","web workspace","ब्राउज़र खोलो"].contains(phrase) {
                last = nil
                return .browser
            }
            if ["play rock paper scissors","rock paper scissors","play a game","गेम खेलो","गेम खोलो"].contains(phrase) {
                last = nil
                return .game
            }
            if ["create a poster","make a poster","create a superhero poster","open poster studio","पोस्टर बनाओ","पोस्टर बनाइए"].contains(phrase) {
                last = nil
                return .poster
            }
            let directions: [(Placement, [String])] = [
                (.topLeft, ["top left","to the top left","ऊपर बाएं"]),
                (.topRight, ["top right","to the top right","ऊपर दाएं"]),
                (.bottomLeft, ["bottom left","to the bottom left","नीचे बाएं"]),
                (.bottomRight, ["bottom right","to the bottom right","नीचे दाएं"]),
                (.left, ["left","on the left","to the left","to the left half","बाईं तरफ","बाएँ","बाएं","लेफ्ट","left side"]),
                (.right, ["right","on the right","to the right","to the right half","दाईं तरफ","दाएँ","दाएं","राइट","right side"]),
                (.center, ["center","in the center","to the center","बीच में"]),
                (.maximize, ["maximize","full screen","बड़ा"])
            ]
            for app in MacApp.allCases {
                let names = app.aliases + (app == last ? ["it","that","that one","इसे","इसको"] : [])
                for name in names {
                    if phrase == "inspect " + name || phrase == name + " की विंडो देखो" {
                        last = app
                        return .inspect(app)
                    }
                    if phrase == "minimize " + name || phrase == "minimise " + name || phrase == name + " छोटा करो" {
                        last = app
                        return .minimize(app)
                    }
                    if ["open ","launch ","show ","switch to "].contains(where: { phrase == $0 + name }) ||
                        [" खोलो"," खोलें"," खोलिए"," खोलिये"," खोल दो"," चालू करो"," khol do"," kholo"].contains(where: { phrase == name + $0 }) {
                        last = app
                        return .open(app, nil)
                    }
                    if phrase == "maximize " + name || phrase == "center " + name {
                        last = app
                        return .open(app, phrase.hasPrefix("center") ? .center : .maximize)
                    }
                    for (side, labels) in directions {
                        for label in labels where phrase.hasSuffix(label) || phrase.contains(" " + label + " ") {
                            if ["move ","open ","put ","snap ",""].contains(where: { phrase == $0 + name + " " + label }) ||
                                [" रखो"," करो"," ले जाओ"," खोलो"," karo"].contains(where: {
                                    phrase == name + " को " + label + $0 || phrase == name + " " + label + $0
                                }) {
                                last = app
                                return .open(app, side)
                            }
                        }
                    }
                }
            }
            if phrase.hasPrefix("move it ") && last == nil { throw CommandError.ambiguous }
            throw CommandError.unsupported
        }
    }
}

extension Commands {
    // Free text stays opaque. Only web lookups support the explicit handoff suffix.
    private static func workflow(_ input: String) throws -> [Intent]? {
        var phrase = input.trimmingCharacters(in: .whitespacesAndNewlines)
        func argument(_ prefix: String, limit: Int) throws -> String? {
            guard let range = phrase.range(of: prefix, options: [.anchored, .caseInsensitive]) else { return nil }
            let value = phrase[range.upperBound...].trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty, value.utf8.count <= limit,
                  value.rangeOfCharacter(from: .controlCharacters) == nil else { throw CommandError.unsupported }
            return value
        }
        for prefix in ["Create PDF:", "पीडीएफ बनाओ "] {
            if let body = try argument(prefix, limit: 65536) { return [.pdf(body)] }
        }
        for prefix in ["Draft in TextEdit:", "टेक्स्ट एडिट में लिखो "] {
            if let body = try argument(prefix, limit: 65536) { return [.draft(body)] }
        }
        for app in MacApp.allCases {
            for name in app.aliases {
                if let query = try argument("Search " + name + " for ", limit: 512) {
                    return [.native(app, .search(query), "")]
                }
                if WindowReader.supports(app) {
                    if phrase.lowercased() == "read " + name || phrase.lowercased() == name + " पढ़ो" {
                        return [.read(app)]
                    }
                }
                switch phrase.lowercased() {
                case "scroll down in " + name: return [.native(app, .scrollDown, "")]
                case "scroll up in " + name: return [.native(app, .scrollUp, "")]
                case "press back in " + name: return [.native(app, .press, "Back")]
                case "press forward in " + name: return [.native(app, .press, "Forward")]
                default: break
                }
            }
        }
        var tail = [Intent]()
        let suffixes: [(String, Intent)] = [
            (" then save result to TextEdit", .saveResult), (" फिर टेक्स्ट एडिट में सेव करो", .saveResult),
            (" then save result as PDF", .savePDF), (" फिर पीडीएफ में सेव करो", .savePDF)
        ]
        for (suffix, save) in suffixes {
            if let range = phrase.range(of: suffix, options: [.caseInsensitive, .backwards, .anchored]) {
                phrase.removeSubrange(range)
                tail = [save]
                break
            }
        }
        if ["find trains from bengaluru to mysore","find trains from bangalore to mysore",
            "बेंगलुरु से मैसूर की ट्रेन खोजो"].contains(phrase.lowercased()) { return [.trains] + tail }
        if let city = try argument("Weather in ", limit: 450) { return [.weather(city)] + tail }
        if let origin = try argument("Bengaluru airport route from ", limit: 450) { return [.route(origin)] + tail }
        if let query = try argument("Search YouTube for ", limit: 450) { return [.video(query)] + tail }
        if !tail.isEmpty { throw CommandError.unsupported }
        return nil
    }
}
