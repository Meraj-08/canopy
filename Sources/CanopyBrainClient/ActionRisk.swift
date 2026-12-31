import Foundation

/// The native, final risk decision for one input. It reads only facts taken
/// from Accessibility on this Mac. Nothing a planner writes is an argument
/// here, so model text can never lower a result. Unknown means ask.
enum ActionRisk: Equatable, Sendable {
    case run
    case ask(String)
    case refuse(String)

    private var rank: Int {
        switch self {
        case .run: 0
        case .ask: 1
        case .refuse: 2
        }
    }

    /// Combine two opinions. The stricter one always wins.
    func raised(to other: Self) -> Self { other.rank > rank ? other : self }

    var asks: Bool { if case .ask = self { true } else { false } }
}

/// What the Mac reports about one control. Labels are untrusted text: they
/// can raise the risk from any attribute, but only the visible title or
/// description can match a known reversible action.
struct RiskControl: Equatable, Sendable {
    enum Surface: Equatable, Sendable { case window, dialog, menu }

    var role: String
    var subrole = ""
    /// Title, or description when there is no title.
    var label = ""
    /// Every other readable name: description, help and identifier.
    var hints: [String] = []
    var bundle = ""
    var surface = Surface.window
    var web = false
    var isDefault = false
    var userOnlyDialog = false
    var secure = false
    /// A credential or privacy word on a control that takes no text.
    var sensitiveWord = false
    var url: String?
    /// The address of the page that holds this control.
    var page: String?
    var frameSite = WebFrameSite([])
    var form = Form.unknown
    /// Native structure shows that a press only selects a tab or opens a section.
    var proven = false

    var isSearchField: Bool {
        role == "AXSearchField" || subrole == "AXSearchField"
    }

    var isNativeWindowTab: Bool {
        proven && !web && surface == .window &&
            (role == "AXTab" || (role == "AXRadioButton" && subrole == "AXTabButton"))
    }

    /// An editable field: the executor only gives it the keyboard focus.
    var focusOnly = false
    /// The pop-up button a choice belongs to.
    var choiceOf = ""
    /// An internal name. It can raise a risk but does not name a field for a person.
    var identifier = ""

    /// Where a page button sits. Pages do not always publish their forms.
    enum Form: Equatable, Sendable {
        case unknown
        /// No published form up to the page, and no input control near the button.
        /// A page can still submit a form it does not publish.
        case outside
        case inside
        /// A published search landmark with one text field and one button.
        case search
    }
    /// The item sits in the app's own menu bar, below this heading.
    var menuBar: String?
    /// The submenus between that heading and the item, outermost first.
    var menuParents: [String] = []
    /// The item is a choice inside a pop-up button.
    var isChoice = false
}

extension ActionRisk {
    // MARK: - Untrusted label text

    /// Compatibility forms, case, accents, nukta and invisible characters do
    /// not change the meaning of a label, so they must not change its risk.
    static func normalized(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.decomposedStringWithCompatibilityMapping.unicodeScalars {
            switch scalar.value {
            case 0x0300...0x036F, 0x093C: continue
            case 0x0901: out.append("\u{0902}")
            default:
                if scalar.properties.generalCategory == .format || scalar.properties.isDefaultIgnorableCodePoint { continue }
                out.append(scalar)
            }
        }
        return String(out).lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func isWord(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .nonspacingMark, .spacingMark: true
        default: false
        }
    }

    /// Words of a label. "deleteButton" yields delete and button as well.
    static func words(_ text: String) -> [String] {
        wordSequences(text).flatMap { $0 }
    }

    // Phrase checks must not join the end of one spelling to the start of another.
    private static func wordSequences(_ text: String) -> [[String]] {
        var spaced = ""
        var previous: Character?
        for character in text {
            if let previous, previous.isLowercase, character.isUppercase { spaced.append(" ") }
            spaced.append(character)
            previous = character
        }
        func split(_ value: String) -> [String] {
            normalized(value).unicodeScalars.split { !isWord($0) }.map { String(String.UnicodeScalarView($0)) }
        }
        let plain = split(text), camel = split(spaced)
        return plain == camel ? [plain] : [plain, camel]
    }

    /// Lookalike letters, hidden characters and spaced-out words can disguise
    /// a label. Never treat one as recognized.
    static func disguised(_ text: String) -> Bool {
        func script(_ value: UInt32) -> Int? {
            switch value {
            case 0x41...0x5A, 0x61...0x7A, 0xC0...0x24F, 0x1E00...0x1EFF: 0
            case 0x900...0x97F: 1
            case 0x370...0x3FF, 0x1F00...0x1FFF: 2
            case 0x400...0x52F: 3
            default: nil
            }
        }
        let compatible = text.precomposedStringWithCompatibilityMapping
        let hindi = compatible.unicodeScalars.contains { script($0.value) == 1 }
        for scalar in text.unicodeScalars {
            if scalar.properties.generalCategory == .control { return true }
            guard scalar.properties.generalCategory == .format || scalar.properties.isDefaultIgnorableCodePoint else { continue }
            // Joiners are ordinary spelling in Devanagari. Emoji use a variation selector.
            if (scalar.value == 0x200C || scalar.value == 0x200D) && hindi || scalar.value == 0xFE0F { continue }
            return true
        }
        var single = 0
        for word in compatible.unicodeScalars.split(whereSeparator: { !isWord($0) }) {
            var scripts = Set<Int>()
            for scalar in word {
                if let known = script(scalar.value) { scripts.insert(known) }
                else if scalar.properties.isAlphabetic { return true } // A script these rules cannot read.
            }
            if scripts.count > 1 || scripts.contains(2) || scripts.contains(3) { return true }
            single = word.count == 1 && word.first?.properties.isAlphabetic == true ? single + 1 : 0
            if single >= 3 { return true }
        }
        return false
    }

    private struct Danger {
        let reason: String
        var category: ActionConfirmation.Category = .other
        var exact: Set<String> = []
        var stems: [String] = []

        func matches(_ word: String) -> Bool {
            // Scalars, not characters: a Devanagari vowel sign joins the last
            // letter of the stem, so a character prefix would never match.
            exact.contains(word) || stems.contains { word.unicodeScalars.starts(with: $0.unicodeScalars) }
        }
    }

    // English, Hindi and Hinglish. A missing word is still safe for buttons,
    // because unknown button labels ask. The list matters most for links,
    // checkboxes, menus and the Show/Hide rule.
    private static let dangers: [Danger] = [
        Danger(reason: "This may delete or discard something.", category: .delete,
               exact: ["trash", "bin", "clear", "discard", "reset", "wipe", "format", "empty", "cut", "band", "bandh",
                       "revert", "overwrite", "replace", "archive", "end", "leave", "unlink", "unpair",
                       "dilit", "saaf", "khatam", "gayab", "डिलिट", "रद", "खत्म"],
               stems: ["deactiv", "disconnect", "delet", "remov", "eras", "destroy", "purg", "terminat", "eliminar", "borrar", "supprim",
                       "effacer", "loschen", "excluir", "apagar", "hata", "mita", "nikal", "khali", "radd", "cancel", "uda",
                       "हटा", "मिटा", "डिलीट", "निकाल", "खाली", "रद्द", "बंद", "बन्द", "रीसेट", "साफ", "उड़ा", "उडा"]),
        Danger(reason: "This may spend or move money.", category: .pay,
               exact: ["pay", "pays", "paid", "paypal", "payment", "payments", "paytm", "gpay", "phonepe",
                       "buy", "order", "orders", "donate", "upi", "wire", "bid", "tip", "rent", "invest",
                       "pagar", "comprar", "payer", "acheter", "kaufen", "bezahlen",
                       "paisa", "paise", "rupay", "rupee", "rupees", "daan", "chanda", "kharcha", "kiraya",
                       "पे", "पेटीएम", "पैसा", "पैसे", "यूपीआई", "रुपया", "रुपये", "रुपए", "रूपये", "किराया"],
               stems: ["purchas", "checkout", "transfer", "refund", "withdraw", "subscri", "unsubscri", "book",
                       "kharid", "khareed", "bhugtan", "bhugtaan", "jama", "chuka", "bech",
                       "भुगतान", "भुक्तान", "पेमेंट", "खरीद", "ऑर्डर", "आर्डर", "ट्रांसफर", "स्थानांतर",
                       "जमा", "सदस्यता", "दान", "चुका", "बेच"]),
        Danger(reason: "This may send or publish something.", category: .send,
               exact: ["send", "sends", "sending", "resend", "post", "posts", "tweet", "reply", "share", "forward",
                       "fwd", "call", "dial", "apply", "invite", "react", "vote", "report", "enviar", "envoyer",
                       "senden", "jawab", "prakashit",
                       "सेंड", "सेण्ड", "कॉल", "ट्वीट", "रिप्लाई", "रीप्लाई", "फॉरवर्ड", "ब्रॉडकास्ट"],
               stems: ["submit", "publish", "upload", "broadcast", "announc", "bhej", "sajha", "saajha",
                       "भेज", "पोस्ट", "शेयर", "साझा", "प्रकाशित", "सबमिट", "अपलोड", "जवाब", "रिपोर्ट"]),
        Danger(reason: "This may change who can see or hear something.",
               exact: ["public", "everyone", "anyone", "location", "visible", "visibility", "unmute", "follow",
                       "unfollow", "notify", "commit", "push", "sabko", "सबको"],
               stems: ["लोकेशन", "सार्वजनिक", "sarvajanik"]),
        Danger(reason: "This may give access or change an account.",
               exact: ["allow", "grant", "revoke", "trust", "agree", "consent", "login", "logout", "signin",
                       "signout", "signup", "password", "passwd", "passwrd", "pswrd", "pswd", "pasword",
                       "passphrase", "passcode", "pascode", "passkey", "pin", "otp", "cvv", "cvc", "secret",
                       "token", "key", "keys", "credential", "credentials", "pwd", "aadhaar", "aadhar",
                       "kunji", "kunjee", "gupt", "chabi", "chaabi",
                       "block", "unblock", "ban", "deny", "enable", "disable", "unlock", "admin",
                       "private", "protected", "secure", "incognito", "permission", "permissions",
                       "ओटीपी", "पिन", "पासकोड", "पासकी", "सीक्रेट", "टोकन", "गुप्त", "कुंजी", "चाबी", "आधार"],
               stems: ["authori", "authenti", "approv", "accept", "verif", "anumati", "manzoor", "manjoor", "sweekar",
                       "swikar", "sahmat", "पासवर्ड", "अनुमति", "स्वीकार", "सहमत", "मंजूर", "लॉग", "साइन",
                       "क्रेडेंशियल", "वेरिफिकेशन"]),
        Danger(reason: "This may change software or stop something.",
               exact: ["quit", "restart", "shutdown", "sleep", "eject", "kill", "execute", "sudo"],
               stems: ["install", "uninstall", "updat", "upgrad", "download", "deploy", "merg",
                       "इंस्टॉल", "अनइंस्टॉल", "अपडेट", "डाउनलोड"]),
        Danger(reason: "This may confirm a choice that cannot be undone.",
               exact: ["ok", "okay", "yes", "done", "save", "continue", "proceed", "start", "run", "finish",
                       "haan", "theek", "हां", "ठीक", "सेव"],
               stems: ["confirm", "pushti", "पुष्टि", "कन्फर्म", "जारी", "सहेज"])
    ]

