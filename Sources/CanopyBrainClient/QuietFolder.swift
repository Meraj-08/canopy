import Foundation

/// A folder this task made with File > New Folder, while its name is being edited.
/// It is known by its identity on disk, never by its name.
struct MadeFolder: Equatable, Sendable {
    struct Identity: Equatable, Sendable {
        let device: Int32
        let node: UInt64
    }

    let parent: URL
    /// The name the Finder gave it.
    let name: String
    let identity: Identity
    /// The name this task typed and read back.
    var typed: String?

    /// Looks at one path only. Listing a folder could make macOS ask for access.
    static func identity(at url: URL, notBefore start: Date? = nil) -> Identity? {
        var facts = stat()
        guard lstat(url.path, &facts) == 0, facts.st_mode & S_IFMT == S_IFDIR else { return nil }
        if let start {
            let born = Double(facts.st_birthtimespec.tv_sec) + Double(facts.st_birthtimespec.tv_nsec) / 1e9
            // A folder that already holds something was made from the user's own files.
            guard born >= start.timeIntervalSince1970, facts.st_nlink == 2 else { return nil }
        }
        return Identity(device: facts.st_dev, node: facts.st_ino)
    }

    /// Only a path that is certainly unused is free.
    static func isFree(_ url: URL) -> Bool {
        var facts = stat()
        errno = 0
        return lstat(url.path, &facts) == -1 && errno == ENOENT
    }

    init?(parent: URL, name: String, since start: Date) {
        guard Self.isOnePart(name), let identity = Self.identity(at: parent.appending(path: name), notBefore: start) else { return nil }
        self.parent = parent
        self.name = name
        self.identity = identity
    }

    var isUntouched: Bool { Self.identity(at: parent.appending(path: name)) == identity }

    /// Still the same folder, still with its first name, and nothing else has the new one.
    func canBeNamed(_ text: String) -> Bool {
        typed == nil && Self.isPlainName(text) && isUntouched && Self.isFree(parent.appending(path: text))
    }

    /// Return only commits the name that was typed and read back.
    func canCommit(_ shown: String?) -> Bool {
        guard let typed, shown == typed else { return false }
        return isUntouched && Self.isFree(parent.appending(path: typed))
    }

    var isNamed: Bool { typed.map { Self.identity(at: parent.appending(path: $0)) == identity } == true }

    private static func isOnePart(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains(":")
    }

    static func isPlainName(_ text: String) -> Bool {
        guard isOnePart(text), !text.contains("."), text.utf8.count <= 200,
              text.first?.isWhitespace == false, text.last?.isWhitespace == false,
              PromptInjectionFilter().redactSecrets(text).redactionCount == 0 else { return false }
        return text.unicodeScalars.allSatisfy {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned: false
            default: true
            }
        }
    }
}

/// Menu items and exact controls that may run without a question, by app, menu and full title.
/// Similar titles are different commands: "New Folder with Selection" moves files.
enum QuietMenu {
    /// A reused connection must not carry intent into another broker grant.
    struct PendingView {
        private var pending: (grantID: UUID, view: RequestedView)?

        mutating func bind(_ view: RequestedView?, grantID: UUID) {
            pending = view.map { (grantID, $0) }
        }

        mutating func clear() { pending = nil }

        mutating func take(grantID: UUID?) -> RequestedView? {
            defer { clear() }
            guard let pending, pending.grantID == grantID else { return nil }
            return pending.view
        }
    }

    /// Only a local typed submission can create this. Retain no request text.
    /// The observation identifies the app instance, window and document.
    struct RequestedView {
        let label: String
        let inverse: String
        private let observation: UUID
        private let revision: UInt64
        let deadline: ContinuousClock.Instant

        init?(_ request: String, observation: UUID, revision: UInt64, now: ContinuousClock.Instant = .now) {
            guard request.utf8.allSatisfy({ $0 < 128 }) else { return nil }
            switch request.lowercased() {
            case "show markup toolbar", "show markup toolbar in preview", "show the markup toolbar in preview":
                label = "Show Markup Toolbar"
                inverse = "Hide Markup Toolbar"
            case "hide markup toolbar", "hide markup toolbar in preview":
                label = "Hide Markup Toolbar"
                inverse = "Show Markup Toolbar"
            default: return nil
            }
            self.observation = observation
            self.revision = revision
            deadline = now + .seconds(30)
        }

