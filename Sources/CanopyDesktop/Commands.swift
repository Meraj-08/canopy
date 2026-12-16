import Foundation
import CoreGraphics

public enum Placement: String, Sendable, CaseIterable {
    case left, right, center, maximize

    public func frame(in work: CGRect) -> CGRect {
        let half = floor(work.width / 2)
        switch self {
        case .left: return CGRect(x: work.minX, y: work.minY, width: half, height: work.height)
        case .right: return CGRect(x: work.minX + half, y: work.minY, width: work.width - half, height: work.height)
        case .center: return work.insetBy(dx: floor(work.width / 8), dy: floor(work.height / 8))
        case .maximize: return work
        }
    }
}

public enum MacApp: String, CaseIterable, Sendable {
    case calculator = "Calculator", textEdit = "TextEdit", preview = "Preview", safari = "Safari"
    case finder = "Finder", notes = "Notes", chrome = "Google Chrome", calendar = "Calendar"
    case photos = "Photos", maps = "Maps", chess = "Chess", clock = "Clock", music = "Music"

    var aliases: [String] {
        let other: [MacApp: [String]] = [
            .calculator: ["कैलकुलेटर","कैलकुलेटर ऐप","कैलक्युलेटर","कैल्कुलेटर","कैलकुलेटर्स"],
            .textEdit: ["text edit","टेक्स्ट एडिट","टेक्स्टएडिट"], .preview: ["प्रीव्यू"],
            .safari: ["सफारी"], .finder: ["फाइंडर"], .notes: ["नोट्स"], .chrome: ["chrome","क्रोम","गूगल क्रोम"],
            .calendar: ["कैलेंडर"], .photos: ["फोटोज","फोटो"], .maps: ["मैप्स"], .chess: ["शतरंज"],
            .clock: ["घड़ी"], .music: ["म्यूजिक"]
        ]
        return [rawValue.lowercased()] + (other[self] ?? [])
    }

    var bundle: String {
        switch self {
        case .calculator: "com.apple.calculator"
        case .chrome: "com.google.Chrome"
        case .calendar: "com.apple.iCal"
        case .finder: "com.apple.finder"
        case .clock: "com.apple.clock"
        case .music: "com.apple.Music"
        default: "com.apple." + rawValue
        }
    }
}

public enum Intent: Sendable, Equatable {
    case open(MacApp, Placement?)
    case game, poster

    public var summary: String {
        switch self {
        case .open(let app, let side): "Open " + app.rawValue + (side.map { " · " + $0.rawValue } ?? "")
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
            if ["play rock paper scissors","rock paper scissors","play a game","गेम खेलो","गेम खोलो"].contains(phrase) {
                return .game
            }
            if ["create a poster","make a poster","create a superhero poster","open poster studio","पोस्टर बनाओ","पोस्टर बनाइए"].contains(phrase) {
                return .poster
            }
            let directions: [(Placement, [String])] = [
                (.left, ["left","on the left","to the left","to the left half","बाईं तरफ","बाएँ","बाएं","लेफ्ट","left side"]),
                (.right, ["right","on the right","to the right","to the right half","दाईं तरफ","दाएँ","दाएं","राइट","right side"]),
                (.center, ["center","in the center","to the center","बीच में"]),
                (.maximize, ["maximize","full screen","बड़ा"])
            ]
            for app in MacApp.allCases {
                let names = app.aliases + (app == last ? ["it","that","that one","इसे","इसको"] : [])
                for name in names {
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