    private static let accessPhrases = ["sign in", "sign out", "sign up", "log in", "log out", "log off", "shut down",
                                        "turn off", "turn on", "force quit", "do not", "don't"]

    // For display only. The decision to ask has already been made by native policy.
    static func category(for reason: String) -> ActionConfirmation.Category {
        dangers.first { reason.hasSuffix($0.reason) }?.category ?? .other
    }

    static func danger(in text: String) -> String? {
        let words = words(text)
        for danger in dangers where words.contains(where: danger.matches) { return danger.reason }
        let joined = " " + words.joined(separator: " ") + " "
        if accessPhrases.contains(where: { joined.contains(" " + $0 + " ") }) || joined.contains(" don t ") {
            return "This may give access or change an account."
        }
        return nil
    }

    // MARK: - Known reversible actions

    /// Exact whole names. "Back" is known, "Back up now" is not. Every other
    /// name asks, whatever the role.
    private static let reversible: Set<String> = names([
        "back", "go back", "go forward", "previous", "previous page", "next page", "home", "top", "next",
        "zoom in", "zoom out", "actual size", "zoom to fit", "fit", "full screen", "enter full screen",
        "exit full screen", "expand", "collapse", "expand all", "collapse all",
        "more", "more options", "more info", "see more", "see all", "view more", "load more", "read more", "view all",
        "details", "options", "view options", "filter", "filters", "sort", "sort by", "menu", "main menu", "sidebar", "toolbar",
        "inspector", "list", "grid", "columns", "icons", "gallery", "list view", "icon view", "column view",
        "grid view", "gallery view", "today", "day", "week", "month", "year", "search", "find",
        "play", "pause", "mute",
        "bold", "italic", "underline", "align left", "align center", "align right", "center", "justify",
        "bulleted list", "numbered list", "increase indent", "decrease indent", "bigger", "smaller",
        "copy", "select all", "deselect all",
        "new tab", "new window", "new note", "new document", "new folder", "new message", "new reminder", "compose",
        "thumbnails",
        "वापस", "पीछे", "पिछला", "और देखें", "अधिक", "अधिक देखें", "विवरण", "विकल्प", "मेनू", "खोज", "खोजें", "अगला", "आगे",
        "ज़ूम इन", "ज़ूम आउट", "चलाएं", "बोल्ड", "इटैलिक", "कॉपी", "कॉपी करें",
        "सभी चुनें", "नया टैब", "नई विंडो", "नया नोट", "नया दस्तावेज़",
        "wapas", "peeche", "aage", "agla", "aur dekho", "khojo", "khojein", "copy karo", "sab chuno", "naya tab", "nayi window"
    ]).union(views)

    /// Parts of a window that can be shown and hidden again.
    private static let views: Set<String> = {
        let parts = ["toolbar", "sidebar", "status bar", "path bar", "tab bar", "ruler", "grid", "invisibles",
                     "line numbers", "preview", "bookmarks bar", "favorites bar", "formatting bar", "bookmarks sidebar",
                     "navigator", "inspector", "thumbnails", "details", "more", "less"]
        let hindi = ["साइडबार", "टूलबार"], hinglish = ["sidebar", "toolbar"]
        var labels: [String] = []
        for part in parts {
            labels.append("show " + part)
            labels.append("hide " + part)
        }
        for part in hindi {
            labels.append(part + " दिखाएं")
            labels.append(part + " छिपाएं")
        }
        for part in hinglish {
            labels.append(part + " dikhao")
            labels.append(part + " chhupao")
        }
        return names(labels)
    }()

    /// The only page buttons that can run. A page can still lie about a name.
    private static let pageButtons: Set<String> = names([
        "back", "go back", "previous page", "next page", "load more", "show more", "show less", "read more", "see more",
        "view more", "show details", "hide details", "expand", "collapse", "expand all", "collapse all", "play", "pause",
        "zoom in", "zoom out", "वापस", "और देखें", "अधिक देखें", "wapas", "aur dekho"
    ])

    /// Names that commonly only lead to another page of the same site.
    private static let pageLinks: Set<String> = names([
        "home", "about", "about us", "contact", "contact us", "help", "faq", "docs", "documentation", "blog", "news",
        "next", "previous", "back", "next page", "previous page", "read more", "see more", "view more", "continue reading",
        "होम", "मदद", "अगला", "पिछला", "वापस", "और पढ़ें"
    ])

    /// Pop-up buttons that only change how something is displayed.
    private static let viewMenus: Set<String> = names([
        "zoom", "zoom level", "magnification", "scale", "view", "view options", "sort by", "group by", "arrange by",
        "font size", "text size", "icon size", "thumbnail size"
    ])
    private static let viewChoices: Set<String> = names([
        "small", "medium", "large", "extra large", "page width", "fit width", "fit page", "name", "size", "kind",
        "date modified", "date created"
    ])

    /// Menu items whose panel does nothing until it is answered.
    private static let openers: Set<String> = names([
        "open", "find", "go to folder", "go to page", "page setup", "print", "customize toolbar", "export as pdf"
    ])

    private static func names(_ list: [String]) -> Set<String> { list.reduce(into: []) { $0.insert(normalized($1)) } }

    private static let cancels: Set<String> = names(["cancel", "रद्द करें", "radd karo", "cancel karo"])

    private static let calculatorKeys: Set<String> = [
        "add", "subtract", "multiply", "divide", "equals", "equal", "percent", "point", "decimal", "decimal point",
        "all clear", "clear", "change sign", "negate", "delete", "+", "-", "−", "×", "÷", "=", "%", ".", "ac", "c", "+/-", "±"
    ]

    /// Trailing ellipses and shortcuts do not change what a title names.
    private static func phrase(_ label: String) -> String {
        normalized(label).trimmingCharacters(in: CharacterSet(charactersIn: ".… "))
    }

    static let protectedBundles: Set<String> = [
        "com.apple.securityagent", "com.apple.loginwindow", "com.apple.usernotificationcenter",
        "com.apple.universalaccessauthwarn", "com.apple.localauthentication.uiagent",
        "com.apple.coreservices.uiagent", "com.apple.screensaver.engine", "com.apple.accessibility.universalaccessauthwarn"
    ]
    private static let settingsBundles: Set<String> = ["com.apple.systempreferences", "com.apple.systemsettings"]
    static let terminalBundles: Set<String> = [
        "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable", "net.kovidgoyal.kitty",
        "com.mitchellh.ghostty", "org.alacritty", "io.alacritty", "com.github.wez.wezterm", "co.zeit.hyper"
    ]

    private static let developmentBundles = [
        "com.microsoft.vscode", "com.microsoft.visual-studio", "com.jetbrains.", "com.apple.dt.xcode",
        "com.google.android.studio", "com.sublimetext.", "com.sublimehq.", "dev.zed.", "com.todesktop.230313mzl4w4u92",
        "com.cursor.", "com.exafunction.windsurf", "com.vscodium.", "com.visualstudio.code", "com.github.atom",
        "com.panic.nova", "com.barebones.bbedit", "com.macromates.textmate", "org.eclipse.", "org.vim.",
        "org.gnu.emacs", "org.neovide.", "org.rstudio.", "com.posit.", "com.google.antigravity"
    ]

    private static func developmentWarning(_ field: RiskControl) -> String? {
        let id = field.bundle.lowercased()
        let shellNames: Set<String> = ["terminal", "shell", "zsh", "bash", "powershell", "xterm", "iterm"]
        if terminalBundles.contains(where: id.hasPrefix) ||
            ["com.apple.terminal", "com.termius.", "com.panic.prompt", "com.github.wez.", "co.zeit.hyper",
             "com.electron.hyper", "org.tabby", "com.fig.", "com.cmuxterm.", "com.mitchellh.ghostty"].contains(where: id.hasPrefix) ||
            ([field.label, field.identifier] + field.hints).contains(where: { !shellNames.isDisjoint(with: words($0)) }) {
            return "Text in a terminal can run commands."
        }
        let host = field.page.flatMap { URLComponents(string: $0)?.host?.lowercased() }
        if developmentBundles.contains(where: id.hasPrefix) ||
            ["vscode.dev", "github.dev", "replit.com", "codesandbox.io", "stackblitz.com"].contains(where: {
                host == $0 || host?.hasSuffix("." + $0) == true
            }) {
            return "This editor may save or run changes automatically."
        }
        return nil
    }

    static func protected(_ bundle: String) -> Bool {
        bundle.isEmpty || protectedBundles.contains(bundle.lowercased()) ||
            !CapturePrivacyFilter().allowsWindow(bundleID: bundle)
    }

    // MARK: - Press

    // Generic menu, toolbar and shortcut approvals cannot establish the
    // reviewed message set. Only MailWorkflow can authorize Archive.
    private static let mailArchiveRefusal = Self.refuse(
        "Archive requires a scoped Mail search, verified selection and fresh archive approval.")