        func matches(_ action: DesktopAction) -> Bool {
            let args = action.args
            return action.kind == "menu" && action.element == nil && args.target == "View" && args.value == label &&
                args.review == nil && !args.hasRepeat && !args.hasExtendedManipulation &&
                args.text == nil && args.keys == nil && args.app == nil && args.position == nil &&
                args.button == nil && args.expect == nil && args.x == nil && args.y == nil &&
                args.dx == nil && args.dy == nil && args.count == nil && args.ms == nil
        }

        /// A near match (including an ellipsis) is a different command.
        func uniqueIndex(in titles: [String], after: Bool) -> Int? {
            let names = [label.lowercased(), inverse.lowercased()]
            let candidates = titles.indices.filter {
                names.contains(ActionRisk.normalized(titles[$0]).trimmingCharacters(in: CharacterSet(charactersIn: ".… ")))
            }
            guard candidates.count == 1, let index = candidates.first,
                  titles[index] == (after ? inverse : label) else { return nil }
            return index
        }

        var expired: Bool { ContinuousClock.now >= deadline }

        func current(observation: UUID, revision: UInt64?, now: ContinuousClock.Instant = .now) -> Bool {
            observation == self.observation && revision == self.revision && now < deadline
        }
    }

    private static let items: [String: [String: Set<String>]] = [
        "com.apple.finder": ["File": ["New Finder Window", "New Tab"], "View": ["as Icons", "as List", "as Columns", "as Gallery"],
                             "Window": ["Show Next Tab", "Show Previous Tab"]],
        "com.apple.TextEdit": ["File": ["New"]],
        "com.apple.Notes": ["File": ["New Note"]],
        "com.apple.reminders": ["File": ["New Reminder"]],
        "com.apple.mail": ["File": ["New Message"]],
        "com.apple.Preview": ["View": ["Thumbnails", "Hide Sidebar", "Single Page", "Two Pages", "Continuous Scroll",
                                       "Zoom In", "Zoom Out", "Actual Size", "Table of Contents", "Contact Sheet"],
                              "Go": ["First Page", "Last Page"]]
    ]

    /// One level of submenu only: app -> top menu -> submenu -> exact full title.
    private static let submenus: [String: [String: [String: Set<String>]]] = [
        "com.apple.TextEdit": ["Edit": ["Find": ["Find…", "Find...", "Find Next", "Find Previous"]]],
        "com.apple.Safari": ["Edit": ["Find": ["Find…", "Find..."]]]
    ]

    static func isNewFolder(_ item: RiskControl) -> Bool {
        item.bundle == "com.apple.finder" && item.menuBar == "File" && item.label == "New Folder"
    }

    static func isNewTextEditDocument(_ item: RiskControl) -> Bool {
        item.bundle == "com.apple.TextEdit" && item.menuBar == "File" && item.label == "New"
    }

    static func isNewMailMessage(_ item: RiskControl) -> Bool {
        item.bundle == "com.apple.mail" && item.menuBar == "File" && item.label == "New Message"
    }

    /// AXMenuItemCmdModifiers bitmask for Command, Shift and Option chords.
    /// Zero means Command alone; bit 0 is Shift, bit 1 is Option.
    static func expectedAXModifiers(for canonicalKeys: String) -> Int? {
        let parts = canonicalKeys.split(separator: "+").map(String.init)
        guard parts.count >= 2, let key = parts.last, key.count == 1 else { return nil }
        let mods = Set(parts.dropLast())
        guard mods.contains("cmd"), !mods.contains("ctrl"),
              mods.isSubset(of: ["cmd", "shift", "alt"]) else { return nil }
        return (mods.contains("shift") ? 1 : 0) | (mods.contains("alt") ? 2 : 0)
    }

