import Foundation

enum EverydayIntent: Equatable {
    case newNote, open(String), append(String), insert(String), heading, bold, checklist, tick(String)
    case select(String), rename(String, String), folder(String), move(String, String), copy(String, String), trash(String)

    static func checked(signed: String?, local: String?) -> EverydayIntent? {
        guard let signed, let local, signed.utf8.elementsEqual(local.utf8) else { return nil }
        return CommandIntentParser.everyday(signed)
    }

    var finder: Bool {
        switch self {
        case .select, .rename, .folder, .move, .copy, .trash: true
        default: false
        }
    }
}

extension CommandIntentParser {
    // Parse the user instruction. No names, content or paths come from the planner.
    static func everyday(_ request: String) -> EverydayIntent? {
        guard request.utf8.count <= 1024, !request.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        let text = request.trimmingCharacters(in: .whitespaces)
        for (prefix, finder) in [("in finder, ", true), ("finder mein ", true), ("फाइंडर में ", true),
                                 ("in notes, ", false), ("notes mein ", false), ("नोट्स में ", false)]
            where text.lowercased().hasPrefix(prefix) {
            guard let intent = everyday(String(text.dropFirst(prefix.count))), intent.finder == finder else { return nil }
            return intent
        }
        func captures(_ pattern: String) -> [String]? {
            guard let regex = try? NSRegularExpression(pattern: "^(?:" + pattern + ")$", options: .caseInsensitive),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
            return (1..<match.numberOfRanges).compactMap { index in
                guard let r = Range(match.range(at: index), in: text) else { return nil }
                let s = String(text[r])
                return s.hasPrefix("\"") && s.hasSuffix("\"") && s.count >= 2 ? String(s.dropFirst().dropLast()) : s
            }
        }
        if captures("(?:create (?:a )?)?new note|नया नोट बनाओ|naya note banao") != nil { return .newNote }
        if captures("make (?:a )?heading|शीर्षक बनाओ|heading banao") != nil { return .heading }
        if captures("make bold|बोल्ड करो|bold karo") != nil { return .bold }
        if captures("make (?:a )?checklist|चेकलिस्ट बनाओ|checklist banao") != nil { return .checklist }
        let single: [(String, (String) -> EverydayIntent)] = [
            ("open note (.+)|(.+) नोट खोलो|(.+) note kholo", EverydayIntent.open),
            ("append (.+)|अंत में (.+) जोड़ो|end mein (.+) jodo", EverydayIntent.append),
            ("insert (.+) at (?:the )?cursor|कर्सर पर (.+) लिखो|cursor par (.+) likho", EverydayIntent.insert),
            ("tick (.+)|(.+) पर टिक करो|(.+) tick karo", EverydayIntent.tick),
            ("select (.+)|(.+) चुनो|(.+) chuno", EverydayIntent.select),
            ("(?:create (?:a )?)?new folder (.+)|(.+) फ़ोल्डर बनाओ|(.+) folder banao", EverydayIntent.folder),
            ("trash (.+)|move (.+) to trash|(.+) को ट्रैश में डालो|(.+) ko trash mein dalo", EverydayIntent.trash)
        ]
        for (pattern, make) in single {
            if let arg = captures(pattern)?.first, !arg.isEmpty { return make(arg) }
        }
        let pairs: [(String, (String, String) -> EverydayIntent)] = [
            ("rename (.+) to (.+)|(.+) का नाम (.+) रखो|(.+) ka naam (.+) rakho", EverydayIntent.rename),
            ("move (.+) to (.+)|(.+) को (.+) में ले जाओ|(.+) ko (.+) mein le jao", EverydayIntent.move),
            ("copy (.+) to (.+)|(.+) को (.+) में कॉपी करो|(.+) ko (.+) mein copy karo", EverydayIntent.copy)
        ]
        for (pattern, make) in pairs {
            if let args = captures(pattern), args.count == 2 { return make(args[0], args[1]) }
        }
        return nil
    }
}