    // Exact Mail main menu, context menu and toolbar titles (macOS 27.3).
    // Do not classify unrelated non-Latin controls as Archive.
    private static let mailArchiveTitles: Set<String> = [
        "Archivar", "Archive", "Archiveer", "Archiver", "Archivia", "Archivieren", "Archivovat",
        "Archivovať", "Archiválás", "Archiwizuj", "Archívum", "Arhivați", "Arhiviraj", "Arkib",
        "Arkistoi", "Arkiver", "Arkivera", "Arquivar", "Arsip", "Arsipkan", "Arxiva", "Arşivle",
        "Lưu trữ", "Αρχειοθέτηση", "Архивировать", "Заархівувати", "העברה לארכיון", "أرشفة",
        "आर्काइव करें", "เก็บถาวร", "アーカイブ", "封存", "归档", "아카이브",
    ]

    private static func namesArchive(_ control: RiskControl) -> Bool {
        ([control.label, control.identifier] + control.hints + control.menuParents)
            .contains { mailArchiveTitles.contains($0) || words($0).contains("archive") }
    }

    // Only the direct Edit command is evidence of Undo. The top entry might
    // belong to the user, so even a recognized inverse needs approval.
    private static func isMailArchiveUndo(_ item: RiskControl) -> Bool {
        item.bundle == "com.apple.mail" && item.role == "AXMenuItem" && item.surface == .menu &&
            !item.web && !item.isChoice && item.menuBar == "Edit" && item.menuParents.isEmpty &&
            MailRequest.archiveUndoCount(item.label) != nil
    }

    private static let paymentWords: Set<String> = ["pay", "payment", "purchase", "buy"]

    // “Complete” describes the history only in a local view/show phrase.
    private static func viewingHistory(_ terms: [String], completeAt index: Int) -> Bool {
        let before = terms.prefix(index)
        let verb = ["my", "your", "the"].contains(before.last ?? "") ? before.dropLast().last : before.last
        guard let verb, ["view", "show"].contains(verb), index + 2 < terms.count else { return false }
        return ["order", "payment", "purchase"].contains(terms[index + 1]) && terms[index + 2] == "history"
    }

