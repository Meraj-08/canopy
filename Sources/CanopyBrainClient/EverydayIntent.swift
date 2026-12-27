import Foundation

enum EverydayIntent: Equatable {
    case newNote, open(String), append(String), insert(String), heading, bold, checklist, tick(String)
    case moveOther(String), copyOther(String)
    case style(TextEditStyle), replaceSelection(String, String)
    case select(String), rename(String, String), folder(String), move(String, String), copy(String, String), trash(String)

    init?(signed a: DesktopAction.Arguments) {
        guard !a.hasRepeat,
              [a.text, a.value, a.keys, a.target, a.app, a.position, a.button, a.expect, a.modifiers,
               a.dest_app, a.display, a.dest_display, a.canvas_op, a.points].allSatisfy({ $0 == nil }),
              [a.x, a.y, a.dx, a.dy, a.count, a.ms].allSatisfy({ $0 == nil }) else { return nil }
        for field in a.everydayFields.compactMap({ $0 }) {
            guard !field.isEmpty, field.utf8.count <= 1024,
                  field.trimmingCharacters(in: .whitespacesAndNewlines) == field,
                  !field.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        }
        guard [a.item, a.new_name, a.destination].allSatisfy({ ($0?.utf8.count ?? 0) <= 255 }) else { return nil }
        switch (a.operation, a.item, a.new_name, a.destination, a.payload) {
        case ("heading_size", nil, nil, nil, nil): self = .style(.headingSize)
        case ("italic", nil, nil, nil, nil): self = .style(.italic)
        case ("underline", nil, nil, nil, nil): self = .style(.underline)
        case ("replace_selection", let find?, nil, nil, let replacement?): self = .replaceSelection(find, replacement)
        case ("new_note", nil, nil, nil, nil): self = .newNote
        case ("open", let title?, nil, nil, nil): self = .open(title)
        case ("append", nil, nil, nil, let text?): self = .append(text)
        case ("insert", nil, nil, nil, let text?): self = .insert(text)
        case ("heading", nil, nil, nil, nil): self = .heading
        case ("bold", nil, nil, nil, nil): self = .bold
        case ("checklist", nil, nil, nil, nil): self = .checklist
        case ("tick", let item?, nil, nil, nil): self = .tick(item)
        case ("select", let item?, nil, nil, nil): self = .select(item)
        case ("rename", let item?, let name?, nil, nil): self = .rename(item, name)
        case ("new_folder", nil, let name?, nil, nil): self = .folder(name)
        case ("move", let item?, nil, let folder?, nil): self = .move(item, folder)
        case ("copy", let item?, nil, let folder?, nil): self = .copy(item, folder)
        case ("move_other", let item?, nil, nil, nil): self = .moveOther(item)
        case ("copy_other", let item?, nil, nil, nil): self = .copyOther(item)
        case ("trash", let item?, nil, nil, nil): self = .trash(item)
        default: return nil
        }
    }

    // Swift string equality normalizes Unicode. Also compare exact user-supplied bytes.
    private var literals: [Data] {
        switch self {
        case .style, .newNote, .heading, .bold, .checklist: []
        case .open(let s), .append(let s), .insert(let s), .tick(let s), .select(let s),
             .folder(let s), .moveOther(let s), .copyOther(let s), .trash(let s): [Data(s.utf8)]
        case .replaceSelection(let a, let b), .rename(let a, let b), .move(let a, let b), .copy(let a, let b): [Data(a.utf8), Data(b.utf8)]
        }
    }

    static func checked(signed: DesktopAction.Arguments, local: String?) -> EverydayIntent? {
        guard let intent = EverydayIntent(signed: signed), let local,
              let requested = CommandIntentParser.everyday(local),
              intent == requested, intent.literals == requested.literals else { return nil }
        return intent
    }

    var bundle: String {
        switch self {
        case .style, .replaceSelection: "com.apple.TextEdit"
        default: finder ? "com.apple.finder" : "com.apple.Notes"
        }
    }

    var finder: Bool {
        switch self {
        case .select, .rename, .folder, .move, .copy, .moveOther, .copyOther, .trash: true
        default: false
        }
    }
}

extension CommandIntentParser {
    // The local instruction can only veto a signed operation.
    static func everyday(_ request: String) -> EverydayIntent? {
        guard request.utf8.count <= 1024, !request.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        let text = request.trimmingCharacters(in: .whitespaces)
        for (bundle, prefixes) in [
            ("com.apple.finder", ["in finder, ", "finder mein ", "फाइंडर में "]),
            ("com.apple.Notes", ["in notes, ", "notes mein ", "नोट्स में "]),
            ("com.apple.TextEdit", ["in textedit, ", "in textedit ", "textedit mein ", "टेक्स्टएडिट में ", "textedit "])
        ] {
            if let prefix = prefixes.first(where: { text.lowercased().hasPrefix($0) }) {
                guard let intent = everyday(String(text.dropFirst(prefix.count))), intent.bundle == bundle else { return nil }
                return intent
            }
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
        let selection = "(?:(?:the )?(?:selection|selected text)|it|this)"
        if captures("(?:make )?(?:" + selection + " )?italic|italicize " + selection +
                    "|(?:(?:चयन को|इसे) )?इटैलिक करो|(?:(?:selection ko|ise) )?italic karo") != nil { return .style(.italic) }
        if captures("underline(?: " + selection + ")?|(?:(?:चयन को|इसे) )?(?:रेखांकित|अंडरलाइन) करो" +
                    "|(?:(?:selection ko|ise) )?underline karo") != nil {
            return .style(.underline)
        }
        if captures("increase (?:the )?heading size|make (?:the )?heading bigger" +
                    "|शीर्षक बड़ा करो|heading (?:badi|bada) karo|heading ka size badhao") != nil {
            return .style(.headingSize)
        }
        let literal = #"("[^"]+"|[^"]+)"#
        if let args = captures("replace \(literal) with \(literal) in (?:the )?(?:selection|selected text)" +
                               "|चयन में \(literal) को \(literal) से बदलो" +
                               "|selection mein \(literal) ko \(literal) se badlo"), args.count == 2 {
            return .replaceSelection(args[0], args[1])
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
            ("move (.+) to (?:the )?other window|(.+) को दूसरी विंडो में ले जाओ|(.+) ko (?:doosri|dusri) window mein le jao", EverydayIntent.moveOther),
            ("copy (.+) to (?:the )?other window|(.+) को दूसरी विंडो में कॉपी करो|(.+) ko (?:doosri|dusri) window mein copy karo", EverydayIntent.copyOther),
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
