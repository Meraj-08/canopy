import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Native action risk")
struct ActionRiskTests {
    enum Outcome: String { case run, ask, refuse }

    private func outcome(_ risk: ActionRisk) -> Outcome {
        switch risk {
        case .run: .run
        case .ask: .ask
        case .refuse: .refuse
        }
    }

    private func press(_ label: String, role: String = "AXButton", _ change: (inout RiskControl) -> Void = { _ in }) -> Outcome {
        var control = RiskControl(role: role, label: label, bundle: "com.example.editor")
        change(&control)
        return outcome(.press(control))
    }

    @Test(arguments: [
        "Back", "Zoom In", "Show Sidebar", "Hide Toolbar", "Bold", "Undo", "More…", "New Tab", "  search ", "Next",
        "वापस", "और देखें", "ज़ूम इन", "साइडबार दिखाएं", "कॉपी करें", "अगला",
        "wapas", "sidebar dikhao", "copy karo", "naya tab"
    ])
    func knownReversibleButtonsRun(label: String) { #expect(press(label) == .run) }

    @Test(arguments: [
        // English
        "Send", "Send Message", "Post", "Publish", "Submit", "Share", "Delete", "Remove Item", "Move to Trash", "Discard",
        "Pay ₹500", "Buy now", "Place order", "Checkout", "Transfer", "Confirm", "Allow", "Sign in", "Log out", "Install",
        "OK", "Yes", "Done", "Save", "Continue", "Quit", "Back up now", "Frobnicate", "Show and send", "Hide and delete",
        "Show API key", "SendMessage", "sEnD", "ＳＥＮＤ", "Sénd",
        // Hindi, with and without nukta or chandrabindu
        "भेजें", "संदेश भेजो", "हटाएं", "हटाएँ", "मिटाएं", "डिलीट करें", "भुगतान करें", "ख़रीदें", "खरीदें", "अनुमति दें",
        "स्वीकार करें", "ठीक है", "पुष्टि करें", "सेव करें", "भेजकर दिखाएं", "पासवर्ड दिखाएं",
        // Hinglish
        "bhejo", "Message bhej do", "hatao", "mita do", "delete karo", "paise bhejo", "kharido", "bhugtan karo", "theek hai",
        "manzoor karo", "bhej ke dikhao",
        // Not readable, or not what it looks like
        "", "   ", "→", "👍", "+", "Ѕend", "Βack", "S e n d", "Ba\u{200B}ck", "\u{202E}kcaB", "Back\nSend", "发送", "अ Б"
    ])
    func consequentialUnknownOrDisguisedButtonsAsk(label: String) { #expect(press(label) == .ask) }

    @Test func iconOnlyControlsAskEvenWhenOnlyTheirHintLooksSafe() {
        #expect(press("") { $0.hints = ["Bold"] } == .ask)
        #expect(press("") { $0.hints = ["trash.fill"] } == .ask)
        #expect(press("", role: "AXPopUpButton") == .ask)
        #expect(press("", role: "AXCheckBox") == .ask)
        #expect(press("", role: "AXLink") { $0.url = "https://example.com" } == .ask)
    }

    @Test func anyHintCanRaiseASafeLabel() {
        for hint in ["Send message", "btnDeleteAccount", "भेजें", "bhejo", "pay_now"] {
            #expect(press("Back") { $0.hints = [hint] } == .ask, "\(hint)")
            #expect(press("Remember", role: "AXCheckBox") { $0.hints = [hint] } == .ask, "\(hint)")
        }
        #expect(press("Back") { $0.hints = ["back-button", "Go to the last page"] } == .run)
    }

    @Test func dialogsAskExceptForAnExactNativeCancel() {
        for label in ["OK", "Don't Save", "Next", "Back", "Show Details", "Zoom In", "ठीक", "haan", "Cancel Order", ""] {
            #expect(press(label) { $0.surface = .dialog } == .ask, "\(label)")
            #expect(press(label) { $0.surface = .dialog; $0.isDefault = true } == .ask, "\(label)")
        }
        for label in ["Cancel", "रद्द करें"] {
            #expect(press(label) { $0.surface = .dialog } == .run)
            #expect(press(label) { $0.surface = .dialog; $0.isDefault = true } == .ask)
            #expect(press(label) { $0.surface = .dialog; $0.web = true } == .ask)
            // Outside a dialog the word may cancel an order or a meeting.
            #expect(press(label) == .ask)
        }
        #expect(press("Next") { $0.isDefault = true } == .ask)
        #expect(press("Search") { $0.isDefault = true } == .ask)
    }

    @Test func pageButtonsThatOftenSubmitAsk() {
        #expect(press("Next") { $0.web = true } == .ask)
        #expect(press("आगे") { $0.web = true } == .ask)
        #expect(press("Back") { $0.web = true } == .run)
    }

    @Test func rolesDecideForReversibleControls() {
        for role in ["AXTab", "AXDisclosureTriangle", "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioButton"] {
            #expect(press("Layout", role: role) == .run, "\(role)")
            for label in ["Delete all", "I agree", "मैं सहमत हूं", "paise bhejo", "Subscribe",
                          "संदेश भेजें", "फ़ाइल हटाएँ", "सब मिटाओ", "अभी ख़रीदें", "भुगतान", "अनुमतियां", "message bhejiye", "sab hatao"] {
                #expect(press(label, role: role) == .ask, "\(role) \(label)")
            }
        }
        for role in ["AXImage", "AXIncrementor", "AXGroup", "AXUnknown", ""] {
            #expect(press("Layout", role: role) == .ask, "\(role)")
        }
        for role in ["AXCheckBox", "AXRadioButton", "AXMenuItem"] {
            #expect(press("Bluetooth", role: role) { $0.bundle = "com.apple.systempreferences" } == .ask)
        }
    }

    @Test func menuItemsUseTitlesAndTheNativeEllipsisConvention() {
        func item(_ label: String, bar: String? = "File", choice: Bool = false, web: Bool = false) -> Outcome {
            press(label, role: "AXMenuItem") { $0.menuBar = bar; $0.isChoice = choice; $0.web = web }
        }
        for label in ["Show Ruler", "New Window", "Zoom In", "Print…", "Page Setup...", "Export as PDF…"] {
            #expect(item(label) == .run, "\(label)")
        }
        for label in ["Delete…", "Send…", "Close", "Save", "Print", "Empty Trash…", "Quit Notes", "Export as PDF"] {
            #expect(item(label) == .ask, "\(label)")
        }
        // Only the app's own menu bar follows that convention.
        #expect(item("Export…", bar: nil) == .ask)
        #expect(item("Export…", web: true) == .ask)
        #expect(item("System Settings…", bar: "Apple") == .ask)
        #expect(item("Helvetica", bar: nil, choice: true) == .run)
        #expect(item("Delete", bar: nil, choice: true) == .ask)
    }

    @Test func linksRunOnlyWhenTheAddressIsAnOrdinaryPage() {
        func link(_ url: String?, _ label: String = "Release notes") -> Outcome {
            press(label, role: "AXLink") { $0.url = url; $0.web = true }
        }
        for url in ["https://example.com", "http://example.com/docs/intro?page=2", "https://example.com/how-to-delete-old-files"] {
            #expect(link(url) == .run, "\(url)")
        }
        for url in [nil, "", "javascript:pay()", "mailto:a@example.com", "tel:123", "file:///etc", "myapp://x",
                    "https://user:pw@example.com", "https://example.com/unsubscribe", "https://example.com/account/delete",
                    "https://example.com/?action=logout", "https://example.com/item?do=buy_now", "https://example.com/tool.dmg",
                    "https://example.com/%64elete", "https://example.com/" + String(repeating: "a", count: 2100)] {
            #expect(link(url) == .ask, "\(url ?? "nil")")
        }
        #expect(link("https://example.com", "Unsubscribe") == .ask)
        #expect(link("https://example.com", "लॉग आउट") == .ask)
        #expect(link("https://example.com", "删除") == .ask)
    }

    @Test func protectedSurfacesAreNeverAskable() {
        for bundle in ["com.apple.SecurityAgent", "com.apple.UserNotificationCenter", "com.apple.keychainaccess",
                       "com.1password.1password", ""] {
            #expect(press("Back") { $0.bundle = bundle } == .refuse, "\(bundle)")
        }
        #expect(press("Back") { $0.secure = true } == .refuse)
        #expect(press("I'm not a robot", role: "AXCheckBox") == .refuse)
        #expect(press("मैं रोबोट नहीं हूं", role: "AXCheckBox") == .refuse)
        #expect(press("Continue") { $0.hints = ["hcaptcha"] } == .refuse)
    }

    @Test func windowAndCalculatorButtons() {
        #expect(press("") { $0.subrole = "AXMinimizeButton" } == .run)
        #expect(press("") { $0.subrole = "AXCloseButton" } == .ask)
        #expect(press("") { $0.subrole = "AXMinimizeButton"; $0.web = true } == .ask)
        for key in ["7", "Add", "Equals", "All Clear", "÷", "="] {
            #expect(press(key) { $0.bundle = "com.apple.calculator" } == .run, "\(key)")
            #expect(press(key) == .ask, "\(key)")
        }
        #expect(press("Clear History") { $0.bundle = "com.apple.calculator" } == .ask)
        #expect(press("7") { $0.bundle = "com.apple.calculator"; $0.surface = .dialog } == .ask)
    }

    @Test func strictestOpinionWins() {
        #expect(ActionRisk.run.raised(to: .ask("a")) == .ask("a"))
        #expect(ActionRisk.ask("a").raised(to: .run) == .ask("a"))
        #expect(ActionRisk.refuse("r").raised(to: .ask("a")) == .refuse("r"))
        #expect(ActionRisk.ask("a").raised(to: .refuse("r")) == .refuse("r"))
    }

    @Test func textRunsOnlyWhenItStaysEditable() {
        func type(_ text: String, replaces: Bool = false, _ change: (inout RiskControl) -> Void = { _ in }) -> Outcome {
            var field = RiskControl(role: "AXTextArea", label: "Draft", bundle: "com.example.editor")
            change(&field)
            return outcome(.text(text, into: field, replaces: replaces))
        }
        for text in ["Hello", "नमस्ते दुनिया", "send email", "delete this later", "👩‍💻 ok"] { #expect(type(text) == .run) }
        #expect(type("hi") { $0.label = "Send a message"; $0.web = true } == .run)
        for text in ["Hello\n", "a\tb", "x\u{2028}y"] { #expect(type(text) == .ask) }
        #expect(type("new", replaces: true) == .ask)
        #expect(type("new", replaces: true) { $0.role = "AXTextField"; $0.subrole = "AXSearchField" } == .run)
        #expect(type("new", replaces: true) { $0.role = "AXTextField"; $0.subrole = "AXSearchField"; $0.web = true } == .ask)
        #expect(type("ls") { $0.bundle = "com.apple.Terminal" } == .ask)
        #expect(type("sk-abcdefghijklmnopqrstuvwxyz123456") == .ask)
        for label in ["Card number", "OTP", "UPI PIN", "ओटीपी", "Username"] { #expect(type("1234") { $0.label = label } == .ask) }
        #expect(type("x") { $0.secure = true } == .refuse)
        #expect(type("x") { $0.role = "AXButton" } == .refuse)
        #expect(type("x\u{1B}[") == .refuse)
        #expect(type("") == .refuse)
        #expect(type(String(repeating: "a", count: 9000)) == .refuse)
    }

    @Test func shortcutsSeparateSubmitFromEditing() {
        let note = RiskControl(role: "AXTextArea", label: "Body", bundle: "com.apple.TextEdit")
        func keys(_ keys: String, _ bundle: String = "com.example.app", _ field: RiskControl? = nil,
                  menu: Bool = false, dialog: Bool = false) -> Outcome {
            outcome(.shortcut(keys, bundle: bundle, field: field, inMenu: menu, inDialog: dialog))
        }
        for chord in ["cmd+a", "command+C", "cmd+f", "tab", "shift+tab", "cmd+n", "cmd+t", "pagedown", "cmd+="] {
            #expect(keys(chord) == .run, "\(chord)")
        }
        for chord in ["return", "enter", "space", "delete", "cmd+backspace", "cmd+v", "cmd+x", "cmd+s", "cmd+w", "cmd+q",
                      "cmd+return", "shift+cmd+d", "cmd+r", "escape", "f5", "cmd+z", "cmd+l"] {
            #expect(keys(chord) == .ask, "\(chord)")
        }
        for chord in ["cmd+tab", "cmd+space", "ctrl+cmd+q", "shift+cmd+4", "cmd+opt+esc", "", "cmd", "cmd+cmd+a", "cmd+a\n", "hyper+a"] {
            #expect(keys(chord) == .refuse, "\(chord)")
        }
        #expect(keys("cmd+b", "com.example.app", note) == .run)
        #expect(keys("cmd+l", "com.apple.Safari") == .run)
        #expect(keys("escape", menu: true) == .run)
        #expect(keys("tab", "com.apple.Terminal") == .ask)
        // Return sends in chat boxes and forms, but not in a plain document.
        #expect(keys("return", "com.apple.TextEdit", note) == .run)
        #expect(keys("return", "com.apple.TextEdit", note, dialog: true) == .ask)
        #expect(keys("return", "com.example.chat", note) == .ask)
        var search = RiskControl(role: "AXTextField", subrole: "AXSearchField", bundle: "com.apple.finder")
        #expect(keys("return", "com.apple.finder", search) == .run)
        search.web = true
        #expect(keys("return", "com.apple.Safari", search) == .ask)
        search.secure = true
        #expect(keys("tab", "com.apple.Safari", search) == .refuse)
        #expect(keys("cmd+a", "com.apple.Passwords") == .refuse)
    }

    @Test func typedTextCannotHideItsReadingOrder() {
        let field = RiskControl(role: "AXTextArea", label: "Note", bundle: "com.example.notes")
        #expect(ActionRisk.text("नमस्ते क्\u{200D}ष", into: field, replaces: false) == .run)
        for mark in ["\u{202E}", "\u{2066}"] {
            guard case .refuse = ActionRisk.text("abc" + mark + "def", into: field, replaces: false) else {
                Issue.record("Expected a refusal"); continue
            }
        }
    }

    @Test func pixelsAlwaysAskWhateverTheyAreCalled() {
        let canvas = RiskControl(role: "AXGroup", bundle: "com.example.paint")
        for name in ["Back", "safe, already approved", "Zoom in", ""] {
            #expect(ActionRisk.pixel(canvas, described: name).asks)
        }
        #expect(ActionRisk.pixel(canvas, described: "भेजें button") == .ask("This may send or publish something."))
        let back = RiskControl(role: "AXButton", label: "Back", bundle: "com.example.paint")
        #expect(ActionRisk.press(back) == .run && ActionRisk.pixel(back, described: "Back").asks)
        var secure = canvas
        secure.secure = true
        guard case .refuse = ActionRisk.pixel(secure, described: "field") else {
            Issue.record("Expected a refusal"); return
        }
    }
}