    /// An exact native title can resolve an unknown action, but cannot explain
    /// away conflicting AX evidence, even in an Apple-signed process.
    private static func unambiguous(_ control: RiskControl) -> Bool {
        guard !control.web, control.page == nil, control.url == nil, !control.isChoice,
              !control.isDefault, !control.secure, !control.sensitiveWord else { return false }
        return ([control.label, control.identifier] + control.hints).allSatisfy {
            $0.count <= 512 && !ActionRisk.disguised($0) && ActionRisk.danger(in: $0) == nil
                && !AXControlPolicy.humanCheck(in: $0)
        }
    }

    /// `privateFolder` is whether nobody else can see the folder in the window.
    /// Reuses `MenuPath.risk` so submenu restrictions stay enforced.
    static func risk(_ item: RiskControl, submenu: String? = nil, parents: [String] = [], appleSigned: Bool,
                     windowClear: Bool, privateFolder: Bool,
                     requestedView: RequestedView? = nil) -> ActionRisk {
        let effectiveParents = parents.isEmpty ? (submenu.map { [$0] } ?? []) : parents
        let usual = MenuPath.risk(item, parents: effectiveParents)
        if case .refuse = usual { return usual }
        guard unambiguous(item), item.menuParents.isEmpty || item.menuParents == effectiveParents else {
            return usual.raised(to: .ask("Check the menu item and its location before choosing it."))
        }
        if isNewFolder(item), effectiveParents.isEmpty {
            guard appleSigned, windowClear, privateFolder else {
                return usual.raised(to: .ask("Others may see a new folder here."))
            }
            return usual
        }
        if item.bundle == "com.apple.Safari", item.role == "AXMenuItem", item.surface == .menu {
            guard appleSigned, windowClear, item.menuBar == "Edit", effectiveParents == ["Find"],
                  ["Find…", "Find..."].contains(item.label) else {
                return usual.raised(to: .ask("Check this Safari menu item before choosing it."))
            }
            return .run
        }
        // Tightens ActionRisk's reversible "new reminder" match so only Apple-signed
        // Reminders > File > New Reminder runs silently.
        if item.role == "AXMenuItem", item.surface == .menu,
           ActionRisk.normalized(item.label) == "new reminder" {
            guard appleSigned, windowClear, item.bundle == "com.apple.reminders",
                  item.menuBar == "File", effectiveParents.isEmpty, item.label == "New Reminder" else {
                return usual.raised(to: .ask("Check this menu item before choosing it."))
            }
            return .run
        }
        guard appleSigned, windowClear, item.role == "AXMenuItem", item.surface == .menu,
              let menu = item.menuBar else { return usual }
        if let requestedView, !requestedView.expired, effectiveParents.isEmpty, item.bundle == "com.apple.Preview",
           menu == "View", item.label == requestedView.label, !item.focusOnly { return .run }
        if !effectiveParents.isEmpty {
            guard effectiveParents.count == 1 else { return usual }
            return submenus[item.bundle]?[menu]?[effectiveParents[0]]?.contains(item.label) == true ? .run : usual
        }
        return items[item.bundle]?[menu]?.contains(item.label) == true ? .run : usual
    }

    /// Named window buttons in Apple-signed apps allowed by section 1.
    static func buttonRisk(_ control: RiskControl, among twins: AXSameLabel? = nil, appleSigned: Bool,
                           windowClear: Bool, windowTitle: String) -> ActionRisk {
        let usual = ActionRisk.drivePress(control, among: twins)
        if case .refuse = usual { return usual }
        guard control.role == "AXButton" else { return usual }
        if ActionRisk.normalized(control.label) == "new reminder" {
            guard appleSigned, windowClear, control.bundle == "com.apple.reminders",
                  control.label == "New Reminder", control.surface == .window,
                  unambiguous(control), twins == nil else {
                return usual.raised(to: .ask("Check this button before pressing it."))
            }
            return .run
        }
        guard appleSigned, windowClear, control.surface == .window, twins == nil, unambiguous(control) else { return usual }
        if ["com.apple.systempreferences", "com.apple.systemsettings"].contains(control.bundle),
           control.label == "About", windowTitle == "General" { return .run }
        return usual
    }
}