    // For navigation, distinguish an instruction from a retailer name or a
    // history page. A new clause or route segment can start an independent
    // instruction, even when the preceding text is informational.
    private static func instructionClauses(_ name: String) -> [Substring] {
        // Keep hyphenated slugs and punctuation between digits (1,500.00) intact.
        // Other commas, sentence stops and spaced dashes can start a new instruction.
        let boundaries = #"\s-\s|(?<!\d)[,.]|[,.](?!\d)|[\p{Ps}\p{Pe}]"#
        // Map compatibility punctuation before splitting, preserving case and line breaks.
        let text = name.decomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: boundaries, with: "—", options: .regularExpression)
        return text.split(whereSeparator: { "/:;!?…，。！？|—–•·▪‣&".contains($0) || $0.isNewline })
    }

    private static func helpQuestion(_ before: ArraySlice<String>) -> Bool {
        // Match only the words immediately before this verb in the same clause.
        let starters = ["how", "where"]
        if before.last == "to" { return starters.contains(before.dropLast().last ?? "") }
        guard let subject = before.last, ["i", "we"].contains(subject),
              let auxiliary = before.dropLast().last, ["do", "can", "could", "should"].contains(auxiliary),
              let starter = before.dropLast(2).last else { return false }
        return starters.contains(starter)
    }

    // Match the noun back to its question verb without crossing another instruction.
    private static func paymentHelp(_ before: ArraySlice<String>, noun: String, next: String,
                                    context: RiskText) -> Bool {
        guard noun == "payment" || noun == "purchase" else { return false }
        var prefix = before
        let navigation = context == .link || context == .route
        if navigation {
            if prefix.suffix(2) == ["one", "time"] {
                prefix = prefix.dropLast(2)
            } else if let modifier = prefix.last,
                      ["online", "monthly", "recurring", "automatic", "default", "new", "saved"].contains(modifier) {
                prefix = prefix.dropLast()
            }
        }
        if let article = prefix.last, ["a", "the", "my", "your", "this"].contains(article) ||
            (navigation && article == "an") {
            prefix = prefix.dropLast()
        }
        guard let verb = prefix.last, helpQuestion(prefix.dropLast()) else { return false }
        if verb == "make" { return true }
        return navigation && noun == "payment" &&
            ["change", "update", "add", "edit", "remove", "manage", "view"].contains(verb) &&
            ["method", "methods", "details", "information", "options", "settings"].contains(next)
    }

    private static let orderRecordDescription = #"(?:tracking|shipping|delivery|shipment|billing)[ \t]+(?:number|details|information|status)"#
    private static let orderLookups: Set<String> = ["tracking", "details", "lookup"]
    private static let transactionRecords: Set<String> = ["history", "receipt", "receipts", "status"]

    private static let payrollTerms: Set<String> = [
        "gaps", "stub", "stubs", "slip", "slips", "period", "periods",
        "scale", "scales", "rate", "rates", "band", "bands", "grade", "grades", "range", "ranges"
    ]

    private static func paymentInstruction(_ name: String, context: RiskText) -> Bool {
        instructionClauses(name).lazy.flatMap { wordSequences(String($0)).enumerated() }.contains { spelling, terms in
            let tokens = Set(terms)
            guard !tokens.isDisjoint(with: paymentWords) else { return false }
            // Match each instruction locally. A qualifier or price elsewhere in
            // the title may describe a product or an unrelated article.
            func isRecord(at index: Int) -> Bool {
                guard ["payment", "purchase", "order"].contains(terms[index]),
                      let next = terms.dropFirst(index + 1).first else { return false }
                guard context == .link || context == .route else {
                    return next == "history" || (terms[index] == "order" && next == "status")
                }
                if transactionRecords.contains(next) { return true }

                // A reference like “receipt for purchase AB-42” qualifies only
                // this transaction. A quantity with an object is not an ID.
                guard index >= 2, terms[index - 1] == "for",
                      transactionRecords.contains(terms[index - 2]) else { return false }
                var reference = terms.dropFirst(index + 1)
                if ["id", "number"].contains(next) { reference = reference.dropFirst() }
                if let prefix = reference.first, prefix.allSatisfy({ $0.isLetter }) {
                    reference = reference.dropFirst()
                }
                guard let id = reference.first, id.contains(where: { $0.isNumber }) else { return false }
                guard let following = reference.dropFirst().first else { return true }
                return ["and", "or", "then"].contains(following)
            }
            var onlyRetailer = true
            var hasIndependentPaymentWord = false
            var questionTerms = Set<Int>()
            for index in terms.indices where paymentWords.contains(terms[index]) {
                let before = terms.prefix(index)
                let after = terms.dropFirst(index + 1)
                let previous = before.last ?? ""
                let next = after.first ?? ""
                let retailer = previous == "best" && terms[index] == "buy"
                if !retailer { onlyRetailer = false }
                if previous == "complete" && viewingHistory(terms, completeAt: index - 1) { continue }
                // Qualify only this occurrence of “pay”. Other commands still count.
                if (context == .link || context == .route), terms[index] == "pay", next == "attention" { continue }
                let compensationTopic = terms[index] == "pay" &&
                    (["gap", "transparency", "equity", "parity"].contains(next) ||
                     ((context == .link || context == .route) && payrollTerms.contains(next)))
                // Only the original spelling establishes a standalone verb in search fields, links and routes.
                // Camel-case splits still expose commands like buyTicketsNow and payWithCard.
                let standalone = spelling == 0
                let commandObject = ["tickets", "ticket", "remaining", "outstanding"].contains(next) ||
                    after.dropFirst().first == "now"
                if (standalone || commandObject), before.isEmpty || ["and", "or", "then"].contains(previous) {
                    if terms[index] == "buy" || (terms[index] == "pay" && !compensationTopic) { return true }
                }
                // A number after the retailer name can describe a product specification.
                let record = isRecord(at: index)
                if !retailer && !compensationTopic && !record { hasIndependentPaymentWord = true }
                // A product number or payment method can qualify a question.
                // Scope that reading to this verb so later instructions still count.
                let question = helpQuestion(before)
                let buyQuestion = question && ["buy", "purchase"].contains(terms[index])
                let nounQuestion = paymentHelp(before, noun: terms[index], next: next, context: context)
                if nounQuestion || (buyQuestion && terms[index] == "purchase") { questionTerms.insert(index) }
                let payQuestion = question && terms[index] == "pay"
                // A trailing “pay” can end a help question or “equal pay”.
                // A separate /pay segment still starts its own command.
                if terms[index] == "pay" && after.isEmpty && !payQuestion && previous != "equal" { return true }
                if (!retailer && !record && !buyQuestion && next.first?.isNumber == true) ||
                    (!buyQuestion && !payQuestion && !nounQuestion && ["with", "via"].contains(next)) ||
                    ["now", "securely", "button", "here", "express"].contains(next) ||
                    ["confirm", "submit", "tap", "click", "complete", "proceed", "quick", "instant",
                     "please", "start", "express", "securely", "continue"].contains(previous) ||
                    (terms[index] == "pay" && ["apple", "google"].contains(previous)) { return true }

                // “Pay for” and “make a payment for” qualify only the adjacent object.
                let paymentFor = nounQuestion && terms[index] == "payment" && next == "for" &&
                    (context == .link || context == .route)
                let hasQuestionObject = payQuestion || paymentFor
                var object = hasQuestionObject && next == "for" ? after.dropFirst() : after
                if ["a", "an", "the", "my", "your", "this"].contains(object.first ?? "") {
                    object = object.dropFirst()
                }
                if hasQuestionObject && (context == .link || context == .route),
                   object.starts(with: ["best", "buy"]) {
                    object = object.dropFirst(2)
                }
                if hasQuestionObject && object.first == "order" { questionTerms.insert(object.startIndex) }
                if !hasQuestionObject, let noun = object.first, ["invoice", "bill", "balance", "total"].contains(noun) {
                    return true
                }
                if previous == "to", let action = before.dropLast().last {
                    if action == "here", ["click", "tap"].contains(before.dropLast(2).last ?? "") { return true }
                    if ["continue", "press", "select", "swipe", "slide", "go", "ready", "click", "tap",
                        "proceed", "start"].contains(action) { return true }
                }
            }
            // A retailer name alone adds no payment instruction. Let the order
            // rules distinguish “how to place an order” from “place an order”.
            if onlyRetailer && (context == .link || context == .route) { return false }
            // Skip only the informational phrase. Another cue in the same
            // title or slug can still be a payment instruction.
            for index in terms.indices where ["purchase", "payment", "order"].contains(terms[index]) {
                if questionTerms.contains(index) || isRecord(at: index) { continue }
                if terms[index] == "order" {
                    let next = terms.dropFirst(index + 1).first
                    // Only a lookup governing this order can qualify it.
                    var prefix = terms.prefix(index)
                    if prefix.suffix(2) == ["best", "buy"] { prefix = prefix.dropLast(2) }
                    if ["my", "your", "the", "this"].contains(prefix.last ?? "") { prefix = prefix.dropLast() }
                    let lookup = ["track", "view", "find", "check"].contains(prefix.last ?? "") ||
                        orderLookups.contains(next ?? "")
                    if lookup && !hasIndependentPaymentWord { continue }
                }
                return true
            }
            return false
        }
    }

    // Match only the subject of this “complete”, within the current clause.
    private static func describesCompletedOrder(_ before: ArraySlice<String>) -> Bool {
        let predicate = before.last == "now" ? before.dropLast() : before
        guard ["is", "was"].contains(predicate.last ?? "") else { return false }
        var subject = predicate.dropLast()
        if subject.last?.allSatisfy({ $0.isNumber }) == true { subject = subject.dropLast() }
        return subject.last == "order"
    }

    private static let shippingUpdates: Set<String> = [
        "confirmed", "placed", "shipped", "delivered", "dispatched", "delayed", "cancelled", "canceled", "returned",
        "in transit", "out for delivery", "ready for pickup", "awaiting shipment"
    ]

    private static let shippingMonth = "(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|" +
        "aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)"
    private static let shippingMonthNumber = "(?:0?[1-9]|1[0-2])"
    private static let shippingDay = "(?:0?[1-9]|[12][0-9]|3[01])"

    // Preserve a complete date before splitting clauses or route segments. Only a numbered
    // record supplies context. The existing status check still has to match the whole update.
    private static func normalizeOrderDates(_ text: String, context: RiskText) -> String {
        let prefix: String
        switch context {
        case .link where text.contains("#"): prefix = #"\border[ \t]+#[0-9]+[ \t]+[a-z][a-z \t]*[ \t]"#
        case .route: prefix = #"(?:^|/)account/order[/-][0-9]+[/-][a-z][a-z /-]*[/-]"#
        default: return text
        }
        let year = "[0-9]{4}", month = shippingMonthNumber, day = shippingDay
        let formats = [(year, month, day, "$1$2 $4 $5"),
                       (month, day, year, "$1$5 $2 $4"),
                       (day, month, year, "$1$5 $4 $2")]
        var result = text
        for (first, middle, last, replacement) in formats {
            // Require the same separator twice. Ambiguous dates need no locale decision.
            let pattern = #"(?i)(\#(prefix))(\#(first))([./-])(\#(middle))\3(\#(last))\b"#
            result = result.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return result
    }

    // Accept one date and one carrier in either order, leaving the exact status to check.
    private static let shippingDetailSuffix: String = {
        let carrier = " via (?:ups|usps|dhl|fed ?ex)"
        let date = "(?:on )?(?:\(shippingMonth) \(shippingDay)|\(shippingDay) \(shippingMonth))(?: [0-9]{4})?"
        let numericDate = "(?:on )?[0-9]{4} \(shippingMonthNumber) \(shippingDay)"
        let weekday = "(?:(?:on|last|this|next) )?(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday)"
        let relative = "today|yesterday|tomorrow|(?:last|this|next) week|[1-9][0-9]? (?:hours?|days?|weeks?) ago"
        let when = " (?:" + relative + "|" + weekday + "|" + date + "|" + numericDate + ")"
        return "(?:\(when)(?:\(carrier))?|\(carrier)(?:\(when))?)$"
    }()

    private static func orderInstruction(_ terms: [String], starts: Set<Int> = [0], checkItems: Bool = true) -> Bool {
        for index in terms.indices where terms[index] == "order" {
            let after = terms.dropFirst(index + 1)
            let imperative = starts.contains(index) || ["and", "then", "or", "please"].contains(terms.prefix(index).last ?? "")
            // A quantity followed by an item starts an order, unlike a bare order ID.
            if checkItems, imperative,
               after.first?.allSatisfy({ $0.isNumber }) == true, let item = after.dropFirst().first,
               !["and", "then", "or"].contains(item) {
                // “Order #42 tracking” names a record. “Order 2 tracking devices” names an item.
                if item == "invoice" || transactionRecords.contains(item) || orderLookups.contains(item),
                   after.count == 2 || starts.contains(index + 3) ||
                   ["and", "then", "or"].contains(terms[index + 3]) { continue }
                // Match the whole abbreviated update so “shipped tickets” still names an item.
                let update = after.dropFirst().prefix { !["and", "then", "or"].contains($0) }
                let status = update.joined(separator: " ")
                    .replacingOccurrences(of: shippingDetailSuffix, with: "", options: .regularExpression)
                if shippingUpdates.contains(status) { continue }
                // A status verb after the ID introduces a predicate.
                // Continue scanning for another order in the same clause.
                if after.count > 2, ["is", "was", "has", "had", "will"].contains(item) { continue }
                return true
            }
            // A time cue can follow a multiword item without a quantity. Keep it
            // within the command so a later lookup cannot supply the cue.
            if checkItems, imperative, let first = after.first,
               !first.allSatisfy({ $0.isNumber }), !["is", "was", "has", "had", "will", "id"].contains(first) {
                let item = after.prefix { !["now", "today", "and", "then", "or", "order"].contains($0) }
                if !item.isEmpty, item.endIndex < terms.count, ["now", "today"].contains(terms[item.endIndex]) {
                    let phrase = item.joined(separator: " ")
                    if !transactionRecords.contains(phrase), !orderLookups.contains(phrase),
                       !shippingUpdates.contains(phrase), phrase != "invoice" { return true }
                }
            }
            let object = ["it", "yours"].contains(after.first ?? "")
            let when = object ? after.dropFirst().first : after.first
            guard when == "now" || when == "today" else { continue }
            // “Track [your] order now” is a lookup only within one clause or route segment.
            var before = terms.prefix(index)
            if !object, !starts.contains(index) {
                if ["my", "your", "the", "this"].contains(before.last ?? "") {
                    if starts.contains(index - 1) { return true }
                    before = before.dropLast()
                }
                if ["track", "view", "show", "find", "check"].contains(before.last ?? "") { continue }
            }
            return true
        }
        return false
    }

    enum RiskText { case action, search, link, route }

    // AX names can require a handoff, never grant permission. Do not infer a
    // destructive action from a generic key or a file name in the Finder window.
    static func requiresUser(_ name: String, bundle: String, context: RiskText = .action) -> Bool {
        let sequences = wordSequences(name)
        let tokens = Set(sequences.joined())
        switch bundle.lowercased() {
        case "com.apple.finder":
            return (tokens.contains("empty") && !tokens.isDisjoint(with: ["trash", "bin"])) ||
                (!tokens.isDisjoint(with: ["delete", "deleting", "deleted", "erase"]) &&
                 !tokens.isDisjoint(with: ["immediately", "permanently", "permanent"]))
        case "com.apple.safari", "com.apple.safari.technologypreview":
            if !tokens.isDisjoint(with: paymentWords),
               context == .action || paymentInstruction(name, context: context) { return true }
            if tokens.contains("checkout") {
                // The Git command qualifies only its adjacent token within one clause or slug.
                guard context == .link || context == .route, tokens.contains("git") else { return true }
                for terms in instructionClauses(name).lazy.flatMap({ wordSequences(String($0)) }) {
                    for index in terms.indices where terms[index] == "checkout" {
                        if terms.prefix(index).last != "git" { return true }
                    }
                }
            }
            if tokens.contains("order") {
                var orderText = name
                if context == .link, name.contains("#") {
                    // Keep multipart references in one numeric slot.
                    orderText = name.replacingOccurrences(
                        of: #"(?i)\b(order[ \t]+#[0-9]+)(?:-[0-9]+)+\b"#, with: "$1", options: .regularExpression
                    )
                    // Preserve date spans before periods and slashes split independent commands.
                    orderText = orderText.replacingOccurrences(
                        of: #"(?i)\b(\#(shippingMonth))\.(?=[ \t]+\#(shippingDay)\b)"#,
                        with: "$1", options: .regularExpression
                    )
                }
                orderText = normalizeOrderDates(orderText, context: context)
                if context == .link, name.contains("#") {
                    // Drop only the clock detail of a numbered update before the colon
                    // splits it. The remaining status must still match in full.
                    orderText = orderText.replacingOccurrences(
                        of: #"(?i)(\border[ \t]+#[0-9]+\b[\p{L}0-9 \t]*?) +at +(?:[01]?[0-9]|2[0-3]):[0-5][0-9](?: *(?:am|pm))?\b"#,
                        with: "$1", options: .regularExpression
                    )
                    // Preserve the ID marker for a seller or a complete record description.
                    // “Order 2 tracking devices” must still be read as a quantity and item.
                    let boundary = #"(?=[ \t]*(?:$|[^\p{L}\p{N}\s]|\R|(?:and|then|or)\b))"#
                    orderText = orderText.replacingOccurrences(
                        of: #"(?i)\b(order[ \t]+)#(?=[0-9]+[ \t]+(?:from[ \t]+[\p{L}\p{N}]|\#(orderRecordDescription)\#(boundary)))"#,
                        with: "$1id ", options: .regularExpression
                    )
                }
                let clauses = instructionClauses(orderText).map { wordSequences(String($0)) }
                for terms in clauses.joined() {
                    if orderInstruction(terms) { return true }
                }
                // Catch “Order: now” and split routes like /order/2/tickets without
                // letting a lookup verb in an earlier clause qualify the command.
                if clauses.count > 1 {
                    // Only a slash starts a route segment. A dot can belong to a filename.
                    let segments = context == .route ? orderText.split(separator: "/").map { wordSequences(String($0)) } : clauses
                    for spelling in sequences.indices {
                        var terms: [String] = []
                        var starts = Set<Int>()
                        for segment in segments {
                            starts.insert(terms.count)
                            terms += segment[min(spelling, segment.count - 1)]
                        }
                        if orderInstruction(terms, starts: starts, checkItems: context == .route) { return true }
                    }
                }
                let verbs: Set<String> = ["place", "confirm", "submit", "complete"]
                if !tokens.isDisjoint(with: verbs) {
                    if context == .action { return true }
                    // Status and help phrases qualify only their own verb within one clause.
                    for terms in clauses.joined() {
                        for index in terms.indices where verbs.contains(terms[index]) {
                            if terms[index] == "complete" && viewingHistory(terms, completeAt: index) { continue }
                            guard context == .link || context == .route else { return true }
                            let before = terms.prefix(index)
                            let after = terms.dropFirst(index + 1)
                            // “Complete” modifies the next document noun, even when the topic is an order.
                            // A bare verb in /order/complete still requires handoff.
                            if terms[index] == "complete", let noun = after.first,
                               ["guide", "overview", "instructions", "reference", "tutorial"].contains(noun) {
                                continue
                            }
                            let article = ["an", "the", "my", "your", "this"].contains(after.first ?? "")
                            let orderObject = after.dropFirst(article ? 1 : 0).first == "order"
                            if terms[index] == "complete", !orderObject, describesCompletedOrder(before) {
                                continue
                            }
                            guard helpQuestion(before), orderObject else { return true }
                        }
                    }
                }
            }
            guard tokens.contains("check"), tokens.contains("out") else { return false }
            // Qualify each pair within its own clause or slug. A split
            // /check/out still names a command, even after a help question.
            let navigation = context == .link || context == .route
            var previousCheck = false
            for clause in instructionClauses(name) {
                let spellings = wordSequences(String(clause))
                for terms in spellings {
                    if previousCheck && terms.first == "out" { return true }
                    for index in terms.indices.dropLast() where terms[index] == "check" && terms[index + 1] == "out" {
                        guard navigation else { return true }
                        if helpQuestion(terms.prefix(index)) { continue }
                        let after = terms.dropFirst(index + 2)
                        let invitation = after.count >= 2 && ["our", "this", "the", "these"].contains(after.first ?? "") &&
                            tokens.isDisjoint(with: ["cart", "basket", "order", "guest"])
                        if !invitation { return true }
                    }
                }
                if spellings.first?.isEmpty == false {
                    previousCheck = spellings.contains { $0.last == "check" }
                }
            }
            return false
        default: return false
        }
    }

    static func bindsShortcutEditor(role: String?, bindReturn: Bool) -> Bool {
        ["AXTextArea", "AXTextField", "AXComboBox"].contains(role ?? "") ||
            (bindReturn && role == "AXSearchField")
    }

    static func needsReturnBinding(_ bundle: String) -> Bool {
        ["com.apple.finder", "com.apple.safari", "com.apple.safari.technologypreview"].contains(bundle.lowercased())
    }

    // Compare element identity as well as readable facts. A replacement button
    // can have the same name and the same general approval reason.
    struct ReturnBinding<Element: Equatable>: Equatable {
        let focus: Element
        let target: RiskControl
        let owner: Element
        let layer: RiskControl
        let button: Element?
        let buttonFacts: RiskControl?

        func matches(_ current: Self?) -> Bool { current == self }

        // Editor reads can block while a sheet replaces its default without
        // moving focus. Recheck the binding, then read live focus last.
        func matchesForDispatch(stillCurrent: () -> Bool, readBinding: () -> Self?,
                                editorMatches: () -> Bool, readFocus: () -> Element?) -> Bool {
            guard stillCurrent(), matches(readBinding()), editorMatches() else { return false }
            let finalBinding = readBinding()
            return readFocus() == focus && matches(finalBinding)
        }
    }

    static let unknownReturn = Self.refuse("I can’t verify what Return would confirm. Please do this step yourself.")

    private static func nativeCancel(_ control: RiskControl) -> Bool {
        control.surface == .dialog && control.role == "AXButton" && !control.web && !control.isDefault &&
            cancels.contains(phrase(control.label)) && !([control.label] + control.hints).contains(where: disguised)
    }

    static func handoff(_ control: RiskControl, returning: Bool = false) -> Self? {
        let bundle = control.bundle.lowercased()
        guard needsReturnBinding(bundle) else { return nil }
        let finder = bundle == "com.apple.finder"
        let refusal = Self.refuse(finder ? "Only you can permanently delete items in Finder."
                                         : "Complete checkout yourself in Safari.")
        let names = [control.label, control.identifier] + control.hints
        let renaming = finder && control.surface == .window && control.role == "AXTextField" &&
            (returning || control.focusOnly)
        // Selecting a proven native tab does not activate the page named by its title.
        let selectingTab = !returning && control.isNativeWindowTab
        let link: Bool = {
            guard !returning, let url = control.url, let parts = URLComponents(string: url) else { return false }
            if control.role == "AXLink" { return true }
            // A native Safari bookmark navigates to its URL. Other menu commands
            // retain the strict name check, even if they expose a URL.
            guard !finder, !control.web, control.surface == .menu, control.role == "AXMenuItem",
                  control.menuBar == "Bookmarks", ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
                  parts.host?.isEmpty == false else { return false }
            return true
        }()
        // Search editors and recognized search buttons can name a retailer.
        // Only the editor can submit the current page by pressing Return.
        let search = !finder && (returning || control.focusOnly) && control.surface == .window &&
            control.isSearchField && ["AXSearchField", "AXTextField", "AXComboBox"].contains(control.role)
        let searchButton = !finder && !returning && control.web && control.surface == .window &&
            control.role == "AXButton" && control.form == .search && searchLabels.contains(phrase(control.label))
        if !renaming && !selectingTab && names.contains(where: {
            requiresUser($0, bundle: bundle, context: link ? .link : (search || searchButton ? .search : .action))
        }) {
            return refusal
        }
        let label = phrase(control.label)
        let confirmation = ["ok", "delete", "confirm", "continue", "submit", "yes"].contains(label)
        let activates = returning || control.isDefault || confirmation
        if control.userOnlyDialog && (activates || (control.role == "AXButton" && !nativeCancel(control))) {
            return refusal
        }
        if control.surface == .dialog && control.role == "AXButton" && (label.isEmpty || confirmation) {
            return .refuse("I can’t verify what this dialog confirms. Please handle it yourself.")
        }
        if !finder {
            func checkout(_ address: String?) -> Bool {
                guard let address, let parts = URLComponents(string: address) else { return false }
                if parts.host?.lowercased().split(separator: ".").contains("checkout") == true { return true }
                func riskyRoute(_ route: String) -> Bool {
                    // Join only adjacent record names like payment/receipt. Check
                    // other segments independently for payment instructions.
                    var segments: [String] = []
                    for segment in route.components(separatedBy: "/") {
                        let part = segment.lowercased()
                        if part == "checkouts" { return true }
                        // Keep a multipart reference in one numeric slot. The next segment
                        // still decides whether this is a record or a quantity plus an item.
                        if ["order", "orders"].contains(segments.last?.lowercased() ?? ""),
                           part.range(of: #"^[0-9]+(?:-[0-9]+)+$"#, options: .regularExpression) != nil {
                            segments.append(part.replacingOccurrences(of: "-", with: ""))
                            continue
                        }
                        // An account order ID followed by a complete record segment is
                        // equivalent to “Order #42 shipping details”. Keep later segments intact.
                        if segments.count >= 3, segments[segments.count - 3].lowercased() == "account",
                           segments[segments.count - 2].lowercased() == "order",
                           let id = segments.last, !id.isEmpty, id.allSatisfy({ $0.isNumber }),
                           part.replacingOccurrences(of: "-", with: " ").range(
                               of: #"^\#(orderRecordDescription)$"#, options: .regularExpression
                           ) != nil {
                            segments[segments.count - 1] = "id-" + id
                        }
                        if transactionRecords.contains(part),
                           ["purchase", "payment"].contains(segments.last?.lowercased() ?? "") {
                            segments[segments.count - 1] += "-" + part
                            continue
                        }
                        switch part {
                        case "complete-order-history", "complete-payment-history", "complete-purchase-history":
                            segments.append(String(segment.dropFirst("complete-".count)))
                        default: segments.append(segment)
                        }
                    }
                    // Ignore trailing slashes only when finding the terminal record name.
                    if let last = segments.lastIndex(where: { !$0.isEmpty }) {
                        switch segments[last].lowercased() {
                        case "track": segments[last] = "tracking"
                        case "invoice.pdf": segments[last] = "invoice"
                        default: break
                        }
                    }
                    return requiresUser(segments.joined(separator: "/"), bundle: bundle, context: .route)
                }
                func riskyLocation(_ location: URLComponents) -> Bool {
                    if riskyRoute(location.path) { return true }
                    return location.queryItems?.contains { item in
                        let key = item.name.lowercased()
                        guard let value = item.value,
                              ["route", "path", "page", "action", "controller", "dispatch", "do"].contains(key)
                        else { return false }
                        // Explicit commands can be camel-cased (payVendor). Ordinary routes can name PayGuide.
                        if key == "action" || key == "do" {
                            let command = wordSequences(value).contains { terms in
                                if terms.first == "purchase", terms.count == 2,
                                   transactionRecords.contains(terms[1]) { return false }
                                return ["pay", "buy", "purchase"].contains(terms.first ?? "")
                            }
                            if command { return true }
                        }
                        return riskyRoute(value)
                    } == true
                }
                if riskyLocation(parts) { return true }
                guard let fragment = parts.percentEncodedFragment else { return false }
                // Parse as a relative path before decoding so escaped query separators stay data.
                guard let route = URLComponents(string: "./" + fragment) else { return riskyRoute(parts.fragment ?? "") }
                return riskyLocation(route)
            }
            // An incomplete AX walk cannot rule out submission by a non-default web button.
            let formButton = control.role == "AXButton" &&
                (control.form == .inside || (control.web && control.form == .unknown))
            if checkout(control.url) ||
                ((activates || search || formButton) && checkout(control.page)) {
                return refusal
            }
        }
        return nil
    }

    static func press(_ control: RiskControl) -> Self {
        let decision = control.frameSite.review(known(control))
        if control.bundle.lowercased() == "com.apple.mail", namesArchive(control) {
            guard isMailArchiveUndo(control) else { return mailArchiveRefusal }
            return decision.raised(to: .ask("This may undo your work."))
        }
        return control.sensitiveWord ? decision.raised(to: .ask("This mentions a password or private content.")) : decision
    }

    // Links and page controls always ask in Drive. The session's read gate adds
    // more questions after text or pictures were read, never fewer.
    static func drivePress(_ control: RiskControl, among twins: AXSameLabel? = nil) -> Self {
        let risk = press(control, among: twins)
        guard control.web || control.page != nil || control.role == "AXLink" || control.url != nil ||
                (isBrowser(control.bundle) && control.role == "AXButton") else { return risk }
        return risk.raised(to: .ask("Check that you want to follow this link or use this page control."))
    }

    private static func known(_ control: RiskControl) -> Self {
        guard !control.secure else { return .refuse("Canopy does not operate secure fields.") }
        guard !protected(control.bundle) else { return .refuse("Canopy does not operate this app.") }
        let names = [control.label] + control.hints
        guard !names.contains(where: AXControlPolicy.humanCheck) else {
            return .refuse("Complete human verification yourself.")
        }
        let label = phrase(control.label)
        if let refusal = handoff(control) { return refusal }
        if control.bundle == "com.apple.Notes", names.contains(where: { words($0).contains("locked") }) {
            return .refuse("This note is locked.")
        }
        let settings = settingsBundles.contains(control.bundle.lowercased())

        // Window controls carry their meaning in the subrole, not in a title.
        if control.role == "AXButton", !control.web, control.surface == .window {
            switch control.subrole {
            case "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton": return .run
            case "AXCloseButton": return .ask("Closing this may discard unsaved changes.")
            default: break
            }
        }
        guard !words(control.label).isEmpty || calculatorKeys.contains(normalized(control.label)) else {
            return .ask("This control has no readable name.")
        }
        if control.bundle == "com.apple.calculator", control.role == "AXButton", control.surface == .window,
           !control.isDefault || label == "equals" || label == "=",
           calculatorKeys.contains(normalized(control.label)) || label.utf8.count == 1 && label.utf8.allSatisfy({ (48...57).contains($0) }) {
            return .run
        }
        if control.surface == .dialog, control.role == "AXButton" {
            if nativeCancel(control) { return .run }
            return .ask(names.lazy.compactMap(danger).first ?? "This button answers a dialog.")
        }
        guard control.label.count <= 512, !names.contains(where: disguised) else {
            return .ask("Canopy cannot be sure what this control does.")
        }
        if let reason = names.lazy.compactMap(danger).first { return .ask(reason) }
        guard !control.isDefault else { return .ask("This is the default button and may submit the window.") }

        // An editable field is given the keyboard focus. It is not clicked.
        if control.focusOnly, ["AXTextField", "AXTextArea", "AXComboBox"].contains(control.role) { return .run }
        if control.web { return page(control, label: label) }

        switch control.role {
        case "AXButton", "AXCheckBox":
            if settings { return .ask("This changes a system setting.") }
            if (control.role == "AXButton" ? reversible : views).contains(label) { return .run }
        case "AXCell":
            if control.bundle.lowercased() == "com.apple.notes", control.surface == .window { return .run }
        case "AXTab", "AXDisclosureTriangle":
            if control.proven { return .run }
        case "AXRadioButton":
            if control.proven, control.subrole == "AXTabButton" { return .run }
        case "AXPopUpButton", "AXMenuButton":
            if !settings, viewMenus.contains(label) { return .run }
        case "AXMenuBarItem":
            return .run
        case "AXMenuItem":
            if settings { return .ask("This changes a system setting.") }
            if control.menuBar.map({ phrase($0) == "apple" }) == true { break }
            if control.isChoice {
                let percent = label.hasSuffix("%") && label.dropLast().allSatisfy(\.isNumber) && (2...5).contains(label.count)
                if viewMenus.contains(phrase(control.choiceOf)), percent || viewChoices.contains(label) || reversible.contains(label) {
                    return .run
                }
                break
            }
            if reversible.contains(label) { return .run }
            if control.menuBar != nil, normalized(control.label).hasSuffix("..."), openers.contains(label) { return .run }
        default: break
        }
        return .ask("Canopy cannot be sure what this control does.")
    }

    private static let searchLabels = ["search", "खोजें", "खोज"].map(normalized)

    /// The page chooses every role and name here, so a role never helps.
    private static func page(_ control: RiskControl, label: String) -> Self {
        if control.role == "AXLink" { return link(control, label: label) }
        guard control.role == "AXButton" else { return .ask("Canopy cannot be sure what this control does.") }
        switch control.form {
        case .outside: if pageButtons.contains(label) { return .run }
        case .search: if searchLabels.contains(label) { return .run }
        case .inside: return .ask("This button is in a form and may submit it.")
        case .unknown: break
        }
        return .ask("Canopy cannot be sure what this control does.")
    }

    /// Being one of several can only add a question. The context that tells
    /// them apart is page text and is not consulted here.
    static func press(_ control: RiskControl, among twins: AXSameLabel?) -> Self {
        // A page chooses its own rows and roles, so nothing there tells twins apart.
        guard let twins, !twins.distinct || control.web else { return press(control) }
        return press(control).raised(to: .ask("Canopy cannot tell this control from another with the same name."))
    }

    private static let downloads: Set<String> = [
        "dmg", "pkg", "zip", "exe", "msi", "app", "sh", "command", "jar", "iso", "gz", "tgz", "xip", "deb", "rpm", "mobileconfig"
    ]

    /// Only a plain move to another page of the same site runs. A link can
    /// change something on a server, and its label and address are both page text.
    private static func link(_ control: RiskControl, label: String) -> Self {
        guard let address = control.url, address.utf8.count <= 2048, let to = URLComponents(string: address),
              let scheme = to.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = to.host?.lowercased(), !host.isEmpty, to.user == nil, to.password == nil else {
            return .ask("This link does not open an ordinary web page.")
        }
        guard let page = control.page.flatMap({ URLComponents(string: $0) }), page.scheme?.lowercased() == scheme,
              page.host?.lowercased() == host, page.port == to.port else {
            return .ask("This link leads to another site.")
        }
        let path = to.path.split(separator: "/").map(String.init)
        if path.isEmpty && to.fragment != nil {
            return .ask("The page may act on this link.")
        }
        guard !downloads.contains(path.last.map { ($0 as NSString).pathExtension.lowercased() } ?? "") else {
            return .ask("This link may download a file.")
        }
        for part in path + [to.fragment ?? ""] {
            if let reason = danger(in: part) { return .ask(reason) }
            guard !disguised(part), !opaque(part) else { return .ask("The address of this link does not say what it does.") }
        }
        let query = to.queryItems ?? []
        guard query.isEmpty && (to.query ?? "").isEmpty || query.count == 1 && query[0].name == "page" &&
                query[0].value.map({ (1...4).contains($0.count) && $0.allSatisfy(\.isNumber) }) == true else {
            return .ask("The address of this link carries instructions for the site.")
        }
        guard (to.fragment ?? "").unicodeScalars.allSatisfy({ isWord($0) || $0 == "-" || $0 == "_" }) else {
            return .ask("The address of this link carries instructions for the site.")
        }
        // A benign label cannot turn an arbitrary endpoint into navigation.
        let numbered = path.count == 2 && ["page", "article", "articles", "post", "posts"].contains(path[0]) &&
            (1...8).contains(path[1].count) && path[1].utf8.allSatisfy { (48...57).contains($0) }
        let documentation = path.count == 2 && path[0] == "docs" &&
            ["intro", "introduction", "overview", "getting-started", "reference"].contains(path[1])
        let pagination = query.count == 1 && (path.isEmpty || path == ["news"] || path == ["list"])
        guard to.percentEncodedPath == to.path, !to.path.contains("//"),
              path.isEmpty || documentation || numbered || pagination else {
            return .ask("This address may do more than open a page.")
        }
        let number = label.hasPrefix("page ") ? String(label.dropFirst(5)) : label
        guard pageLinks.contains(label) || (1...4).contains(number.count) && number.allSatisfy(\.isNumber) else {
            return .ask("Canopy cannot be sure what this link does.")
        }
        return .run
    }

    /// Looks like a token or key, so nobody can read what it stands for.
    private static func opaque(_ part: String) -> Bool {
        part.count > 80 || part.split { !$0.isLetter && !$0.isNumber }.contains { word in
            word.count > 24 || word.count >= 6 && word.contains(where: \.isNumber) && word.contains(where: \.isLetter)
        }
    }

    /// A point has no trustworthy name, so it never runs without a question.
    /// The planner's description is only searched for danger.
    static func pixel(_ target: RiskControl, described: String) -> Self {
        guard !target.sensitiveWord else { return .refuse("Canopy does not click images of private content.") }
        var known = target
        known.hints.append(described)
        return Self.ask(danger(in: described) ?? "Canopy cannot read what is at this point.").raised(to: press(known))
    }

    // MARK: - Text

    private static let credentialFields = [
        "password", "passcode", "passphrase", "pin", "otp", "cvv", "cvc", "card", "iban", "ssn", "aadhaar", "aadhar",
        "upi", "secret", "token", "credential", "credentials", "username", "code", "codes", "digit", "digits",
        "verification", "authentication", "security", "recovery", "seed", "mnemonic", "phrase", "account", "key", "pwd",
        "passwort", "kennwort", "contraseña", "clave", "código", "passe", "senha", "wachtwoord", "parola", "hasło", "пароль",
        "पासवर्ड", "पिन", "ओटीपी", "कार्ड", "आधार", "कोड", "खाता"
    ].map(normalized)

    /// Everything typed here can reach other people before it is submitted.
    /// Canopy cannot tell whether one document is shared, so it asks for all.
    private static let liveBundles = [
        "com.apple.mail", "com.apple.addressbook", "com.apple.reminders", "com.apple.ical",
        "com.apple.notes", "com.apple.mobilesms", "com.apple.iwork.", "com.microsoft.word", "com.microsoft.excel",
        "com.microsoft.powerpoint", "com.microsoft.onenote", "com.microsoft.teams", "com.tinyspeck.slackmacgap", "notion.id",
        "com.figma.desktop", "com.hnc.discord", "net.whatsapp.", "ru.keepcoder.telegram", "org.telegram.", "com.linear",
        "com.facebook.archon", "org.whispersystems.signal"
    ]
    private static let liveSites = [
        "docs.google.com", "notion.so", "notion.site", "figma.com", "office.com", "office365.com", "sharepoint.com",
        "live.com", "slack.com", "discord.com", "whatsapp.com", "telegram.org", "messenger.com", "teams.microsoft.com",
        "coda.io", "miro.com", "quip.com", "dropbox.com", "linear.app", "airtable.com", "etherpad.org", "hackmd.io"
    ]

    private static func live(_ field: RiskControl) -> Bool {
        let id = field.bundle.lowercased()
        if liveBundles.contains(where: id.hasPrefix) { return true }
        guard let host = field.page.flatMap({ URLComponents(string: $0)?.host?.lowercased() }) else { return false }
        return liveSites.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Typed characters stay editable until something submits them. `replaces`
    /// means existing characters would be lost, which only the user can judge.
    static func text(_ text: String, into field: RiskControl, replaces: Bool) -> Self {
        let decision = field.frameSite.review(textDecision(text, into: field, replaces: replaces))
        let development = developmentWarning(field)
        guard live(field) || development != nil else { return decision }
        let reason: String
        switch decision {
        case .refuse: return decision
        case .ask(let detail): reason = detail + " "
        case .run: reason = ""
        }
        let warning = "Others may see this text as soon as it is typed."
        return .ask(reason + (development.map { $0 + " " } ?? "") + warning +
                    (replaces ? " This replaces existing text." : ""))
    }

    /// True when the text itself and its target field pass every non-live
    /// safety check (not secure, not credential, no newline/control, not replacing).
    static func isRoutineEditableText(_ text: String, into field: RiskControl, replaces: Bool) -> Bool {
        field.frameSite.review(.run) == .run && developmentWarning(field) == nil && textDecision(text, into: field, replaces: replaces) == .run
    }

    private static func textDecision(_ text: String, into field: RiskControl, replaces: Bool) -> Self {
        guard !field.secure else { return .refuse("Canopy does not type into secure fields.") }
        guard !protected(field.bundle) else { return .refuse("Canopy does not operate this app.") }
        guard ["AXTextField", "AXTextArea", "AXComboBox"].contains(field.role) else {
            return .refuse("Text needs an ordinary editable field.")
        }
        guard !text.isEmpty, text.utf16.count <= 8192 else { return .refuse("This text cannot be typed in one step.") }
        let names = [field.label] + field.hints
        guard !names.contains(where: AXControlPolicy.humanCheck) else {
            return .refuse("Complete human verification yourself.")
        }
        for scalar in text.unicodeScalars where scalar.properties.generalCategory == .control {
            guard ["\n", "\r", "\t"].contains(scalar) else { return .refuse("This text contains control characters.") }
        }
        // Direction overrides make text read differently from what is typed.
        if text.unicodeScalars.contains(where: {
            (0x202A...0x202E).contains($0.value) || (0x2066...0x2069).contains($0.value)
        }) { return .refuse("This text contains hidden formatting.") }
        if text.unicodeScalars.contains(where: { ["\n", "\r", "\t", "\u{2028}", "\u{2029}"].contains($0) }) {
            return .ask("A line break or tab can submit what is typed.")
        }
        if names.contains(where: { words($0).contains(where: credentialFields.contains) }) ||
            PromptInjectionFilter().redactSecrets(text).redactionCount > 0 {
            return .ask("This looks like a password, code or payment detail.")
        }
        // A plain TextEdit document is the one ordinary editor without a name.
        let document = field.bundle.lowercased() == "com.apple.textedit" && field.role == "AXTextArea" && !field.web
        guard document || names.contains(where: { $0 != field.identifier && !words($0).isEmpty }) else {
            return .ask("This field has no readable name.")
        }
        if field.web, field.page.flatMap({ URLComponents(string: $0)?.host }) == nil {
            return .ask("Canopy cannot read which page this field belongs to.")
        }
        if settingsBundles.contains(field.bundle.lowercased()), field.subrole != "AXSearchField" {
            return .ask("This changes a system setting.")
        }
        if text.utf16.count > 2048 { return .ask("This is a long piece of text.") }
        if replaces, !live(field), developmentWarning(field) == nil, field.web || field.subrole != "AXSearchField" { return .ask("This replaces text that is already there.") }
        return .run
    }

    // MARK: - Keys

    /// A chord in one spelling, so "command+a" and "cmd+A" get one answer.
    static func canonicalKeys(_ keys: String) -> String? {
        guard keys.utf8.count <= 48, MacKeyMapper.parseChord(keys) != nil else { return nil }
        let parts = keys.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard var key = parts.last else { return nil }
        key = ["enter": "return", "esc": "escape", "delete": "backspace"][key] ?? key
        let modifiers = Set(parts.dropLast().map {
            ["command": "cmd", "meta": "cmd", "super": "cmd", "opt": "alt", "option": "alt", "control": "ctrl"][$0] ?? $0
        })
        return (["ctrl", "alt", "shift", "cmd"].filter(modifiers.contains) + [key]).joined(separator: "+")
    }

    private static let systemKeys: Set<String> = [
        "cmd+tab", "shift+cmd+tab", "cmd+space", "alt+cmd+space", "ctrl+space", "ctrl+cmd+space", "ctrl+cmd+q",
        "shift+cmd+3", "shift+cmd+4", "shift+cmd+5", "shift+cmd+6", "alt+cmd+escape", "shift+cmd+q", "alt+shift+cmd+q",
        // Mission Control and Spaces.
        "ctrl+up", "ctrl+down", "ctrl+left", "ctrl+right", "f11"
    ]
    private static let textEditors: Set<String> = [
        "com.apple.textedit", "com.apple.notes", "com.apple.iwork.pages", "com.microsoft.word"
    ]
    private static let browsers: Set<String> = [
        "com.apple.safari", "com.google.chrome", "com.microsoft.edgemac", "com.brave.browser", "org.mozilla.firefox",
        "company.thebrowser.browser", "com.vivaldi.vivaldi", "com.operasoftware.opera"
    ]

    static func isBrowser(_ bundle: String) -> Bool {
        let id = bundle.lowercased()
        return browsers.contains { id == $0 || id.hasPrefix($0 + ".") } ||
            ["com.apple.safari", "org.mozilla.", "org.chromium.", "com.duckduckgo.", "org.torproject.", "com.kagi.",
             "app.zen-browser."].contains(where: id.hasPrefix)
    }

    static let menuShortcuts: Set<String> = [
        "cmd+n", "cmd+t", "cmd+f", "cmd+c", "cmd+a", "cmd+g", "shift+cmd+g",
        "cmd+=", "shift+cmd+=", "cmd+-", "cmd+0", "cmd+z", "shift+cmd+z", "cmd+b", "cmd+i", "cmd+u"
    ]

    /// The menu key and Accessibility modifier mask a Command chord must have in
    /// the menu bar: Shift 1, Option 2, Control 4. Input is a canonical chord.
    /// Closing, pasting and saving always ask, so no menu can answer for them.
    static func menuKey(_ keys: String) -> (key: String, modifiers: Int)? {
        let parts = keys.split(separator: "+").map(String.init)
        guard parts.dropLast().contains("cmd"), let key = parts.last, key.count == 1,
              !["cmd+v", "cmd+w", "cmd+q", "cmd+s"].contains(keys) else { return nil }
        let mask = ["shift": 1, "alt": 2, "ctrl": 4]
        return (key, parts.dropLast().reduce(0) { $0 | (mask[$1] ?? 0) })
    }

    /// Arrow keys only move the caret or selection in these plain editors.
    /// In others Option-Arrow can move a line, and in a list it changes the choice.
    static func movesCaret(_ keys: String, in field: RiskControl?) -> Bool {
        let parts = keys.split(separator: "+").map(String.init)
        guard let field, let key = parts.last, ["left", "right", "up", "down"].contains(key),
              !parts.contains("ctrl"), field.role == "AXTextArea", !field.web, !field.secure else { return false }
        return ["com.apple.textedit", "com.apple.notes"].contains(field.bundle.lowercased())
    }

    // These controls use Tab to move focus. Editor fields can accept completions
    // even with only a caret, so an unknown or editable role never qualifies.
    static func tabMovesFocus(_ role: String?) -> Bool {
        ["AXButton", "AXCheckBox", "AXRadioButton"].contains(role ?? "")
    }

    // Input is a canonical chord. Control-Tab switches browser tabs.
    static func editsWithKey(_ keys: String) -> Bool {
        guard let key = keys.split(separator: "+").last else { return false }
        switch key {
        case "return", "backspace", "forwarddelete", "space": return true
        case "tab": return !["ctrl+tab", "ctrl+shift+tab"].contains(keys)
        default:
            return key.count == 1 && (!keys.contains("cmd+") || ["v", "x", "z", "y", "b", "i", "u"].contains(key))
        }
    }

    /// `field` is the focused editor, when one is known. `inMenu` is an open
    /// menu or popover, which Escape only closes.
    static func shortcut(_ keys: String, bundle: String, field: RiskControl?, inMenu: Bool = false,
                         inDialog: Bool = false, menuItem: RiskControl? = nil,
                         selection: NSRange? = nil, nativeFocusRole: String? = nil,
                         approvedDestination: Bool = false, returnTarget: RiskControl? = nil,
                         layer: RiskControl? = nil, defaultButton: RiskControl? = nil) -> Self {
        guard let keys = canonicalKeys(keys) else { return .refuse("Unknown shortcut.") }
        guard !protected(bundle) else { return .refuse("Canopy does not operate this app.") }
        guard field?.secure != true else { return .refuse("Canopy does not type into secure fields.") }
        guard !systemKeys.contains(keys) else { return .refuse("Canopy does not use system-wide shortcuts.") }
        let id = bundle.lowercased()
        if id == "com.apple.mail" {
            if keys == "ctrl+cmd+a" { return mailArchiveRefusal }
            if let menuItem, namesArchive(menuItem) {
                guard keys == "cmd+z", isMailArchiveUndo(menuItem) else { return mailArchiveRefusal }
                return press(menuItem)
            }
        }
        let key = keys.split(separator: "+").last
        if id == "com.apple.finder", key == "backspace", keys.contains("cmd+"),
           keys.contains("shift+") || keys.contains("alt+") {
            return .refuse("Canopy cannot permanently delete items.")
        }
        if key == "return", needsReturnBinding(bundle) {
            guard let target = returnTarget ?? field, target.bundle == bundle, !target.secure,
                  field == nil || field == target,
                  ["AXButton", "AXMenuButton", "AXLink", "AXTextField", "AXTextArea", "AXComboBox",
                   "AXMenuItem", "AXSearchField"].contains(target.role) else { return unknownReturn }
            if ["AXButton", "AXLink", "AXMenuButton", "AXMenuItem"].contains(target.role),
               phrase(target.label).isEmpty { return unknownReturn }
            if let refusal = handoff(target, returning: true) { return refusal }
            // An ordinary URL doesn't identify the implicit submit action of a web form.
            // Keep a grounded search eligible for the existing review, never auto-submit.
            if target.web || target.page != nil {
                guard let page = target.page, let url = URLComponents(string: page),
                      ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false,
                      target.isSearchField else { return unknownReturn }
            }
            if inDialog || layer?.surface == .dialog || target.surface == .dialog {
                guard target.surface == .dialog, let layer, layer.bundle == bundle, layer.surface == .dialog,
                      let button = defaultButton, button.bundle == bundle, button.isDefault,
                      button.role == "AXButton", button.surface == .dialog, !button.secure,
                      !phrase(button.label).isEmpty else { return unknownReturn }
                if let refusal = handoff(layer, returning: true) ?? handoff(button, returning: true) { return refusal }
            }
        }
        if key == "return" || (key == "tab" && editsWithKey(keys)) {
            if ["tab", "shift+tab"].contains(keys), field == nil, tabMovesFocus(nativeFocusRole),
               !isBrowser(bundle), !terminalBundles.contains(id), selection == nil { return .run }
            if keys == "return", !inMenu, field?.web != true {
                if !inDialog, ["com.apple.textedit", "com.apple.notes"].contains(id),
                   field?.role == "AXTextArea", selection?.length == 0 {
                    return .run
                }
                if id == "com.apple.preview", field?.role == "AXTextField",
                   normalized(field?.label ?? "") == "page" {
                    return .run
                }
                if !inDialog, id == "com.apple.finder", field?.role == "AXTextField",
                   field?.subrole != "AXSearchField" {
                    return .run
                }
                if !inDialog, id == "com.apple.reminders", field?.role == "AXTextField",
                   normalized(field?.label ?? "") == "title" {
                    return .run
                }
            }
            let warning = key == "return" ? "Return can insert a new line or submit." : "This key can insert a tab, change indentation or accept a suggestion."
            return .ask(selection?.length == 0 ? warning : warning + " This may replace the selected text.")
        }
        switch keys {
        // A previous write does not prove that Pip owns the app's top undo entry.
        case "cmd+z", "shift+cmd+z", "cmd+y": return .ask("This may undo or redo your work.")
        case "backspace", "forwarddelete": return .ask("This may delete or discard something.")
        case "cmd+v": return .ask("Canopy cannot see what would be pasted.")
        case "cmd+w", "cmd+q": return .ask("Closing this may discard unsaved changes.")
        case "cmd+s":
            if approvedDestination, !inMenu, !inDialog,
               ["com.apple.textedit", "com.apple.mail"].contains(id) {
                return .run
            }
            return .ask("Saving replaces the previous version.")
        case "escape":
            return inMenu ? .run : .ask("Escape may discard what is open.")
        case _ where !inMenu && !inDialog && movesCaret(keys, in: field): return .run
        case _ where isBrowser(bundle) && ["cmd+l", "cmd+[", "cmd+]", "shift+cmd+[", "shift+cmd+]"].contains(keys): return .run
        // The chord means whatever this app's own menu says it means. An unknown
        // or risky item asks under its real name, in the same words as the menu.
        case _ where menuKey(keys) != nil:
            if ["cmd+b", "cmd+i", "cmd+u"].contains(keys), field == nil || !textEditors.contains(id) { break }
            guard !inMenu, !inDialog, !isBrowser(bundle), field?.web != true,
                  let item = menuItem, item.bundle == bundle, !item.web, item.role == "AXMenuItem",
                  item.surface == .menu, item.menuBar != nil else {
                return .ask("Canopy cannot verify what this shortcut does here.")
            }
            return MenuPath.risk(item, parents: item.menuParents)
        case "pageup", "pagedown", "home", "end":
            guard !terminalBundles.contains(id) else { break }
            return .run
        case "ctrl+tab", "ctrl+shift+tab":
            if isBrowser(bundle) { return .run }
        default: break
        }
        return .ask("Canopy cannot be sure what this shortcut does here.")
    }
}

extension ActionRisk {
    enum Route {
        case text, button, shortcut, menu, choice, pixel, navigation, manipulation, mail, everyday
        case activate, newDocument, window, slider, reviewedGesture, visual, inspection
    }

    /// A peer can narrow the supported actions, never opt out of risk checks.
    /// Fixed operations have their own native predicates. No generic key or
    /// pointer fallback is available when a command fails its predicate.
    static func route(_ action: DesktopAction, bundle: String, general: Bool, reviewedEdit: Bool = false) -> Route? {
        guard !protected(bundle), action.args.review == nil ||
              (general && action.args.review == "required") else { return nil }
        if ManipulationDispatch.kinds.contains(action.kind) { return general ? .manipulation : nil }
        switch action.kind {
        case "type", "ax_set": return general || reviewedEdit ? .text : nil
        case "click", "ax_press": return .button
        case "everyday":
            guard general, action.element == nil, let intent = EverydayIntent(signed: action.args),
                  bundle == intent.bundle else { return nil }
            return .everyday
        case "mail": return general && bundle == "com.apple.mail" ? .mail : nil
        case "menu": return .menu
        case "press": return .shortcut
        case "select": return .choice
        case "focus", "scroll": return .navigation
        case "pixel_click": return general ? .pixel : nil
        default: break
        }
        guard action.args.review == nil else { return nil }
        switch action.kind {
        case "open": return .activate
        case "new_document": return .newDocument
        case "move_window", "minimize", "maximize": return .window
        case "drag": return .slider
        case "reviewed_click", "reviewed_drag": return .reviewedGesture
        case "lesson_press", "visual_click": return .visual
        case "inspect", "verify": return .inspection
        default: return nil
        }
    }

    static func focus(_ control: RiskControl) -> Self {
        guard control.focusOnly, ["AXTextField", "AXTextArea", "AXComboBox"].contains(control.role),
              press(control) == .run else { return .refuse("Focus requires an ordinary text field.") }
        return .run
    }

    static func slider(_ control: RiskControl) -> Self {
        guard control.role == "AXSlider", !control.web, !control.secure, !control.sensitiveWord,
              !control.label.isEmpty, ([control.label] + control.hints).allSatisfy({
                  danger(in: $0) == nil && !AXControlPolicy.humanCheck(in: $0)
              }) else { return .refuse("Cannot verify this slider.") }
        return .run
    }

    // MARK: - General Desktop Manipulation Risk Boundaries

    /// Risk classification for general visual/coordinate operations on inaccessible elements.
    /// Visual coordinates never run silently; protected apps, secure elements, and human checks are refused.
    static func visualCoordinate(
        bundle: String,
        description: String,
        operation: VisualCoordinateOperation,
        hasSensitiveWord: Bool = false,
        isSecure: Bool = false
    ) -> Self {
        guard !isSecure, !hasSensitiveWord else {
            return .refuse("Canopy does not operate visually on secure or private content.")
        }
        guard !protected(bundle) else {
            return .refuse("Canopy does not operate this app.")
        }
        guard !AXControlPolicy.humanCheck(in: description) else {
            return .refuse("Complete human verification yourself.")
        }
        guard !disguised(description) else {
            return .ask("Canopy cannot verify what is at this visual coordinate.")
        }
        if let reason = danger(in: description) {
            return .ask(reason)
        }
        switch operation {
        case .move:
            return .ask("Confirm moving the pointer to an unlabelled visual coordinate.")
        case .scroll:
            return .ask("Confirm scrolling at an unlabelled visual coordinate.")
        case .drag:
            return .ask("Confirm dragging from an unlabelled visual coordinate.")
        case .click:
            return .ask("Canopy cannot read an accessible control at this coordinate. Confirm before clicking.")
        }
    }

    /// Risk classification for validated URLs (`http`, `https`, `mailto`).
    static func openURL(_ url: URL) -> Self {
        guard let scheme = url.scheme?.lowercased(),
              OpenTargetValidator.allowedURLSchemes.contains(scheme) else {
            return .refuse("Unsupported URL scheme.")
        }
        if scheme == "mailto" {
            return .ask("This opens a mail draft to \(url.path).")
        }
        guard let host = url.host?.lowercased(), !host.isEmpty else {
            return .refuse("Invalid URL host.")
        }
        if let dangerReason = danger(in: url.path) {
            return .ask(dangerReason)
        }
        return .ask("Confirm opening \(scheme)://\(host).")
    }

    /// Risk classification for validated local home-directory folders.
    static func openFolder(_ path: String) -> Self {
        guard !path.isEmpty else { return .refuse("Folder path is empty.") }
        let short = (path as NSString).abbreviatingWithTildeInPath
        return .ask("Confirm opening folder \(short) in Finder.")
    }

    /// Risk classification for canvas manipulation primitives.
    static func canvas(_ request: CanvasRequest, hasSensitiveContent: Bool = false) -> Self {
        guard !hasSensitiveContent else {
            return .refuse("Canopy does not manipulate canvases containing private or secure content.")
        }
        guard !protected(request.surface.target.bundleID) else {
            return .refuse("Canopy does not operate this app.")
        }
        switch request.operation {
        case .drawStrokes:
            return .ask("Confirm drawing the requested strokes on the canvas.")
        case .dragDraw:
            return .ask("Confirm drawing a stroke on the canvas.")
        case .resize:
            return .ask("Confirm resizing the canvas selection or element.")
        case .pan, .zoom, .marqueeSelect:
            return request.reviewRequired
                ? .ask("This canvas step was flagged for your approval.")
                : .run
        }
    }
}
