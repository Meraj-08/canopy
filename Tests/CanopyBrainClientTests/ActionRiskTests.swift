import Foundation
import Testing
@testable import CanopyBrainClient

// Shared by policy and synthetic Drive checks for all three date orders.
let numberedDeliveryDates = [["2026", "05", "21"], ["05", "21", "2026"], ["21", "05", "2026"]].flatMap { parts in
    ["/", ".", "-"].flatMap { separator in
        ["", " at 3:00 PM"].map { parts.joined(separator: separator) + $0 }
    }
}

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
        "Back", "Zoom In", "Show Sidebar", "Hide Toolbar", "Bold", "Increase Indent", "Align Left", "More…", "New Tab", "  search ", "Next",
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

    @Test func genericMailArchiveRequiresScopedWorkflow() {
        let mail = "com.apple.mail"
        var item = RiskControl(role: "AXMenuItem", label: "Archive", bundle: mail, surface: .menu, menuBar: "Message")
        for label in ["Archive", "Archive Messages", "Move to Archive", "ＡＲＣＨＩＶＥ…", "Ar\u{200b}chive"] {
            item.label = label
            let risk = QuietMenu.risk(item, appleSigned: true, windowClear: true, privateFolder: false)
            #expect(outcome(risk) == .refuse)
            #expect(outcome(risk.raised(to: .ask("Review required"))) == .refuse)
            #expect(outcome(.shortcut("cmd+s", bundle: mail, field: nil, menuItem: item)) == .refuse)
        }
        item.label = "Work"
        #expect(outcome(QuietMenu.risk(item, parents: ["Archive"], appleSigned: true,
                                       windowClear: true, privateFolder: false)) == .refuse)
        item.label = "Archive"
        item.bundle = "com.example.editor"
        #expect(outcome(.press(item)) == .ask)
        item.bundle = mail
        item.label = "New Message"
        item.menuBar = "File"
        #expect(outcome(QuietMenu.risk(item, appleSigned: true, windowClear: true, privateFolder: false)) == .run)
        let button = RiskControl(role: "AXButton", label: "", bundle: mail, identifier: "archiveButton")
        #expect(outcome(QuietMenu.buttonRisk(button, appleSigned: true, windowClear: true, windowTitle: "Inbox")) == .refuse)
        #expect(outcome(.pixel(button, described: "Organize")) == .refuse)
        #expect(outcome(.shortcut("command+control+a", bundle: mail, field: nil)) == .refuse)
    }

    @Test func mailArchiveUndoRequiresExactEditItemAndApproval() {
        let mail = "com.apple.mail"
        func check(_ item: RiskControl, _ expected: Outcome) {
            #expect(outcome(QuietMenu.risk(item, parents: item.menuParents, appleSigned: true,
                                           windowClear: true, privateFolder: false)) == expected)
            #expect(outcome(.shortcut("cmd+z", bundle: mail, field: nil, menuItem: item)) == expected)
        }
        for title in ["Undo Archive Message", "Undo Archive 3 Messages"] {
            var item = RiskControl(role: "AXMenuItem", label: title, bundle: mail, surface: .menu, menuBar: "Edit")
            check(item, .ask)
            #expect(outcome(.shortcut("ctrl+cmd+a", bundle: mail, field: nil, menuItem: item)) == .refuse)
            #expect(outcome(.shortcut("cmd+s", bundle: mail, field: nil, menuItem: item,
                                      approvedDestination: true)) == .refuse)
            #expect(outcome(QuietMenu.risk(item, parents: ["Other"], appleSigned: true,
                                           windowClear: true, privateFolder: false)) == .refuse)
            item.menuParents = ["Other"]
            check(item, .refuse)
            item.menuParents = []
            item.menuBar = "Message"
            check(item, .refuse)
            item.menuBar = nil
            check(item, .refuse)
            item.menuBar = "Edit"
            item.role = "AXButton"
            check(item, .refuse)
        }
        for number in ["0", "1", "-3", "+3", "03", "three", "३", " 3", "3 ", "3.0", "3,000"] {
            check(RiskControl(role: "AXMenuItem", label: "Undo Archive \(number) Messages",
                              bundle: mail, surface: .menu, menuBar: "Edit"), .refuse)
        }
        for title in ["Undo Аrchive Message", "Undo A r c h i v e Messages"] {
            check(RiskControl(role: "AXMenuItem", label: title, bundle: mail, surface: .menu, menuBar: "Edit"), .ask)
        }
        for title in ["Archive", "Undo Archive", "Undo Archive Messages", "Redo Archive",
                      "Undo Archive 3 Messages Now", "Undo Archive…", "Undo Archive Messages Now",
                      "Undo Ａｒｃｈｉｖｅ", "Undo Ar\u{200b}chive", "undo archive"] {
            check(RiskControl(role: "AXMenuItem", label: title, bundle: mail, surface: .menu, menuBar: "Edit"), .refuse)
        }
    }

    @Test func translatedArchiveAndUnrelatedMailControls() {
        let mail = "com.apple.mail"
        func check(_ label: String, _ expected: Outcome) {
            let item = RiskControl(role: "AXMenuItem", label: label, bundle: mail, surface: .menu)
            let button = RiskControl(role: "AXButton", label: label, bundle: mail)
            #expect(outcome(QuietMenu.risk(item, appleSigned: true, windowClear: true, privateFolder: false)) == expected)
            #expect(outcome(.press(button)) == expected)
            #expect(outcome(.pixel(button, described: "Organize")) == expected)
        }
        for label in ["Archivieren", "Archivar", "आर्काइव करें", "アーカイブ"] { check(label, .refuse) }
        for label in ["", "Аrchive", "Aрchive", "A r c h i v e", "Antworten", "जवाब दें", "返信"] {
            check(label, .ask)
        }
    }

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
            #expect(press("Show Ruler", role: "AXCheckBox") { $0.hints = [hint] } == .ask, "\(hint)")
        }
        #expect(press("Back") { $0.hints = ["back-button", "Go to the last page"] } == .run)
    }

    @Test func directDialogPressChecksEachOwnerAndDefaultName() {
        for (bundle, warning) in [("com.apple.Safari", "Confirm purchase"), ("com.apple.finder", "Empty Trash")] {
            for attribute in ["AXTitle", "AXDescription", "AXHelp", "AXIdentifier"] {
                for onDefault in [false, true] {
                    var owner = ["AXTitle": "Store"]
                    var button = ["AXTitle": "Proceed"]
                    if onDefault { button[attribute] = warning } else { owner[attribute] = warning }
                    var target = RiskControl(role: "AXButton", label: "Proceed", bundle: bundle,
                                             surface: .dialog, isDefault: !onDefault)
                    target.readDialog(owner, defaultButton: button) { $0[$1] ?? "" }
                    #expect(outcome(.drivePress(target)) == .refuse)
                    target.isDefault = false
                    target.label = "Cancel"
                    #expect(ActionRisk.handoff(target) == nil)
                }
            }
            var neutral = RiskControl(role: "AXButton", label: "Proceed", bundle: bundle,
                                      surface: .dialog, isDefault: true)
            neutral.readDialog(["AXTitle": "Store"], defaultButton: ["AXTitle": "Proceed"]) { $0[$1] ?? "" }
            #expect(outcome(.drivePress(neutral)) == .ask)
            neutral.readDialog(["AXTitle": "Store", "AXHelp": warning], defaultButton: nil) { $0[$1] ?? "" }
            #expect(outcome(.drivePress(neutral)) == .refuse)
        }
    }

    @Test func flaggedFinderSheetAllowsOnlyDirectNativeCancel() {
        let finder = "com.apple.finder"
        let cancel = RiskControl(role: "AXButton", label: "Cancel", bundle: finder, surface: .dialog,
                                 userOnlyDialog: true)
        let empty = RiskControl(role: "AXButton", label: "Empty Trash", bundle: finder, surface: .dialog,
                                isDefault: true, userOnlyDialog: true)
        let sheet = RiskControl(role: "AXSheet", bundle: finder, surface: .dialog, userOnlyDialog: true)
        #expect(ActionRisk.drivePress(cancel) == .run)
        #expect(outcome(.drivePress(empty)) == .refuse)
        #expect(outcome(.shortcut("return", bundle: finder, field: nil, inDialog: true,
                                  returnTarget: cancel, layer: sheet, defaultButton: empty)) == .refuse)
        var ambiguous = cancel
        ambiguous.isDefault = true
        #expect(outcome(.drivePress(ambiguous)) == .refuse)
        ambiguous = cancel
        ambiguous.web = true
        #expect(outcome(.drivePress(ambiguous)) == .refuse)
        ambiguous = cancel
        ambiguous.label = "Cancel Order"
        #expect(outcome(.drivePress(ambiguous)) == .refuse)
        ambiguous = cancel
        ambiguous.hints = ["Can\u{200B}cel"]
        #expect(outcome(.drivePress(ambiguous)) == .refuse)
        ambiguous.hints = ["Empty Trash"]
        #expect(outcome(.drivePress(ambiguous)) == .refuse)
    }

    @Test(arguments: ["com.apple.Safari", "com.apple.finder"])
    func nativeTabSelectionDoesNotActivateItsTitle(bundle: String) {
        let title = bundle == "com.apple.finder" ? "Empty Trash Reports" : "Best Buy"
        for (role, subrole) in [("AXTab", ""), ("AXRadioButton", "AXTabButton")] {
            var tab = RiskControl(role: role, subrole: subrole, label: title, bundle: bundle, proven: true)
            #expect(outcome(.drivePress(tab)) == .ask)
            #expect(outcome(.shortcut("return", bundle: bundle, field: nil, returnTarget: tab)) == .refuse)
            tab.label = "Layout"
            #expect(outcome(.drivePress(tab)) == .run)
            tab.label = title
            tab.proven = false
            #expect(outcome(.drivePress(tab)) == .refuse)
            tab.proven = true
            tab.web = true
            #expect(outcome(.drivePress(tab)) == .refuse)
            tab.web = false
            tab.surface = .dialog
            #expect(outcome(.drivePress(tab)) == .refuse)
        }
        let item = RiskControl(role: "AXMenuItem", label: title, bundle: bundle, surface: .menu)
        #expect(outcome(.press(item)) == .refuse)
        let radio = RiskControl(role: "AXRadioButton", label: bundle == "com.apple.finder" ? title : "Buy now",
                                bundle: bundle, proven: true)
        #expect(outcome(.drivePress(radio)) == .refuse)
    }

    @Test func safariSearchFocusAndReturnReviewBrandedHints() {
        let safari = "com.apple.Safari"
        let search = RiskControl(role: "AXTextField", subrole: "AXSearchField", label: "Search",
                                 hints: ["Search Best Buy"], bundle: safari, web: true,
                                 page: "https://www.bestbuy.com/search", focusOnly: true)
        func check(_ field: RiskControl, _ expected: Outcome) {
            #expect(outcome(.drivePress(field)) == expected)
            #expect(outcome(.shortcut("return", bundle: safari, field: field)) == expected)
        }
        for (role, subrole) in [("AXSearchField", ""), ("AXTextField", "AXSearchField"), ("AXComboBox", "AXSearchField")] {
            var branded = RiskControl(role: role, subrole: subrole, label: "Search", bundle: safari,
                                      web: true, page: "https://shop.example/search", focusOnly: true)
            for identifier in ["payScaleSearch", "payPalHelpSearch", "buyGuideSearch"] {
                branded.identifier = identifier
                check(branded, .ask)
                var checkout = branded
                checkout.page = "https://shop.example/checkout"
                check(checkout, .refuse)
            }
            for command in ["payNow", "payWithCard", "buyTicketsNow", "Pay vendor", "payScaleSearchAndPayNow"] {
                branded.identifier = command
                check(branded, .refuse)
            }
        }
        check(search, .ask)
        var field = search
        field.label = "Search Best Buy"
        field.hints = []
        check(field, .ask)
        field = search
        field.hints.append("Pay now")
        check(field, .refuse)
        field = search
        field.surface = .dialog
        check(field, .refuse)
        field = search
        field.focusOnly = false
        #expect(outcome(.drivePress(field)) == .refuse)
        field = search
        field.page = nil
        #expect(outcome(.shortcut("return", bundle: safari, field: field)) == .refuse)
        field.page = "https://shop.example/account/purchase-history"
        check(field, .ask)
        field.page = "https://shop.example/account/purchase-history/checkout"
        check(field, .refuse)
        field.page = "https://shop.example/search?q=checkout"
        check(field, .ask)
        for path in ["/checkout", "/pay", "/search#/checkout", "/?route=search&route=%2Fpay"] {
            field.page = "https://shop.example" + path
            check(field, .refuse)
        }
    }

    @Test func safariSearchReturnChecksThePageRoute() {
        let safari = "com.apple.Safari"
        for (role, subrole) in [("AXSearchField", ""), ("AXTextField", "AXSearchField"), ("AXComboBox", "AXSearchField")] {
            var field = RiskControl(role: role, subrole: subrole, label: "Search", bundle: safari, web: true)
            #expect(outcome(.shortcut("return", bundle: safari, field: field)) == .refuse)
            field.page = "https://shop.example/account/purchase-history"
            #expect(outcome(.shortcut("return", bundle: safari, field: field)) == .ask)
            field.label = "Pay now"
            #expect(outcome(.shortcut("return", bundle: safari, field: field)) == .refuse)
            field.label = "Search"
            for path in ["/checkout", "/pay", "/account/payment/start", "/account/purchase-history#/checkout"] {
                field.page = "https://shop.example" + path
                #expect(outcome(.shortcut("return", bundle: safari, field: field)) == .refuse, "\(path)")
            }
        }
    }

    @Test func safariBlogNavigationStillAsksWhileCheckoutIsRefused() {
        var link = RiskControl(role: "AXLink", label: "Check out our blog", bundle: "com.apple.Safari",
                               web: true, url: "https://shop.example/blog", page: "https://shop.example/")
        #expect(outcome(.drivePress(link)) == .ask)
        let base = "https://shop.example"
        for (title, path) in [
            ("Please check out our blog", "/please-check-out-our-blog"),
            ("Also check out these guides", "/also-check-out-these-guides"),
            ("How do I check out?", "/help/how-do-i-check-out"),
            ("Learn how to check out", "/help/learn-how-to-check-out"),
            ("Where can I check out?", "/help/where-can-i-check-out")
        ] {
            var info = link
            info.label = title
            #expect(outcome(.drivePress(info)) == .ask)
            info.label = "Read more"
            info.url = base + path
            #expect(outcome(.drivePress(info)) == .ask)
            info.label = title
            #expect(outcome(.drivePress(info)) == .ask)
            for suffix in ["/checkout", "/checkouts/cn/abc123", "/check/out", "-and-check-out",
                           "/pay", "?action=checkout", "#/check-out"] {
                info.url = base + path + suffix
                #expect(outcome(.drivePress(info)) == .refuse)
            }
            info.url = base + path
            for command in [" and check out", " — Pay now", " then check out now"] {
                info.label = title + command
                #expect(outcome(.drivePress(info)) == .refuse)
            }
            let strict = RiskControl(role: "AXButton", label: title, bundle: "com.apple.Safari",
                                     web: true, page: base + "/cart", form: .inside)
            #expect(outcome(.drivePress(strict)) == .refuse)
        }
        for command in ["Please check out", "Please check out the cart", "How do I? Check out",
                        "Check out now and check out our blog", "Please check out as guest"] {
            var action = link
            action.label = command
            #expect(outcome(.drivePress(action)) == .refuse)
        }
        let docs = "https://git-scm.com/docs/git-checkout"
        for (title, url) in [("git checkout", "https://example.org/guide"), ("Read more", docs),
                             ("git checkout", docs), ("Git checkout reference", docs)] {
            var documentation = RiskControl(role: "AXLink", label: title, bundle: "com.apple.Safari",
                                            web: true, url: url, page: "https://example.org/")
            #expect(outcome(.drivePress(documentation)) == .ask)
            for suffix in ["/checkout", "-checkout", "?action=checkout", "#/checkout", "#/help?do=pay"] {
                documentation.url = url + suffix
                #expect(outcome(.drivePress(documentation)) == .refuse)
            }
            documentation.url = url
            documentation.hints = ["Checkout"]
            #expect(outcome(.drivePress(documentation)) == .refuse)
        }
        link.url = docs
        for title in ["git checkout and checkout", "git checkout — Pay now", "Git: Checkout", "Checkout"] {
            link.label = title
            #expect(outcome(.drivePress(link)) == .refuse)
        }
        link.label = "git checkout"
        link.url = "https://git-scm.com/docs/git/checkout"
        #expect(outcome(.drivePress(link)) == .refuse)
        let button = RiskControl(role: "AXButton", label: "git checkout", bundle: "com.apple.Safari",
                                 web: true, page: "https://shop.example/cart", form: .inside)
        #expect(outcome(.drivePress(button)) == .refuse)
        for title in ["Check out our MacBook guide", "Check out this iPhone guide", "Check out the SwiftUI docs"] {
            link.label = title
            link.url = "https://shop.example/blog"
            #expect(outcome(.drivePress(link)) == .ask)
            for command in [" and check out", " (CheckOut now)", " (Buy tickets now)"] {
                link.label = title + command
                #expect(outcome(.drivePress(link)) == .refuse)
            }
            link.label = title
            link.url = "https://shop.example/pay"
            #expect(outcome(.drivePress(link)) == .refuse)
        }
        link.label = "Check out our blog"
        for url in ["https://shop.example/news", "https://blog.example/"] {
            link.url = url
            #expect(outcome(.drivePress(link)) == .ask)
        }
        for path in ["/checkout", "/check-out/our-blog", "/check/out", "/cart/check-out/start", "/#/checkout", "/pay", "/news?do=buy_now"] {
            link.url = "https://shop.example" + path
            #expect(outcome(.drivePress(link)) == .refuse)
        }
        link.url = "https://shop.example/cart"
        for label in ["Checkout", "Check out", "Proceed to check out", "Check out now", "Check out today", "Check out as guest",
                      "Check out the cart", "Check out our blog and pay now", "Check out our blog and check out"] {
            link.label = label
            #expect(outcome(.drivePress(link)) == .refuse)
        }
    }

    @Test func safariHashRoutesSeparateSearchTermsFromCheckout() {
        let safari = "com.apple.Safari", base = "https://shop.example/"
        var link = RiskControl(role: "AXLink", label: "Next", bundle: safari, web: true, page: base)
        var field = RiskControl(role: "AXSearchField", label: "Search", bundle: safari, web: true, focusOnly: true)
        var button = RiskControl(role: "AXButton", label: "Next", bundle: safari, web: true, form: .unknown)
        for (route, expected) in [
            ("item?do=buy_now", Outcome.refuse), ("item?do=search&q=buy_now", .ask),
            ("item?action=payVendor", .refuse), ("item?do=buyProduct", .refuse),
            ("item?do=view&DO=pay%56endor", .refuse), ("item?action=purchaseItem", .refuse),
            ("item?q=payVendor", .ask), ("PayGuide", .ask),
            ("account?action=purchaseHistory", .ask), ("account?do=purchase_history", .ask),
            ("account?ACTION=purchase%48istory", .ask), ("account?do=purchaseReceipt", .ask),
            ("account?action=purchase-status", .ask), ("account?action=purchaseReceipts", .ask),
            ("account?action=purchase", .refuse), ("account?do=purchaseItem", .refuse),
            ("account?action=purchaseHistoryNow", .refuse), ("account?do=purchaseHistory&do=purchaseItem", .refuse),
            ("account?action=purchaseHistory&route=checkout", .refuse), ("checkout?action=purchaseHistory", .refuse),
            ("item?action=paymentHistory", .ask), ("item?do=search&q=payVendor", .ask),
            ("search?q=checkout", .ask), ("search?q=pay%26route%3Dcheckout", .ask),
            ("articles/equal-pay", .ask), ("articles/equal-pay/pay", .refuse),
            ("articles/pay-transparency-report", .ask), ("articles/pay-equity", .ask),
            ("articles/pay-equity/pay", .refuse), ("articles/pay-transparency-report/checkout", .refuse),
            ("articles/pay-gap-report", .ask), ("articles/pay-gap-report/pay", .refuse),
            ("articles/pay-gap-report/checkout", .refuse), ("?route=articles%2Fpay-gap-report", .ask),
            ("account/complete-order-history", .ask), ("?route=account%2Fcomplete-order-history", .ask),
            ("account/complete-order-history/checkout", .refuse),
            ("account/complete-order-history/complete-order", .refuse),
            ("complete-order/account/complete-order-history", .refuse),
            ("account/complete-order-history-and-complete-order", .refuse),
            ("account/complete-order-history?action=complete_order", .refuse),
            ("account/purchase/history", .ask), ("account/payment/history", .ask),
            ("?route=account%2Fpurchase%2Fhistory", .ask), ("?path=account%2Fpayment%2Fhistory", .ask),
            ("account/payment/history/pay", .refuse), ("account/purchase/history/purchase", .refuse),
            ("account/payment/history?action=pay", .refuse), ("account/purchase/history?do=order_now", .refuse),
            ("purchase/account/history", .refuse), ("payment/history-now", .refuse),
            ("account/purchase-history?q=checkout", .ask), ("account/purchase-history/checkout", .refuse),
            ("track-your/order-now", .refuse), ("cart/order/now", .refuse),
            ("account/track-your-order-now", .ask), ("account/order-lookup", .ask),
            ("cart/order-yours-now", .refuse), ("cart/order-now", .refuse), ("cart?action=order_now", .refuse),
            ("account/order-history", .ask), ("account/order-tracking", .ask),
            ("checkouts/cn/abc123", .refuse), ("store/CHECKOUTS/cn/abc123", .refuse),
            ("?route=%2Fcheckouts%2Fcn%2Fabc123", .refuse), ("check%6Futs", .refuse),
            ("search?q=checkouts", .ask), ("articles/checkouts-report", .ask),
            ("employee/pay-stub", .ask), ("employee/pay-stubs", .ask),
            ("employee/pay-stubs/checkouts/cn/abc123", .refuse), ("employee/pay-stub?action=pay", .refuse),
            ("checkout", .refuse), ("search?route=checkout", .refuse),
            ("search?q=cart&route=help&Route=%2Fpa%79", .refuse), ("check%6Fut?q=help", .refuse)
        ] {
            for prefix in ["", "#/"] {
                let address = base + prefix + route
                link.url = address
                field.page = address
                button.page = address
                #expect(outcome(.drivePress(link)) == expected, "\(address)")
                #expect(outcome(.drivePress(field)) == expected, "\(address)")
                #expect(outcome(.shortcut("return", bundle: safari, field: field)) == expected, "\(address)")
                #expect(outcome(.drivePress(button)) == expected, "\(address)")
            }
        }
        link.url = base + "?route=checkout#/search?q=cart"
        #expect(outcome(.drivePress(link)) == .refuse)
    }

    @Test func safariRoutesDistinguishCheckoutFromSearchTerms() {
        let base = "https://shop.example/index.php?"
        var link = RiskControl(role: "AXLink", label: "Next", bundle: "com.apple.Safari", web: true, page: base)
        var button = RiskControl(role: "AXButton", label: "Next", bundle: "com.apple.Safari", web: true)
        for (query, expected) in [
            ("route=checkout/checkout", Outcome.refuse), ("route=cart&route=%2Fcheck%6Fut", .refuse),
            ("Route=%2Fpay&route=cart", .refuse), ("page=checkout", .refuse), ("action=pay", .refuse),
            ("route=cart&q=checkout", .ask), ("search=pay&query=checkout", .ask), ("page=2", .ask)
        ] {
            link.url = base + query
            #expect(outcome(.drivePress(link)) == expected, "\(query)")
            button.page = link.url
            for form in [RiskControl.Form.inside, .unknown, .outside, .search] {
                button.form = form
                let result = form == .inside || form == .unknown ? expected : .ask
                #expect(outcome(.drivePress(button)) == result, "\(query) / \(form)")
            }
        }
    }

    @Test func safariPurchaseHistoryFiltersKeepReview() {
        let base = "https://shop.example/"
        var recordRoutes: [(String, String)] = []
        for subject in ["purchase", "payment"] {
            for record in ["history", "receipt", "receipts", "status"] {
                for separator in ["-", "/"] {
                    recordRoutes.append((subject.capitalized + " " + record, "account/" + subject + separator + record))
                }
            }
        }
        for (title, slug) in recordRoutes + [
            ("View complete order history", "account/complete-order-history"),
            ("Check out our blog", "check-out-our-blog"),
            ("Check out this guide", "articles/check-out-this-guide"),
            ("How to pay with a gift card", "help/how-to-pay-with-a-gift-card")
        ] {
            let address = base + slug
            var link = RiskControl(role: "AXLink", label: title, bundle: "com.apple.Safari",
                                   web: true, url: address, page: base)
            var filter = RiskControl(role: "AXButton", label: "Apply filters", bundle: "com.apple.Safari",
                                     web: true, page: address, form: .inside)
            #expect(outcome(.drivePress(link)) == .ask)
            link.label = "Order now"
            #expect(outcome(.drivePress(link)) == .refuse)
            link.label = title
            #expect(outcome(.drivePress(filter)) == .ask)
            filter.url = address
            #expect(outcome(.drivePress(filter)) == .ask)
            filter.label = title
            #expect(outcome(.drivePress(filter)) == .refuse)
            filter.label = "Apply filters"
            for suffix in ["/checkout", "/check-out", "/purchase", "?action=purchase", "?route=/checkout",
                           "#/checkout", "-and-pay-now"] {
                link.url = address + suffix
                #expect(outcome(.drivePress(link)) == .refuse)
                filter.url = address + suffix
                #expect(outcome(.drivePress(filter)) == .refuse)
                filter.url = address
                filter.page = address + suffix
                #expect(outcome(.drivePress(filter)) == .refuse)
                filter.page = address
            }
        }
        for form in [RiskControl.Form.inside, .unknown] {
            var button = RiskControl(role: "AXButton", label: "Apply filters", bundle: "com.apple.Safari",
                                     web: true, form: form)
            for route in ["account/purchase-history", "#/account/purchase-history", "?route=account%2Fpurchase-history"] {
                button.page = base + route
                #expect(outcome(.drivePress(button)) == .ask)
                for action in ["/checkout", "/pay", "/buy", "/purchase"] {
                    button.page = base + route + action
                    #expect(outcome(.drivePress(button)) == .refuse)
                }
            }
            button.page = base + "account/purchase-history"
            button.url = base + "checkout"
            #expect(outcome(.drivePress(button)) == .refuse)
            button.url = nil
            for label in ["Purchase", "Complete order", "Buy now", "Pay"] {
                button.label = label
                #expect(outcome(.drivePress(button)) == .refuse)
            }
        }
    }

    @Test func safariSearchButtonChecksHintsAndDestination() {
        let search = RiskControl(role: "AXButton", label: "Search", hints: ["Search Best Buy"],
                                 bundle: "com.apple.Safari", web: true, page: "https://shop.example/search", form: .search)
        #expect(outcome(.drivePress(search)) == .ask)
        for form in [RiskControl.Form.unknown, .inside, .outside] {
            var other = search
            other.form = form
            #expect(outcome(.drivePress(other)) == .refuse)
        }
        for instruction in ["Buy now", "Pay remaining balance", "Complete order", "Search and buy tickets now",
                            "Check out our blog"] {
            var other = search
            other.hints.append(instruction)
            #expect(outcome(.drivePress(other)) == .refuse)
            other = search
            other.label = instruction
            #expect(outcome(.drivePress(other)) == .refuse)
        }
        for path in ["/checkout", "/pay", "/item?do=buy_now"] {
            var other = search
            other.url = "https://shop.example" + path
            #expect(outcome(.drivePress(other)) == .refuse)
        }
    }

    @Test func safariFormButtonsUseCheckoutPageEvidence() {
        var button = RiskControl(role: "AXButton", label: "Next", bundle: "com.apple.Safari", web: true,
                                 page: "https://shop.example/cart", form: .inside)
        #expect(outcome(.drivePress(button)) == .ask)
        for (host, expected) in [
            ("checkout.shop.example", Outcome.refuse), ("shop.CHECKOUT.example", .refuse),
            ("mycheckout.shop.example", .ask), ("checkout-help.example", .ask), ("shop.example", .ask)
        ] {
            let address = "https://" + host + "/session/123"
            let link = RiskControl(role: "AXLink", label: "Next", bundle: "com.apple.Safari",
                                   web: true, url: address, page: "https://shop.example/")
            #expect(outcome(.drivePress(link)) == expected)
            button.page = address
            #expect(outcome(.drivePress(button)) == expected)
            let field = RiskControl(role: "AXSearchField", label: "Search", bundle: "com.apple.Safari",
                                    web: true, page: address, focusOnly: true)
            #expect(outcome(.shortcut("return", bundle: "com.apple.Safari", field: field)) == expected)
        }
        button.page = "https://shop.example/cart"
        for label in ["Order now", "ORDER NOW!", "OrderNow", "Review cart — Order now",
                      "Order now", "Order：now", "Ｏｒｄｅｒ　Ｎｏｗ", "Order yours now", "Order it now",
                      "Order today", "Order yours today", "Track your order now and order now"] {
            button.label = label
            #expect(outcome(.drivePress(button)) == .refuse)
        }
        for label in ["Order history", "Order tracking", "Order lookup", "Order information",
                      "Track your order now", "View order history now", "Next"] {
            button.label = label
            #expect(outcome(.drivePress(button)) == .ask)
        }
        button.page = "https://shop.example/#/checkout"
        #expect(outcome(.drivePress(button)) == .refuse)
        button.form = .outside
        #expect(outcome(.drivePress(button)) == .ask)
        button.form = .search
        button.label = "Search"
        #expect(outcome(.drivePress(button)) == .ask)
    }

    @Test func safariInformationalLinksAskButPaymentActionsAndRoutesRefuse() {
        func link(_ label: String, _ path: String) -> Outcome {
            let control = RiskControl(role: "AXLink", label: label, bundle: "com.apple.Safari",
                                      web: true, url: "https://example.org" + path, page: "https://example.org/")
            return outcome(.drivePress(control))
        }
        for (title, path) in [
            ("PayScale Salary Calculator", "/salary-calculator"), ("PayPal Help Center", "/help"),
            ("PayGuide Reports", "/PayGuide"), ("BuyGuide Research", "/BuyGuide"),
            ("OrderTracker Help", "/OrderTracker"), ("Benefits and PayScale", "/benefits")
        ] {
            #expect(link(title, path) == .ask)
            #expect(link("Read more", "/" + title.replacingOccurrences(of: " ", with: "-")) == .ask)
            #expect(link(title + " and pay now", path) == .refuse)
            #expect(link(title, "/checkout") == .refuse)
            #expect(link(title, path + "?action=payNow") == .refuse)
        }
        for action in ["buy tickets", "pay vendor", "purchase tickets"] {
            for prompt in ["Click to ", "Click here to ", "Tap to ", "Tap here to "] {
                let title = prompt + action
                let slug = title.lowercased().replacingOccurrences(of: " ", with: "-")
                #expect(link(title, "/tickets") == .refuse)
                #expect(link("Where to buy tickets — " + title, "/tickets") == .refuse)
                #expect(link("Read more", "/events/" + slug) == .refuse)
                #expect(link("Read more", "/#/events/" + slug) == .refuse)
            }
        }
        for title in ["Where to buy tickets", "How to purchase tickets", "Click here to see where to buy tickets",
                      "Tap here for details — Where to buy tickets"] {
            #expect(link(title, "/tickets") == .ask)
            #expect(link(title, "/checkout") == .refuse)
        }
        for command in ["Pay", "Pay remaining balance", "Pay vendor", "payNow", "payWithCard",
                        "buyNow", "buyTicketsNow", "Buy tickets", "orderNow"] {
            #expect(link(command, "/help") == .refuse)
            #expect(link("PayPal Help Center", "/" + command.replacingOccurrences(of: " ", with: "-")) == .refuse)
        }
        for separator in [", ", ",", ". ", "! ", "? ", "… ", "，", "。", "！", "？", ": ", "; ", " | ", "\n", "\r\n",
                          ":", "：", "﹕", ";", "；", "|", "｜", "/", "／", "&", "＆", ".", "．", " － ",
                          " • ", " · ", " ▪ ", " ‣ ", " - ", " – ", " — ", "  -  ", "\t-\t"] {
            let festival = "Summer festival" + separator
            #expect(link(festival + "buy tickets now", "/tickets") == .refuse)
            #expect(link(festival + "Buy tickets now", "/tickets") == .refuse)
            #expect(link(festival + "buyTicketsNow", "/tickets") == .refuse)
            #expect(link(festival + "Pay remaining balance", "/tickets") == .refuse)
            #expect(link(festival + "Where to buy tickets", "/tickets") == .ask)
            #expect(link(festival + "Schedule", "/checkout") == .refuse)
        }
        for (open, close) in [("(", ")"), ("[", "]"), ("{", "}"), ("（", "）"), ("【", "】")] {
            func festival(_ clause: String) -> String { "Summer festival " + open + clause + close }
            #expect(link(festival("Buy tickets now"), "/tickets") == .refuse)
            #expect(link(festival("Pay remaining balance"), "/tickets") == .refuse)
            #expect(link(festival("Where to buy tickets"), "/tickets") == .ask)
            #expect(link(festival("Schedule"), "/checkout") == .refuse)
        }
        for conjunction in ["and", "or", "then", "and then", "&"] {
            let prefix = "Select seats " + conjunction + " "
            #expect(link(prefix + "buy tickets now", "/tickets") == .refuse)
            #expect(link(prefix + "pay remaining balance", "/tickets") == .refuse)
            #expect(link(prefix + "where to buy tickets", "/tickets") == .ask)
            #expect(link(prefix + "pay gap report", "/articles") == .ask)
            #expect(link(prefix + "where to buy tickets", "/checkout") == .refuse)
        }
        #expect(link("Read more", "/where-to-buy-tickets") == .ask)
        #expect(link("Best Buy laptops under $1,500", "/laptops") == .ask)
        #expect(link("Summer festival, pay $1,500.00", "/tickets") == .refuse)
        #expect(link("Festival, where to buy tickets", "/tickets?do=buy_now") == .refuse)
        #expect(link("Where to buy", "/stores") == .ask)
        #expect(link("Where to buy Apple products", "/stores") == .ask)
        #expect(link("Read more", "/where-to-buy-google-pixel") == .ask)
        #expect(link("Where to buy Apple products", "/checkout") == .refuse)
        #expect(link("Apple Pay options", "/stores") == .refuse)
        #expect(link("Read more", "/google-pay-options") == .refuse)
        for wallet in ["Apple Pay", "Google Pay"] {
            let button = RiskControl(role: "AXButton", label: wallet, bundle: "com.apple.Safari",
                                     web: true, page: "https://example.org/stores")
            #expect(outcome(.drivePress(button)) == .refuse)
        }
        let buying = ["4K TVs", "65 inch TVs", "with a gift card", "via bank transfer"]
        let paying = ["with a gift card", "via bank transfer", "your bill", "my invoice", "the balance", "this total",
                      "for your order", "for my order", "for an order", "for the order", "for this order", "your order"]
        let questions = [("buy", buying), ("purchase", buying + ["tickets"]), ("pay", paying)].flatMap { verb, items in
            ([""] + items).flatMap { item in
                let phrase = item.isEmpty ? verb : verb + " " + item
                return ["How to " + phrase, "Where to " + phrase].map { ($0, phrase) }
            }
        }
        let orderQuestions = ["place an order", "confirm your order", "submit my order", "complete the order",
                              "place order"].flatMap { phrase in
            ["How to " + phrase, "Where to " + phrase].map { ($0, phrase) }
        }
        for (question, phrase) in questions + orderQuestions {
            let path = "/help"
            let command = phrase.prefix(1).uppercased() + phrase.dropFirst()
            let slug = "/" + question.lowercased().replacingOccurrences(of: " ", with: "-")
            #expect(link(question, path) == .ask)
            #expect(link(question, "/stores") == .ask)
            #expect(link(question, path + slug) == .ask)
            #expect(link(question, "/pay") == .refuse)
            #expect(link(question, path + slug + "/pay") == .refuse)
            #expect(link("Read more", path + slug + "/checkout") == .refuse)
            #expect(link("Read more", "/help" + slug) == .ask)
            #expect(link("Read more", "/help" + slug + "/buy-now") == .refuse)
            #expect(link(question + " and pay now", path) == .refuse)
            #expect(link("Read more", slug) == .ask)
            #expect(link(command, path) == .refuse)
            #expect(link(question + " then " + command, path) == .refuse)
            #expect(link(question, "/checkout") == .refuse)
            #expect(link("Read more", slug + "/checkout") == .refuse)
        }
        for prefix in ["How to", "Where to", "How do I", "Where do I", "How can I", "Where can I",
                       "How do we", "Where could I", "How should I", "Where can we"] {
            for phrase in ["pay my bill", "pay for my order", "buy 4K TVs", "purchase tickets", "place an order",
                           "make a payment", "make my payment", "make a purchase", "make a payment with a card",
                           "make a payment for my order", "make a payment for an order",
                           "make a payment for my Best Buy order", "pay for your Best Buy order",
                           "make an online payment for your order", "make a one-time payment for this order",
                           "make a payment for order #42", "make my payment for the order",
                           "make an online payment", "make a one-time payment", "make my monthly payment",
                           "make an online payment with a card", "change your payment method",
                           "update my default payment method", "add a new payment method",
                           "manage payment methods", "edit your payment details"] {
                let question = prefix + " " + phrase
                let slug = "/help/" + question.lowercased().replacingOccurrences(of: " ", with: "-")
                #expect(link(question + "?", "/help") == .ask)
                #expect(link("Read more", slug) == .ask)
                #expect(link(question, slug) == .ask)
                #expect(link(phrase, slug) == .refuse)
                #expect(link(question + "? Pay now", slug) == .refuse)
                #expect(link(question + " then " + phrase, slug) == .refuse)
                #expect(link(question, slug + "/checkout") == .refuse)
                #expect(link(question, slug + "?action=pay") == .refuse)
                let button = RiskControl(role: "AXButton", label: question, bundle: "com.apple.Safari",
                                         web: true, page: "https://shop.example/cart", form: .inside)
                #expect(outcome(.drivePress(button)) == .refuse)
            }
        }
        #expect(link("How to change your payment method", "/help") == .ask)
        #expect(link("How to change your payment method and make a payment", "/help") == .refuse)
        #expect(link("Read more", "/help/how-to-make-an-online-payment-and-pay-now") == .refuse)
        #expect(link("Read more", "/help/how-to/change-your-payment-method") == .refuse)
        #expect(link("How to change your password then confirm payment", "/help") == .refuse)
        let paymentOrderHelp = "How to make a payment for my order"
        let orderPath = "/help/how-to-make-a-payment-for-my-order"
        #expect(link(paymentOrderHelp + " and place an order", orderPath) == .refuse)
        #expect(link(paymentOrderHelp + " then order now", orderPath) == .refuse)
        #expect(link(paymentOrderHelp, orderPath + "-and-confirm-order") == .refuse)
        #expect(link(paymentOrderHelp, orderPath + "/payment") == .refuse)
        #expect(link("How to make a payment then order tickets", "/help") == .refuse)
        let paymentHelp = "/help/how-to-make-a-payment"
        #expect(link("Make a payment", paymentHelp) == .refuse)
        #expect(link("How do I make a payment? Make a purchase", paymentHelp) == .refuse)
        #expect(link("How to make a payment and confirm payment", paymentHelp) == .refuse)
        #expect(link("Read more", paymentHelp + "/make-a-payment") == .refuse)
        #expect(link("Read more", "/help/how-to/make-a-payment") == .refuse)
        #expect(link("Read more", paymentHelp + "?action=make_payment") == .refuse)
        #expect(link("Read more", "/help/how-do-i/pay-my-bill") == .refuse)
        #expect(link("Where can I — Pay my bill", "/help") == .refuse)
        #expect(link("How do I continue to pay my bill?", "/help") == .refuse)
        #expect(link("Can I pay my bill", "/help/checkout") == .refuse)
        let orderHelp = "/help/how-to-pay-for-your-order"
        let payButton = RiskControl(role: "AXButton", label: "How to pay for your order", bundle: "com.apple.Safari",
                                    web: true, page: "https://shop.example/cart", form: .inside)
        #expect(outcome(.drivePress(payButton)) == .refuse)
        #expect(link("How to pay for your order or click to pay for another order", orderHelp) == .refuse)
        #expect(link("How to pay for your order then place an order", orderHelp) == .refuse)
        #expect(link("How to pay for your order then order now", orderHelp) == .refuse)
        #expect(link("How to pay for your order", orderHelp + "?action=pay") == .refuse)
        #expect(link("Read more", orderHelp + "/pay-for-your-order") == .refuse)
        #expect(link("Read more", "/help/how-to/pay-for-your-order") == .refuse)
        for (question, phrase) in orderQuestions {
            let slug = "/help/" + question.lowercased().replacingOccurrences(of: " ", with: "-")
            #expect(link(question + " — Place order", slug) == .refuse)
            #expect(link(question, slug + "/order-now") == .refuse)
            #expect(link("Read more", slug + "?action=place_order") == .refuse)
            #expect(link("Read more", "/how-to/" + phrase.replacingOccurrences(of: " ", with: "-")) == .refuse)
            let button = RiskControl(role: "AXButton", label: question, bundle: "com.apple.Safari",
                                     web: true, page: "https://shop.example/cart", form: .inside)
            #expect(outcome(.drivePress(button)) == .refuse)
        }
        for prefix in ["How to ", "Where to "] {
            #expect(link(prefix + "pay 500", "/help") == .refuse)
            #expect(link(prefix + "buy now", "/help") == .refuse)
        }
        #expect(link("Read more", "/help/how-to-pay-your-bill") == .ask)
        #expect(link("Read more", "/help/how-to-pay-your-bill/pay-your-bill") == .refuse)
        #expect(link("How to pay your bill — Pay your invoice", "/help") == .refuse)
        #expect(link("Click to pay", "/help/how-to-pay") == .refuse)
        #expect(link("Press to buy", "/stores") == .refuse)
        #expect(link("Read more", "/press-to-buy") == .refuse)
        #expect(link("Guide to the gender pay gap", "/articles/42") == .ask)
        #expect(link("Read more", "/where-to-buy") == .ask)
        #expect(link("Read more", "/articles/guide-to-the-gender-pay-gap") == .ask)
        #expect(link("Where to buy", "/checkout") == .refuse)
        #expect(link("Guide to the gender pay gap", "/pay") == .refuse)
        for (title, path) in [
            ("Equal pay", "/articles/42"),
            ("A guide to equal pay", "/articles/42"),
            ("Pay stub", "/employee/pay-stub"),
            ("Pay stubs", "/employee/pay-stubs"),
            ("Pay gap report", "/articles/42"),
            ("Pay attention to road signs", "/articles/42"),
            ("Please pay attention", "/articles/42"),
            ("Pay transparency report", "/reports/2026"),
            ("Pay equity", "/reports/2026"),
            ("Benefits and pay parity research", "/reports/2026"),
            ("Best Buy 4K TVs", "/tvs"),
            ("Best Buy 65 inch TVs", "/tvs"),
            ("Check if an item is out of stock", "/availability"),
            ("Out of stock check", "/availability"),
            ("Best Buy laptops under $500", "/laptops"),
            ("Interview with researchers about the gender pay gap", "/articles/42"),
            ("Quick guide to the gender pay gap", "/articles/42"),
            ("Best Buy laptops with discounts", "/laptops")
        ] {
            let slug = title.lowercased().replacingOccurrences(of: " ", with: "-")
            #expect(link(title, path) == .ask, "\(title)")
            #expect(link("Read more", "/" + slug) == .ask, "\(slug)")
            #expect(link(title, "/checkout") == .refuse)
            #expect(link(title, "/pay") == .refuse)
            #expect(link(title, "/check-out/start") == .refuse)
            #expect(link(title + " and check out", path) == .refuse)
            #expect(link(title + " and buy 2 tickets", path) == .refuse)
            #expect(link(title + " and pay 500", path) == .refuse)
            #expect(link(title + " — Pay $500", path) == .refuse)
            #expect(link(title + " — Buy tickets now", path) == .refuse)
            #expect(link(title + ": Pay remaining balance", path) == .refuse)
        }
        for noun in ["gap", "stub", "scale", "rate", "band", "grade", "range", "slip", "period"] {
            for topic in [noun, noun + "s"] {
                let title = "Pay " + topic
                let path = "/hr/pay-" + topic
                #expect(link(title, "/hr") == .ask, "\(title)")
                #expect(link("Read more", path) == .ask, "\(path)")
                #expect(link(title + " and pay now", path) == .refuse)
                #expect(link(title, path + "-and-pay-jordan") == .refuse)
                #expect(link(title, path + "/checkouts/cn/abc123") == .refuse)
                #expect(link(title, path + "?action=pay") == .refuse)
                let button = RiskControl(role: "AXButton", label: title, bundle: "com.apple.Safari", web: true)
                #expect(outcome(.drivePress(button)) == .refuse)
            }
        }
        #expect(link("Pay stubs", "/employee") == .ask)
        #expect(link("Pay stubs and pay now", "/employee/pay-stubs") == .refuse)
        #expect(link("Pay stub", "/checkouts/cn/abc123") == .refuse)
        for topic in ["pay-transparency-report", "pay-equity", "pay-parity-research"] {
            let path = "/articles/" + topic
            #expect(link("Read more", path) == .ask)
            #expect(link("Pay Jordan", path) == .refuse)
            #expect(link("Pay transparency report and pay Jordan", path) == .refuse)
            #expect(link("Read more", path + "/pay-jordan") == .refuse)
        }
        #expect(link("Read more", "/articles/equal-pay") == .ask)
        #expect(link("Equal pay", "/") == .ask)
        #expect(link("A guide to equal pay", "/articles/equal-pay") == .ask)
        #expect(link("Equal pay", "/articles/equal-pay/pay") == .refuse)
        #expect(link("Pay now — Equal pay", "/articles/equal-pay") == .refuse)
        let report = "/articles/pay-gap-report"
        #expect(link("Read more", report) == .ask)
        #expect(link("Pay gap report", report) == .ask)
        #expect(link("Pay gap report", report + "/pay") == .refuse)
        #expect(link("Read more", report + "-pay-now") == .refuse)
        #expect(link("Pay now — Pay gap report", report) == .refuse)
        let article = "/articles/gender-pay-gap"
        #expect(link("The gender pay gap", article) == .ask)
        #expect(link("The gender pay gap", "/articles/42") == .ask)
        #expect(link("Read more", article) == .ask)
        let datedArticle = "/articles/gender-pay-gap-2025"
        #expect(link("The gender pay gap 2025", "/articles/42") == .ask)
        #expect(link("Read more", datedArticle) == .ask)
        #expect(link("The gender pay gap 2025", datedArticle) == .ask)
        #expect(link("Equal pay report, edition 3", "/articles/42") == .ask)
        #expect(link("The 12% pay gap", "/articles/42") == .ask)
        #expect(link("Read more", "/articles/17-equal-pay-studies") == .ask)
        for label in ["Pay", "Pay now", "Pay ₹500", "Continue: pay 500", "Continue: pay ₹500",
                      "Click to pay", "Click to pay now", "Continue to buy", "Tap to buy", "Make a payment", "Buy now",
                      "Apple Pay Express", "Tap Pay here", "Continue: pay with card", "Continue: pay via bank",
                      "Continue: buy now", "Click to buy tickets", "Continue: pay your bill", "Continue: pay $500"] {
            #expect(link(label, article) == .refuse, "\(label)")
        }
        for path in ["/pay", "/pay-now", "/continue-pay-500", "/account/payment/start", "/account/pay/start", "/checkout",
                     "/#/pay", "/click-to-pay", "/continue-to-buy", "/orders/confirm-payment", "/apple-pay-express"] {
            #expect(link("Read more", path) == .refuse, "\(path)")
        }
    }

    @Test func safariRetailAndHistoryLinksKeepNavigationReview() {
        func link(_ label: String, _ path: String) -> Outcome {
            let control = RiskControl(role: "AXLink", label: label, bundle: "com.apple.Safari",
                                      web: true, url: "https://www.bestbuy.com" + path, page: "https://example.org/")
            return outcome(.drivePress(control))
        }
        let article = "/articles/pay-attention-to-road-signs"
        #expect(link("Read more", article) == .ask)
        #expect(link("Read more", article + "-then-pay-now") == .refuse)
        #expect(link("Read more", article + "/checkout") == .refuse)
        #expect(link("Pay attention and pay now", article) == .refuse)
        #expect(link("Pay attention — Order 2 tickets", article) == .refuse)
        #expect(link("Pay attentionfees", article) == .refuse)
        #expect(ActionRisk.requiresUser("Pay attention", bundle: "com.apple.Safari"))
        for id in ["42", "12-345", "123-4567890-1234567"] {
            let title = "Order #" + id
            for root in ["/account/order/", "/account/orders/"] {
                for record in ["details", "lookup", "track", "tracking", "status", "receipt", "invoice.pdf"] {
                    let route = root + id + "/" + record
                    #expect(link(title, route) == .ask)
                    #expect(link("Read more", "/#" + route) == .ask)
                    #expect(link(title, route + "?action=payVendor") == .refuse)
                    #expect(link(title, "/checkout" + route) == .refuse)
                }
            }
            let path = "/account/orders/" + id
            for suffix in ["", " details", " — View receipt", " shipped yesterday", " is complete",
                           " from Acme", " from North Star — View receipt", " from Best Buy", " from 3M"] {
                #expect(link(title + suffix, path) == .ask)
                #expect(link(title + suffix, "/checkout") == .refuse)
                #expect(link(title + suffix + " — Pay now", path) == .refuse)
                #expect(link(title + suffix + " and order 2 tickets", path) == .refuse)
            }
            #expect(link(title + " from Acme", path + "?action=payVendor") == .refuse)
            #expect(link(title + " from Acme — Order 2 tickets", path) == .refuse)
            #expect(link(title + " from", path) == .refuse)
            #expect(link(title + " tickets", path) == .refuse)
            #expect(link(title, "/shop/order/2/tickets") == .refuse)
        }
        #expect(link("Order 2 from Acme", "/tickets") == .refuse)
        #expect(link("Order 2 tickets from Acme", "/tickets") == .refuse)
        #expect(link("Order 2-3 tickets", "/tickets") == .refuse)
        for path in ["/order/2-3/tickets", "/order/2-3-tickets", "/order/12-345/details/order/2/tickets",
                     "/track/order/now", "/track-your/order/now", "/track/your-order/now"] {
            #expect(link("Read more", path) == .refuse)
        }
        for boundary in [" and ", " then ", " or ", " — ", ", ", " / "] {
            let title = "View payment history" + boundary + "order 2 tickets"
            #expect(link(title, "/tickets") == .refuse)
        }
        for pair in ["and", "then", "or"] {
            #expect(link("Read more", "/view-payment-history-" + pair + "-order-2-tickets") == .refuse)
        }
        for prefix in ["/", "/shop/", "/en-US/", "/fr/store/events/", "/account/order/42/invoice/"] {
            for path in ["order/2/tickets", "order-2/tickets", "order/2-tickets"] {
                let route = prefix + path
                #expect(link("Read more", route) == .refuse)
                #expect(link("Read more", "/#" + route) == .refuse)
                #expect(link("Read more", "/?route=" + route.replacingOccurrences(of: "/", with: "%2F")) == .refuse)
            }
            for record in ["invoice", "invoice.pdf", "receipt", "track", "tracking", "details"] {
                let route = prefix + "order/42/" + record
                #expect(link("Read more", route) == .ask)
                #expect(link("Read more", "/#" + route) == .ask)
            }
        }
        for ending in ["", "/", "//"] {
            #expect(link("Read more", "/order/2/tickets" + ending) == .refuse)
            #expect(link("Read more", "/order/2/track/tickets" + ending) == .refuse)
            #expect(link("Read more", "/order/2/invoice.pdf/books" + ending) == .refuse)
            for record in ["track", "tracking", "lookup", "details", "status", "receipt", "invoice", "invoice.pdf"] {
                let path = "/account/order/42/" + record + ending
                let encoded = "/?route=" + path.replacingOccurrences(of: "/", with: "%2F")
                for route in [path, "/#" + path, encoded] {
                    #expect(link("Track your order", route) == .ask)
                    #expect(link("Pay now", route) == .refuse)
                }
                #expect(link("Read more", path + "?action=payVendor") == .refuse)
                #expect(link("Read more", path + "/checkout") == .refuse)
            }
        }
        for lookup in ["track", "tracking", "lookup", "details", "status"] {
            let path = "/account/order/42/" + lookup
            #expect(link("Track your order", path) == .ask)
            #expect(link("Read more", "/?route=account%2Forder%2F42%2F" + lookup) == .ask)
            #expect(link("Pay now", path) == .refuse)
            #expect(link("Track your order", path + "?action=payVendor") == .refuse)
            #expect(link("Track your order", "/checkout" + path) == .refuse)
            #expect(link("Track your order", path + "/order/2/tickets") == .refuse)
        }
        #expect(link("Order 2 track tickets", "/account/order/42/track") == .refuse)
        #expect(link("Read more", "/shop/order/2/track-tickets") == .refuse)
        #expect(link("Read more", "/shop/order/2/track/tickets") == .refuse)
        for route in ["/account/order/42/invoice.pdf", "/account/order/42/Invoice.PDF",
                      "/account/order/42/invoice%2Epdf", "/?route=account%2Forder%2F42%2Finvoice.pdf"] {
            #expect(link("Read more", route) == .ask)
            #expect(link("Pay now", route) == .refuse)
        }
        for file in ["invoice-books", "invoice-books.pdf", "invoice-pdf", "invoice.pdf/books",
                     "invoice.pdfx", "invoice.pdf?action=payVendor", "invoice.pdf/checkout"] {
            #expect(link("Read more", "/account/order/42/" + file) == .refuse)
        }
        let invoice = "/account/orders/42/invoice"
        #expect(link("Order #42 invoice", invoice) == .ask)
        #expect(link("Order 2 invoice books", "/shop") == .refuse)
        #expect(link("Read more", "/shop/order/2/invoice-books") == .refuse)
        #expect(link("Order #42 invoice — Pay now", invoice) == .refuse)
        #expect(link("Order #42 invoice", "/checkout") == .refuse)
        #expect(link("Read more", "/account?action=purchaseInvoice") == .refuse)
        for lookup in ["details", "tracking", "lookup", "status", "receipt", "invoice", "history"] {
            let label = "Order #42 " + lookup
            let route = "/account/order/42/" + lookup
            #expect(link(label, "/account") == .ask)
            #expect(link("Read more", route) == .ask)
            #expect(link("Read more", "/order-42-" + lookup) == .ask)
            #expect(link("Read more", "/order/42/" + lookup) == .ask)
            #expect(link(label + " and order 2 tickets", "/tickets") == .refuse)
            #expect(link("Read more", route + "/order-2-tickets") == .refuse)
            #expect(link(label, route + "?action=payVendor") == .refuse)
        }
        let descriptions = ["tracking", "shipping", "delivery", "shipment", "billing"].flatMap { subject in
            ["number", "details", "information", "status"].map { subject + " " + $0 }
        }
        for description in descriptions {
            let title = "Order #42 " + description
            let slug = description.replacingOccurrences(of: " ", with: "-")
            let path = "/account/order/42/" + slug
            for route in [path, "/#" + path, "/?route=" + path.replacingOccurrences(of: "/", with: "%2F")] {
                #expect(link(title, route) == .ask)
                #expect(link("Order 2 tracking devices", route) == .refuse)
            }
            #expect(link(title, path + "/checkout") == .refuse)
            #expect(link(title, path + "/pay-now") == .refuse)
            #expect(link(title, path + "/order/2/tickets") == .refuse)
            #expect(link(title, path + "?action=payVendor") == .refuse)
            #expect(link(title, path + "-devices") == .refuse)
            #expect(link(title, "/shop/order/2/" + slug) == .refuse)
            #expect(link(title, "/account/order/12-345/" + slug + "/") == .ask)
            #expect(link(title, "/account/orders/42") == .ask)
            #expect(link(title, "/checkout") == .refuse)
            #expect(link(title + " — Pay now", "/account/orders/42") == .refuse)
            #expect(link(title + " and order 2 tracking devices", "/shop") == .refuse)
            #expect(link("Order 2 " + description, "/shop") == .refuse)
        }
        for item in ["tracking devices", "history books", "receipt printers", "status lights", "lookup tables",
                     "details cards", "receipts books", "invoice books"] {
            #expect(link("Order 2 " + item, "/shop") == .refuse)
            let slug = item.replacingOccurrences(of: " ", with: "-")
            #expect(link("Read more", "/shop/order-2-" + slug) == .refuse)
            #expect(link("Read more", "/shop/order/2/" + slug) == .refuse)
        }
        for date in ["13/21/2026", "05/32/2026", "00/12/2026", "21/05", "05/21-2026",
                     "05/21/20261", "05/21/2026 tickets"] {
            #expect(link("Order #42 delivered on " + date, "/account/orders/42") == .refuse)
        }
        for date in numberedDeliveryDates {
            let title = "Order #42 delivered on " + date
            let path = "/account/order/42/delivered-on-" + String(date.prefix { $0 != " " })
            #expect(link(title, "/account/orders/42") == .ask)
            #expect(link(title, path) == .ask)
            #expect(link(title, path + "/checkout") == .refuse)
            #expect(link(title, path + "/order/2/tickets") == .refuse)
            #expect(link(title + " — Pay now", "/account/orders/42") == .refuse)
            #expect(link(title + " and order 2 tickets", "/shop") == .refuse)
            #expect(link("Order 2 delivered on " + date + " tickets", "/shop") == .refuse)
        }
        for update in ["shipped on 5/9/2026", "delivered on 21/5/2026 at 3:00 PM",
                       "shipped via UPS on 5/21/2026", "delivered on 05-21-2026 via DHL",
                       "shipped on Sept. 12", "delivered on 2026/05/05", "shipped via UPS on Jan. 3",
                       "shipped on Dec. 31 at 14:20", "delivered on 2026.05.05", "shipped on Feb. 1",
                       "delivered on 2026/5/5 at 3:00 PM", "shipped on Sep. 12 via FedEx",
                       "delivered today at 3:00 PM", "shipped yesterday at 14:20", "out for delivery at 09:30"] {
            let title = "Order #42 " + update
            #expect(link(title, "/account/orders/42") == .ask)
            #expect(link(title, "/checkout") == .refuse)
            #expect(link(title + " — Pay now", "/account/orders/42") == .refuse)
            #expect(link(title + " / Order 2 tickets", "/shop") == .refuse)
            #expect(link(title + " and order 2 tracking devices", "/shop") == .refuse)
        }
        #expect(link("Order 2 tickets", "/tickets") == .refuse)
        #expect(link("Order 2 shipped tickets", "/tickets") == .refuse)
        #expect(link("Read more", "/order/2/tickets") == .refuse)
        #expect(link("Order 42 and tracking details", "/account") == .ask)
        #expect(link("View payment history and order details", "/account") == .ask)
        #expect(link("View payment history and track my order", "/account") == .ask)
        #expect(link("PayGuide", "/guides/PayGuide") == .ask)
        #expect(link("PayGuide", "/item?action=payVendor") == .refuse)
        #expect(link("How do I make a payment for my Best Buy order and order 2 tickets", "/help") == .refuse)
        #expect(link("Read more", "/help/how-to-make-a-payment-for-my-best-buy-order-and-place-order") == .refuse)
        for (title, path) in [
            ("A complete guide to order tracking", "/help/complete-guide-to-order-tracking"),
            ("A complete overview of order history", "/complete-overview-of-order-history"),
            ("Complete instructions for order lookup", "/complete-instructions-for-order-lookup"),
            ("Order tracking complete reference", "/order-tracking-complete-reference"),
            ("Complete tutorial on order status", "/complete-tutorial-on-order-status"),
            ("Order history — A complete guide", "/order-history/complete-guide"),
            ("Order tracking: Complete instructions", "/order-tracking/complete-instructions"),
            ("A complete overview • Order history", "/complete-overview/order-history")
        ] {
            #expect(link(title, "/help") == .ask)
            #expect(link("Read more", path) == .ask)
            #expect(link(title, path) == .ask)
            #expect(link(title + " — Complete your order", path) == .refuse)
            #expect(link(title + " and complete your order", path) == .refuse)
            #expect(link("Place order then read " + title, path) == .refuse)
            #expect(link("Read more", path + "-and-complete-order") == .refuse)
            #expect(link(title, path + "/checkout") == .refuse)
            #expect(link(title, path + "/pay-now") == .refuse)
            #expect(link(title, path + "/order/complete") == .refuse)
            #expect(link(title, path + "?action=complete_order") == .refuse)
            #expect(link(title, "/checkout") == .refuse)
            let button = RiskControl(role: "AXButton", label: title, bundle: "com.apple.Safari",
                                     web: true, page: "https://shop.example/cart", form: .inside)
            #expect(outcome(.drivePress(button)) == .refuse)
        }
        for verb in ["place", "submit", "confirm", "complete"] {
            #expect(link("Read more", "/order/" + verb) == .refuse)
            #expect(link("Read more", "/" + verb + "/order") == .refuse)
            #expect(link("Order history — " + verb + " now", "/help") == .refuse)
        }
        #expect(link("Where can I purchase tickets? Purchase tickets", "/help") == .refuse)
        #expect(link("Read more", "/help/how-to-purchase-tickets/purchase") == .refuse)
        for subject in ["payment", "purchase", "order"] {
            let title = "Download " + subject + " receipt"
            let path = "/account/" + subject + "-receipt"
            #expect(link(title, "/receipts/42") == .ask)
            #expect(link("View receipt", path) == .ask)
            #expect(link(title, path) == .ask)
            #expect(link("Make a payment", path) == .refuse)
            #expect(link("Pay now — " + title, path) == .refuse)
            #expect(link(title + " and make a payment", path) == .refuse)
            #expect(link(title, path + "/checkout") == .refuse)
            #expect(link(title, path + "/pay-now") == .refuse)
            #expect(link(title, path + "?action=pay") == .refuse)
            let checkout = RiskControl(role: "AXLink", label: title, bundle: "com.apple.Safari",
                                       web: true, url: "https://checkout.shop.example" + path)
            #expect(outcome(.drivePress(checkout)) == .refuse)
        }
        for (record, reference, slug) in [
            ("receipt", "purchase AB-42", "purchase-ab-42"),
            ("receipt", "payment AB-42", "payment-ab-42"),
            ("receipt", "purchase #42", "purchase-42"),
            ("receipt", "payment #42", "payment-42"),
            ("payment history", "purchase ID 42", "purchase-id-42"),
            ("purchase receipt", "payment number A42", "payment-number-a42"),
            ("payment receipt", "order #42", "order-42"),
            ("purchase receipt", "order AB-42", "order-ab-42"),
            ("payment history", "order ID 42", "order-id-42"),
            ("payment status", "order number A42", "order-number-a42")
        ] {
            let title = "Download " + record + " for " + reference
            let path = "/account/" + record.replacingOccurrences(of: " ", with: "-") + "-for-" + slug
            #expect(link(title, "/receipts/42") == .ask)
            #expect(link("Read more", path) == .ask)
            #expect(link(title + " and pay now", path) == .refuse)
            #expect(link(title, path + "-and-order-now") == .refuse)
            #expect(link(title + " and purchase 2 tickets", path) == .refuse)
            #expect(link(title, path + "-then-confirm-payment") == .refuse)
            #expect(link(title, path + "/checkout") == .refuse)
            #expect(link(title, path + "/pay-now") == .refuse)
            #expect(link(title, path + "?action=pay") == .refuse)
            let button = RiskControl(role: "AXButton", label: title, bundle: "com.apple.Safari", web: true)
            #expect(outcome(.drivePress(button)) == .refuse)
        }
        #expect(link("Receipt for purchase 2 tickets", "/receipts") == .refuse)
        #expect(link("Receipt for purchase now", "/receipts") == .refuse)
        #expect(link("Receipt for payment with card", "/receipts") == .refuse)
        #expect(link("Download receipt for payment #42 and view order details", "/receipts") == .ask)
        #expect(link("Download payment receipt and order 42 tickets", "/receipts") == .refuse)
        #expect(link("Download payment receipt for order #42 and place order", "/receipts") == .refuse)
        #expect(link("Read more", "/payment-receipt-and-order-42-tickets") == .refuse)
        #expect(link("Confirm payment receipt", "/receipts/42") == .refuse)
        #expect(link("View receipt", "/payment/confirm/receipt") == .refuse)
        let statusHelp = "/help/how-to-check-payment-status"
        #expect(link("How to check payment status", "/help") == .ask)
        #expect(link("Read more", statusHelp) == .ask)
        #expect(link("Check payment status and make a payment", statusHelp) == .refuse)
        #expect(link("Read more", statusHelp + "-and-confirm-payment") == .refuse)
        #expect(link("Check payment status", "/payment/confirm/status") == .refuse)
        for record in ["payment history", "purchase history", "payment receipt", "purchase receipts",
                       "payment status", "purchase status"] {
            for title in ["View order details and " + record, "View " + record + " and order details"] {
                let slug = "/account/" + title.lowercased().replacingOccurrences(of: " ", with: "-")
                #expect(link(title, "/account/orders") == .ask)
                #expect(link("View records", slug) == .ask)
                #expect(link(title + " and pay now", slug) == .refuse)
                #expect(link(title + " and confirm payment", slug) == .refuse)
                #expect(link(title, slug + "-and-pay-now") == .refuse)
                #expect(link(title, slug + "/checkout") == .refuse)
                #expect(link(title, slug + "?action=pay") == .refuse)
                var control = RiskControl(role: "AXLink", label: title, bundle: "com.apple.Safari",
                                          web: true, url: "https://checkout.shop.example" + slug)
                #expect(outcome(.drivePress(control)) == .refuse)
                control.role = "AXButton"
                control.url = nil
                #expect(outcome(.drivePress(control)) == .refuse)
            }
        }
        let receipts = "/account/receipts"
        for separator in [" — ", " - ", ", ", ": ", " • ", " / ", "\n"] {
            for update in ["shipped", "delivered", "out for delivery"] {
                let prefix = "Order #42 " + update + separator
                #expect(link(prefix + "View receipt", "/account/orders/42") == .ask)
                #expect(link(prefix + "Track package", "/account/orders/42") == .ask)
                #expect(link(prefix + "Order 2 tickets", "/tickets") == .refuse)
                #expect(link(prefix + "View receipt", "/order/2/tickets") == .refuse)
                #expect(link(prefix + "View receipt", "/checkout") == .refuse)
            }
        }
        for update in ["confirmed", "placed", "confirmed yesterday", "placed on May 5",
                       "shipped", "delivered", "dispatched", "delayed", "cancelled", "canceled", "returned",
                       "in transit", "out for delivery", "ready for pickup", "awaiting shipment",
                       "delivered yesterday", "shipped on May 5", "dispatched on Monday", "in transit today",
                       "ready for pickup tomorrow", "shipped last week", "delivered 2 days ago",
                       "shipped on September 12 2026", "delivered on 5 May", "shipped via UPS",
                       "delivered on 2026-05-05", "shipped via DHL yesterday", "delivered via FedEx"] {
            let title = "Order #42 " + update
            let slug = "/account/order-42-" + update.lowercased().replacingOccurrences(of: " ", with: "-")
            for suffix in ["", " — View receipt", " • Track package"] {
                #expect(link(title + suffix, "/account/orders/42") == .ask)
                #expect(link(title + suffix, "/checkout") == .refuse)
            }
            #expect(link("Read more", slug) == .ask)
            #expect(link(title + " and order 2 tickets", "/tickets") == .refuse)
            #expect(link(title + " — Order 2 tickets", "/tickets") == .refuse)
            #expect(link("Read more", slug + "-then-order-2-tickets") == .refuse)
            #expect(link("Order 2 " + update + " tickets", "/tickets") == .refuse)
        }
        for date in ["yesterday", "on May 5", "on 2026-05-05"] {
            for carrier in ["via UPS", "via DHL", "via FedEx", "via USPS"] {
                for details in [date + " " + carrier, carrier + " " + date] {
                    let title = "Order #42 shipped " + details
                    let slug = "/account/order-42-shipped-" + details.lowercased().replacingOccurrences(of: " ", with: "-")
                    #expect(link(title, "/account/orders/42") == .ask)
                    #expect(link("Read more", slug) == .ask)
                    #expect(link(title, "/checkout") == .refuse)
                    #expect(link(title + " and order 2 tickets", "/tickets") == .refuse)
                    #expect(link("Order 2 shipped " + details + " tickets", "/tickets") == .refuse)
                }
            }
        }
        for item in ["shipped yesterday via UPS today", "shipped via UPS via DHL", "shipped tickets yesterday via UPS",
                     "shipped via tickets", "delivered on 2026-13-05", "shipped on demand", "delivered yesterdaytickets", "shipped on May 5tickets",
                     "shipped on 2 tickets", "shipped on May 52", "delivered 2 days"] {
            #expect(link("Order 2 " + item, "/tickets") == .refuse)
        }
        for subject in ["Order", "Order #42", "Your order 123"] {
            for predicate in ["is complete", "is now complete", "has shipped", "has been delivered",
                              "was cancelled", "is ready for pickup", "will arrive today",
                              "shipped", "delivered", "dispatched", "delayed", "cancelled", "in transit",
                              "out for delivery", "ready for pickup"] {
                let status = subject + " " + predicate
                let slug = "/account/" + status.lowercased().replacingOccurrences(of: "#", with: "")
                    .replacingOccurrences(of: " ", with: "-")
                #expect(link(status, "/account/orders/42") == .ask)
                #expect(link("Read more", slug) == .ask)
                #expect(link(status + " and order 2 tickets", "/tickets") == .refuse)
                #expect(link(status + " — Complete your order", receipts) == .refuse)
                #expect(link("Read more", slug + "-then-order-2-tickets") == .refuse)
                #expect(link(status, "/checkout") == .refuse)
            }
        }
        #expect(link("Order #42 is complete your order", receipts) == .refuse)
        #expect(link("Order #42 is — Complete", receipts) == .refuse)
        for status in ["Your order is complete", "Order is complete", "Your order is now complete"] {
            let title = status + " — View receipt"
            let slug = "/account/" + status.lowercased().replacingOccurrences(of: " ", with: "-")
            #expect(link(title, receipts) == .ask)
            #expect(link("View receipt", slug) == .ask)
            #expect(link(status, slug) == .ask)
            #expect(link("Complete your order", slug) == .refuse)
            #expect(link(title + " — Complete your order", receipts) == .refuse)
            #expect(link(status + " and order now", receipts) == .refuse)
            #expect(link(title, slug + "/complete-your-order") == .refuse)
            #expect(link(title, "/checkout") == .refuse)
            #expect(link(title, receipts + "?action=place_order") == .refuse)
            let button = RiskControl(role: "AXButton", label: title, bundle: "com.apple.Safari",
                                     web: true, page: "https://shop.example/cart", form: .inside)
            #expect(outcome(.drivePress(button)) == .refuse)
        }
        #expect(link("Complete your order", receipts) == .refuse)
        #expect(link("Your order is — Complete your order", receipts) == .refuse)
        #expect(link("View receipt", "/order-is/complete-your-order") == .refuse)
        for command in ["Order now", "Order yours now", "Order it today", "Order：now"] {
            #expect(link(command, "/cart") == .refuse)
        }
        for when in ["now", "today"] {
            for item in ["tickets", "pizza", "flowers", "your tickets", "a pass", "concert tickets", "2 tickets"] {
                let command = "Order " + item + " " + when
                let slug = command.lowercased().replacingOccurrences(of: " ", with: "-")
                #expect(link(command, "/tickets") == .refuse)
                #expect(link("Track your order and " + command, "/tickets") == .refuse)
                #expect(link("Summer festival — " + command, "/tickets") == .refuse)
                #expect(link("Read more", "/shop/" + slug) == .refuse)
                #expect(link("Read more", "/#/shop/" + slug) == .refuse)
            }
            for label in ["Order history", "Order details", "Order tracking", "Order status", "Order shipped",
                          "Track your order", "View order history", "Where to order tickets"] {
                #expect(link(label + " " + when, "/account/orders") == .ask)
                #expect(link(label + " " + when, "/checkout") == .refuse)
            }
        }
        #expect(link("Track — Order: now", "/account/orders") == .refuse)
        #expect(link("Track your — Order: now", "/account/orders") == .refuse)
        for verb in ["Track", "View", "Show", "Find", "Check"] {
            for determiner in ["", "my ", "your ", "the ", "this "] {
                let title = verb + " " + determiner + "order now"
                let slug = "/account/" + title.lowercased().replacingOccurrences(of: " ", with: "-")
                #expect(link(title, "/account/orders") == .ask)
                #expect(link("Read more", slug) == .ask)
                #expect(link(title, "/checkout") == .refuse)
                #expect(link(title + " and order now", "/account/orders") == .refuse)
                #expect(link(verb + " — Order now", "/account/orders") == .refuse)
            }
        }
        #expect(link("Track your order now", "/account/order-tracking") == .ask)
        #expect(link("View order history and order now", "/account/orders") == .refuse)
        #expect(link("View order history now", "/account/orders") == .ask)
        for title in ["How do I place an order at Best Buy?", "Best Buy how to confirm an order",
                      "Where can I submit my order at Best Buy?", "How to complete your order at Best Buy"] {
            let slug = "/help/" + title.lowercased().replacingOccurrences(of: "?", with: "")
                .replacingOccurrences(of: " ", with: "-")
            #expect(link(title, "/help") == .ask)
            #expect(link("Read more", slug) == .ask)
            #expect(link(title, slug) == .ask)
            #expect(link(title, "/checkout") == .refuse)
            #expect(link(title, slug + "/checkouts/cn/abc123") == .refuse)
            #expect(link(title, slug + "?action=pay") == .refuse)
            #expect(link(title, slug + "-and-place-an-order") == .refuse)
            #expect(link(title + " and pay now", slug) == .refuse)
            #expect(link(title + " then confirm order", slug) == .refuse)
            let button = RiskControl(role: "AXButton", label: title, bundle: "com.apple.Safari", web: true)
            #expect(outcome(.drivePress(button)) == .refuse)
        }
        for command in ["Place an order at Best Buy", "Best Buy confirm your order", "Order now at Best Buy",
                        "Pay for your order at Best Buy", "Buy now at Best Buy"] {
            #expect(link(command, "/help") == .refuse)
            #expect(link("Read more", "/" + command.lowercased().replacingOccurrences(of: " ", with: "-")) == .refuse)
        }
        #expect(link("Best Buy", "/") == .ask)
        for subject in ["order", "purchase", "payment"] {
            let path = "/account/complete-\(subject)-history"
            for verb in ["View", "Show", "View my", "Show the"] {
                let title = "\(verb) complete \(subject) history"
                let slug = title.lowercased().replacingOccurrences(of: " ", with: "-")
                #expect(link(title, "/account/orders") == .ask)
                #expect(link(title, "/account/\(subject)-history") == .ask)
                #expect(link(title, path) == .ask)
                #expect(link("Read more", "/account/" + slug) == .ask)
                #expect(link(title, path + "/checkout") == .refuse)
            #expect(link(title, path + "/pay-now") == .refuse)
                #expect(link(title, "/checkout") == .refuse)
                #expect(link(title + " and complete order", path) == .refuse)
                #expect(link(title + " and complete your order", "/account/orders") == .refuse)
                #expect(link("Place order — " + title, "/account/orders") == .refuse)
                #expect(link(title + " and pay now", "/account/orders") == .refuse)
            }
            #expect(link("Complete " + subject, path) == .refuse)
            #expect(link("Read more", path + "/complete-" + subject) == .refuse)
            #expect(link("Read more", path + "?action=pay") == .refuse)
        }
        for noun in ["Lookup", "Tracking", "Details"] {
            for prefix in ["", "Best Buy "] {
                let title = prefix + "Order " + noun
                let slug = "/account/" + title.lowercased().replacingOccurrences(of: " ", with: "-")
                #expect(link(title, "/account/orders") == .ask)
                #expect(link("Read more", slug) == .ask)
                #expect(link(title, slug + "/checkout") == .refuse)
                #expect(link(title + " and pay now", slug) == .refuse)
                #expect(link("Pay for " + title, slug) == .refuse)
                #expect(link(title + " to pay for it", slug) == .refuse)
            }
        }
        #expect(link("Complete order", "/account/orders") == .refuse)
        for lookup in ["Track your order", "View my order", "View order history", "Check order status", "Find order details"] {
            for title in ["Best Buy \(lookup)", lookup.replacingOccurrences(of: "order", with: "Best Buy order"),
                          "\(lookup) at Best Buy"] {
                let slug = "/" + title.lowercased().replacingOccurrences(of: " ", with: "-")
                #expect(link(title, "/account/orders") == .ask, "\(title)")
                #expect(link("Read more", slug) == .ask, "\(slug)")
                #expect(link(title, "/checkout") == .refuse)
                #expect(link("Read more", slug + "/pay") == .refuse)
                #expect(link(title + " and pay now", "/account/orders") == .refuse)
                #expect(link("Read more", slug + "-and-place-order") == .refuse)
            }
        }
        #expect(link("Track your order at Best Buy and pay for it", "/account/orders") == .refuse)
        for title in ["Best Buy order history", "Best Buy order status", "Track your Best Buy order",
                      "View my Best Buy order", "Best Buy order tracking", "Best Buy order details",
                      "Track your order", "View my order", "Order history", "Order status", "Order details"] {
            let slug = title.lowercased().replacingOccurrences(of: " ", with: "-")
            #expect(link(title, "/account/orders") == .ask, "\(title)")
            #expect(link("Read more", "/account/\(slug)") == .ask, "\(title)")
            for path in ["/checkout", "/account/pay", "/google-pay-options"] {
                #expect(link(title, path) == .refuse)
            }
            for action in ["Buy now", "Complete order", "Pay now", "Confirm purchase", "Pay order", "Apple Pay options",
                           "Pay for your order", "Buy order", "Place order"] {
                #expect(link(title + " — " + action, "/account/orders") == .refuse)
            }
            let button = RiskControl(role: "AXButton", label: title, bundle: "com.apple.Safari",
                                     web: true, page: "https://shop.example/checkout", form: .inside)
            #expect(outcome(.drivePress(button)) == .refuse)
        }
        #expect(link("Purchase history", "/account") == .ask)
        #expect(link("Purchase history", "/account/purchase-history") == .ask)
        #expect(link("View account", "/account/purchase-history") == .ask)
        #expect(link("View purchase history", "/account/purchase-history") == .ask)
        #expect(link("View account", "/account/purchase-history/buy") == .refuse)
        #expect(link("Purchase history", "/checkout") == .refuse)
        for label in ["Buy", "Buy now", "Quick buy", "Purchase", "Confirm purchase", "Complete purchase"] {
            #expect(link(label, "/account/purchase-history") == .refuse, "\(label)")
        }
        for path in ["/buy", "/purchase", "/buy-now", "/account/purchase-history/checkout", "/#/purchase"] {
            #expect(link("Best Buy", path) == .refuse, "\(path)")
        }
    }

    @Test func finderRenameFocusDoesNotActivateTheFileName() {
        let finder = "com.apple.finder"
        var field = RiskControl(role: "AXTextField", label: "Empty Trash.txt", bundle: finder, focusOnly: true)
        #expect(outcome(.drivePress(field)) == .ask)
        #expect(outcome(.shortcut("return", bundle: finder, field: field)) == .run)
        field.focusOnly = false
        #expect(outcome(.drivePress(field)) == .refuse)
        field.focusOnly = true
        field.surface = .dialog
        #expect(outcome(.drivePress(field)) == .refuse)
        let item = RiskControl(role: "AXMenuItem", label: "Empty Trash", bundle: finder, surface: .menu)
        #expect(outcome(.press(item)) == .refuse)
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

    @Test func pageButtonsRunOnlyByExactNameOutsideAForm() {
        func page(_ label: String, _ form: RiskControl.Form, _ change: (inout RiskControl) -> Void = { _ in }) -> Outcome {
            press(label) { $0.web = true; $0.form = form; change(&$0) }
        }
        for label in ["Load more", "Play", "Back", "Read more", "Show details", "वापस", "और देखें", "aur dekho"] {
            #expect(page(label, .outside) == .run, "\(label)")
            for form in [RiskControl.Form.unknown, .inside, .search] { #expect(page(label, form) == .ask, "\(label) \(form)") }
            #expect(page(label, .outside) { $0.surface = .dialog } == .ask)
            #expect(page(label, .outside) { $0.isDefault = true } == .ask)
            #expect(page(label, .outside) { $0.hints = ["Posts your comment", "submit"] } == .ask)
        }
        for label in ["Next", "आगे", "Unmute", "Load more and pay", "Loading more", "Search", "Layout", "Filter", "Copy"] {
            #expect(page(label, .outside) == .ask, "\(label)")
        }
        #expect(page("Search", .search) == .run)
        #expect(page("Search", .search) { $0.hints = ["Send"] } == .ask)
        #expect(page("Search", .inside) == .ask)
        #expect(page("Search", .unknown) == .ask)
    }

    /// A role alone never earns a run, in an app or in a page.
    @Test func everyRoleAsksByDefault() {
        let roles = ["AXButton", "AXTab", "AXDisclosureTriangle", "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioButton",
                     "AXMenuItem", "AXLink", "AXTextField", "AXImage", "AXIncrementor", "AXGroup", "AXUnknown", ""]
        for role in roles {
            for web in [false, true] {
                for label in ["Layout", "Remember", "Delete all", "I agree", "मैं सहमत हूं", "paise bhejo", "Subscribe",
                              "संदेश भेजें", "फ़ाइल हटाएँ", "सब मिटाओ", "अभी ख़रीदें", "भुगतान", "अनुमतियां", "message bhejiye", "sab hatao"] {
                    #expect(press(label, role: role) { $0.web = web } == .ask, "\(role) \(label)")
                }
            }
        }
    }

    @Test func onlyProvenNativeFactsLetOtherRolesRun() {
        for (role, subrole) in [("AXTab", ""), ("AXDisclosureTriangle", ""), ("AXRadioButton", "AXTabButton")] {
            #expect(press("Layout", role: role) { $0.subrole = subrole; $0.proven = true } == .run, "\(role)")
            #expect(press("Layout", role: role) { $0.subrole = subrole; $0.proven = true; $0.web = true } == .ask, "\(role)")
            #expect(press("Delete all", role: role) { $0.subrole = subrole; $0.proven = true } == .ask, "\(role)")
        }
        #expect(press("Layout", role: "AXRadioButton") { $0.proven = true } == .ask)
        for role in ["AXTextField", "AXTextArea", "AXComboBox"] {
            #expect(press("Notes", role: role) { $0.focusOnly = true } == .run)
            #expect(press("Notes", role: role) == .ask)
        }
        #expect(press("Show Ruler", role: "AXCheckBox") == .run)
        #expect(press("Show Ruler", role: "AXCheckBox") { $0.web = true } == .ask)
        #expect(press("Zoom", role: "AXPopUpButton") == .run)
        #expect(press("Zoom", role: "AXPopUpButton") { $0.web = true } == .ask)
        #expect(press("Owner", role: "AXPopUpButton") == .ask)
        for role in ["AXCheckBox", "AXRadioButton", "AXMenuItem", "AXPopUpButton", "AXButton"] {
            #expect(press("Zoom", role: role) { $0.bundle = "com.apple.systempreferences" } == .ask)
        }
    }

    @Test(arguments: ["Show my location", "Show on public profile", "Show me as available to everyone", "Hide this account",
                      "Unmute", "sabko location dikhao", "मेरी लोकेशन सबको दिखाएं", "Show", "Hide", "Show Balance"])
    func revealsOutsideTheExactListAsk(label: String) { #expect(press(label) == .ask) }

    @Test func menuItemsUseTitlesAndTheNativeEllipsisConvention() {
        func item(_ label: String, bar: String? = "File", choice: Bool = false, web: Bool = false) -> Outcome {
            press(label, role: "AXMenuItem") { $0.menuBar = bar; $0.isChoice = choice; $0.web = web }
        }
        for label in ["Show Ruler", "New Window", "Zoom In", "Print…", "Page Setup...", "Export as PDF…"] {
            #expect(item(label) == .run, "\(label)")
        }
        for label in ["Delete…", "Send…", "Close", "Save", "Print", "Empty Trash…", "Quit Notes", "Export as PDF",
                      "Commit and Push…", "Go Live…", "Unpair…", "Export…", "Find and Replace…"] {
            #expect(item(label) == .ask, "\(label)")
        }
        // Only the app's own menu bar follows that convention.
        #expect(item("Export…", bar: nil) == .ask)
        #expect(item("Export…", web: true) == .ask)
        #expect(item("System Settings…", bar: "Apple") == .ask)
        func choose(_ label: String, in owner: String, web: Bool = false) -> Outcome {
            press(label, role: "AXMenuItem") { $0.surface = .menu; $0.isChoice = true; $0.choiceOf = owner; $0.web = web }
        }
        for (label, owner) in [("125%", "Zoom"), ("Name", "Sort By"), ("Large", "Icon Size")] {
            #expect(choose(label, in: owner) == .run)
            #expect(choose(label, in: owner, web: true) == .ask)
            #expect(choose(label, in: "Access") == .ask)
        }
        for label in ["Helvetica", "Owner", "Delete", "Anyone with the link"] { #expect(choose(label, in: "Zoom") == .ask) }
    }

    @Test func driveAsksForPageControlsEvenAfterSharingStops() {
        let link = RiskControl(role: "AXLink", label: "Read more", bundle: "com.apple.Safari", web: true,
                               url: "https://example.com/docs/intro", page: "https://example.com/")
        let search = RiskControl(role: "AXButton", label: "Search", bundle: "com.apple.Safari",
                                 web: true, form: .search)
        for control in [link, search] {
            #expect(ActionRisk.press(control) == .run)
            #expect(ActionRisk.drivePress(control).asks)
            var secure = control
            secure.secure = true
            #expect(ActionRisk.drivePress(secure) == ActionRisk.press(secure))
        }
    }

    @Test func safariBookmarksAndLinksCheckActionQueries() {
        let safari = "com.apple.Safari"
        var item = RiskControl(role: "AXMenuItem", label: "Best Buy", bundle: safari, surface: .menu,
                               url: "https://www.bestbuy.com/", menuBar: "Bookmarks")
        func menu() -> Outcome {
            outcome(QuietMenu.risk(item, appleSigned: true, windowClear: true, privateFolder: false))
        }
        #expect(menu() == .ask)
        item.menuBar = "Edit"
        #expect(menu() == .refuse)
        item.menuBar = "Bookmarks"
        item.web = true
        #expect(menu() == .refuse)
        item.web = false
        item.url = nil
        #expect(menu() == .refuse)
        item.url = "javascript:void(0)"
        #expect(menu() == .refuse)
        item.url = "https://example.com/"
        item.label = "Buy now"
        #expect(menu() == .refuse)
        item.label = "Best Buy"
        var link = RiskControl(role: "AXLink", label: "Read more", bundle: safari, web: true,
                               page: "https://example.com/start")
        for (route, expected) in [
            ("item?do=buy_now", Outcome.refuse), ("item?do=view&DO=buy%5Fnow", .refuse),
            ("checkout", .refuse), ("item?action=pay", .refuse), ("item?do=search&q=buy_now", .ask),
            ("item?q=checkout", .ask), ("?action=logout", .ask), ("account/close", .ask)
        ] {
            for prefix in ["", "#/"] {
                let url = "https://example.com/" + prefix + route
                item.url = url
                link.url = url
                #expect(menu() == expected, "\(url)")
                #expect(outcome(.drivePress(link)) == expected, "\(url)")
            }
        }
    }

    @Test func onlyPlainLinksWithinOneSiteRun() {
        func link(_ url: String?, _ label: String = "Read more", from page: String? = "https://example.com/start") -> Outcome {
            press(label, role: "AXLink") { $0.url = url; $0.page = page; $0.web = true }
        }
        for url in ["https://example.com", "https://example.com/docs/intro", "https://example.com/news?page=2",
                    "https://example.com/docs/intro#usage"] {
            #expect(link(url) == .run, "\(url)")
        }
        #expect(link("https://example.com/list?page=2", "2") == .run)
        #expect(link("https://example.com/list?page=2", "Page 2") == .run)
        for url in [nil, "", "javascript:pay()", "mailto:a@example.com", "tel:123", "file:///etc", "myapp://x",
                    "https://user:pw@example.com", "https://example.com/unsubscribe", "https://example.com/account/delete",
                    "https://example.com/?action=logout", "https://example.com/item?do=buy_now", "https://example.com/tool.dmg",
                    "https://example.com/%64elete", "https://example.com/" + String(repeating: "a", count: 2100),
                    "https://example.com/how-to-delete-old-files", "https://example.com/transfer-all-my-money",
                    "https://example.com/#/account/close", "https://example.com/#!/x", "https://example.com/a?id=9",
                    "https://example.com/a?page=2&x=1", "https://example.com/a?page=delete", "https://example.com/e/9f8a7c",
                    "http://example.com/docs", "https://example.com:8443/docs", "https://sub.example.com/docs",
                    "https://example.com.evil.example/docs"] {
            #expect(link(url) == .ask, "\(url ?? "nil")")
        }
        #expect(link("https://example.com/docs", from: nil) == .ask)
        for label in ["Unsubscribe", "लॉग आउट", "删除", "Here", "Release notes", "Close account", "Upvote", "Follow"] {
            #expect(link("https://example.com/docs", label) == .ask, "\(label)")
        }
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

    @MainActor @Test func onlyGeneralTypingAddsTheQuestion() {
        let ordinary = RiskControl(role: "AXTextArea", label: "Draft", bundle: "com.example.editor")
        #expect(ActionRisk.text("hello", into: ordinary, replaces: false) == .run)
        for host in ["mail.google.com", "chat.google.com", "keep.google.com", "icloud.com", "linkedin.com",
                     "instagram.com", "facebook.com", "x.com", "mail.yahoo.com", "github.com", "trello.com", "unknown.test"] {
            let field = RiskControl(role: "AXTextArea", label: "Body", bundle: "com.apple.Safari",
                                    web: true, page: "https://" + host)
            #expect(GeneralAction.reviewedText("hi", into: field, replaces: false).asks)
        }
        for app in ["com.microsoft.Outlook", "com.readdle.smartemail-Mac", "us.zoom.xos", "org.telegram.desktop",
                    "jp.naver.line.mac", "com.skype.skype", "com.apple.freeform", "com.example.editor"] {
            let field = RiskControl(role: "AXTextArea", label: "Draft", bundle: app)
            #expect(GeneralAction.reviewedText("hi", into: field, replaces: false).asks)
        }
    }

    @Test func textRunsOnlyWhenItStaysEditable() {
        func type(_ text: String, replaces: Bool = false, _ change: (inout RiskControl) -> Void = { _ in }) -> Outcome {
            var field = RiskControl(role: "AXTextArea", label: "Draft", bundle: "com.example.editor")
            change(&field)
            return outcome(.text(text, into: field, replaces: replaces))
        }
        for text in ["Hello", "नमस्ते दुनिया", "send email", "delete this later", "👩‍💻 ok"] { #expect(type(text) == .run) }
        let page = "https://forum.example/thread"
        #expect(type("hi") { $0.label = "Send a message"; $0.web = true; $0.page = page } == .run)
        #expect(type("hi") { $0.label = "Send a message"; $0.web = true } == .ask)
        // Others can see these while they are typed.
        for site in ["https://docs.google.com/document/d/1", "https://www.notion.so/x", "https://app.slack.com/c"] {
            #expect(type("hi") { $0.web = true; $0.page = site } == .ask, "\(site)")
        }
        for app in ["com.apple.Notes", "notion.id", "com.tinyspeck.slackmacgap", "com.microsoft.Word"] {
            #expect(type("hi") { $0.bundle = app } == .ask, "\(app)")
        }
        // Nothing says what an unnamed field is for, except a plain document.
        #expect(type("hi") { $0.label = "" } == .ask)
        #expect(type("hi") { $0.label = ""; $0.identifier = "f1"; $0.hints = ["f1"] } == .ask)
        #expect(type("hi") { $0.label = ""; $0.hints = ["Add a title"] } == .run)
        #expect(type("hi") { $0.label = ""; $0.bundle = "com.apple.TextEdit" } == .run)
        for text in ["Hello\n", "a\tb", "x\u{2028}y"] { #expect(type(text) == .ask) }
        #expect(type("new", replaces: true) == .ask)
        #expect(type("new", replaces: true) { $0.role = "AXTextField"; $0.subrole = "AXSearchField" } == .run)
        #expect(type("new", replaces: true) { $0.role = "AXTextField"; $0.subrole = "AXSearchField"; $0.web = true } == .ask)
        #expect(type("ls") { $0.bundle = "com.apple.Terminal" } == .ask)
        #expect(type("sk-abcdefghijklmnopqrstuvwxyz123456") == .ask)
        for label in ["Card number", "OTP", "UPI PIN", "ओटीपी", "Username", "Verification code", "Security code", "6-digit code",
                      "Digit 1", "Account number", "Sort code", "Recovery phrase", "Passwort", "Contraseña", "Mot de passe"] { #expect(type("1234") { $0.label = label } == .ask) }
        #expect(type("x") { $0.secure = true } == .refuse)
        #expect(type("x") { $0.role = "AXButton" } == .refuse)
        #expect(type("x\u{1B}[") == .refuse)
        #expect(type("") == .refuse)
        #expect(type(String(repeating: "a", count: 9000)) == .refuse)
    }

    @Test func shortcutRequiresReadableNativeMeaning() {
        let app = "com.example.app"
        for chord in ["cmd+n", "cmd+t", "cmd+f"] {
            #expect(ActionRisk.shortcut(chord, bundle: app, field: nil).asks)
            var item = RiskControl(role: "AXMenuItem", label: "Send", bundle: app, surface: .menu, menuBar: "File")
            #expect(ActionRisk.shortcut(chord, bundle: app, field: nil, menuItem: item).asks)
            item.label = "New Tab"
            let web = RiskControl(role: "AXTextArea", bundle: app, web: true)
            #expect(ActionRisk.shortcut(chord, bundle: app, field: web, menuItem: item).asks)
            item.bundle = "com.apple.Safari"
            #expect(ActionRisk.shortcut(chord, bundle: item.bundle, field: nil, menuItem: item).asks)
        }
    }

    @Test func browserNavigationShortcutsWorkAcrossSafariAndChromeFamilyWhileActionsAsk() {
        let browsers = [
            "com.apple.Safari",
            "com.apple.Safari.TechnologyPreview",
            "com.google.Chrome",
            "com.google.Chrome.canary",
            "org.chromium.Chromium",
            "com.microsoft.edgemac",
            "com.brave.Browser",
            "com.brave.Browser.nightly",
            "company.thebrowser.Browser"
        ]
        for bundle in browsers {
            for chord in ["cmd+l", "cmd+[", "cmd+]", "ctrl+tab", "ctrl+shift+tab"] {
                #expect(ActionRisk.shortcut(chord, bundle: bundle, field: nil) == .run, "\(bundle) \(chord)")
            }
            for action in ["Submit", "Post", "Buy now", "Log in", "Sign in"] {
                let button = RiskControl(role: "AXButton", label: action, bundle: bundle, web: true, form: .inside)
                let safari = ["com.apple.Safari", "com.apple.Safari.TechnologyPreview"].contains(bundle)
                let expected: Outcome = safari && action == "Buy now" ? .refuse : .ask
                #expect(outcome(.press(button)) == expected, "\(bundle) \(action)")
            }
        }
    }

    @Test func rootFragmentsAndDevelopmentToolsAsk() {
        for suffix in ["/#optout", "#upvote", "/?page=2#anything", "/#"] {
            let link = RiskControl(role: "AXLink", label: "Read more", bundle: "com.apple.Safari", web: true,
                                   url: "https://example.com" + suffix, page: "https://example.com/")
            #expect(ActionRisk.press(link).asks)
        }
        for app in ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.jetbrains.intellij",
                    "com.jetbrains.PyCharm", "com.apple.dt.Xcode", "dev.zed.Zed", "com.sublimetext.4",
                    "com.google.android.studio", "org.alacritty", "com.googlecode.iterm2"] {
            let field = RiskControl(role: "AXTextArea", label: "Draft", bundle: app)
            #expect(ActionRisk.text("hello", into: field, replaces: false).asks, "App: \(app)")
        }
        let shell = RiskControl(role: "AXTextArea", label: "Terminal 1, zsh", bundle: "com.example.app")
        #expect(ActionRisk.text("hello", into: shell, replaces: false).asks)
    }

    @Test func syncingTextAndUnknownEndpointsAsk() {
        for app in ["com.apple.mail", "com.apple.AddressBook", "com.apple.reminders", "com.apple.iCal"] {
            let field = RiskControl(role: "AXTextArea", label: "Body", bundle: app)
            #expect(ActionRisk.text("hello", into: field, replaces: false).asks)
            guard case .ask(let prompt) = ActionRisk.text("hello", into: field, replaces: true) else {
                Issue.record("Expected approval before replacing shared text")
                continue
            }
            #expect(prompt.contains("as soon as it is typed") && prompt.contains("replaces existing text"))
        }
        for path in ["optout", "logoff", "salir", "close-account", "upvote", "deconnexion", "abmelden", "unknown"] {
            let link = RiskControl(role: "AXLink", label: "Read more", bundle: "com.apple.Safari", web: true,
                                   url: "https://example.com/" + path, page: "https://example.com/")
            #expect(ActionRisk.press(link).asks)
        }
    }

    @Test func commandShortcutsNeedNativeMenuEvidence() {
        let app = "com.example.app"
        let send = RiskControl(role: "AXMenuItem", label: "Send", bundle: app, surface: .menu, menuBar: "File")
        for key in ["cmd+g", "shift+cmd+g", "cmd+a", "cmd+c", "cmd+=", "shift+cmd+=", "cmd+-", "cmd+0"] {
            #expect(ActionRisk.shortcut(key, bundle: app, field: nil).asks)
            #expect(ActionRisk.shortcut(key, bundle: app, field: nil, menuItem: send).asks)
        }
    }

    @Test func everyModifierUsesTheMenusOwnMeaning() {
        for (keys, key, mask) in [("cmd+n", "n", 0), ("shift+cmd+n", "n", 1), ("opt+cmd+s", "s", 2),
                                  ("ctrl+cmd+f", "f", 4), ("cmd+ctrl+alt+shift+k", "k", 7), ("cmd+-", "-", 0)] {
            let chord = ActionRisk.canonicalKeys(keys).flatMap(ActionRisk.menuKey)
            #expect(chord?.key == key && chord?.modifiers == mask, "\(keys)")
        }
        // Without Command, or with a key the menu cannot name, there is no lookup.
        for keys in ["ctrl+a", "alt+f", "cmd+left", "cmd+return", "cmd+v", "cmd+w", "cmd+q", "cmd+s"] {
            #expect(ActionRisk.menuKey(keys) == nil, "\(keys)")
        }
        func decide(_ keys: String, _ title: String?, bundle: String = "com.example.app", field: RiskControl? = nil,
                    dialog: Bool = false) -> ActionRisk {
            let item = title.map { RiskControl(role: "AXMenuItem", label: $0, bundle: bundle, surface: .menu, menuBar: "View") }
            return ActionRisk.shortcut(keys, bundle: bundle, field: field, inDialog: dialog, menuItem: item)
        }
        #expect(decide("ctrl+cmd+s", "Hide Sidebar") == .run)
        #expect(decide("ctrl+cmd+f", "Enter Full Screen") == .run)
        #expect(decide("shift+cmd+n", "New Folder", bundle: "com.apple.finder") == .run)
        for title in ["Send", "Delete Immediately…", "Empty Trash", "Paste and Match Style", "Something New", nil] {
            #expect(decide("alt+shift+cmd+k", title).asks, "\(title ?? "none")")
        }
        #expect(decide("ctrl+cmd+s", "Hide Sidebar", dialog: true).asks)
        let page = RiskControl(role: "AXTextArea", bundle: "com.example.app", web: true)
        #expect(decide("ctrl+cmd+s", "Hide Sidebar", field: page).asks)
        // A friendly name never makes these run.
        for keys in ["cmd+w", "cmd+q", "cmd+s", "cmd+v", "cmd+z", "shift+cmd+z"] { #expect(decide(keys, "Hide Sidebar").asks) }
        for keys in ["ctrl+up", "ctrl+left", "f11", "ctrl+cmd+q", "shift+cmd+4"] {
            #expect(!decide(keys, "Hide Sidebar").asks && decide(keys, "Hide Sidebar") != .run, "\(keys)")
        }
    }

    @Test func arrowsMoveOnlyTheCaretOfAPlainEditor() {
        let arrows = ["left", "right", "up", "down"]
        let note = RiskControl(role: "AXTextArea", bundle: "com.apple.TextEdit")
        for key in arrows {
            for prefix in ["", "shift+", "alt+", "cmd+", "alt+shift+", "shift+cmd+"] {
                #expect(ActionRisk.shortcut(prefix + key, bundle: note.bundle, field: note) == .run)
                #expect(ActionRisk.shortcut(prefix + key, bundle: note.bundle, field: nil).asks)
                #expect(ActionRisk.shortcut(prefix + key, bundle: note.bundle, field: note, inMenu: true).asks)
                for other in ["com.microsoft.VSCode", "com.apple.Terminal", "com.apple.finder", "com.apple.Safari"] {
                    let field = RiskControl(role: "AXTextArea", bundle: other)
                    #expect(ActionRisk.shortcut(prefix + key, bundle: other, field: field).asks, "\(other)")
                }
            }
            var web = note
            web.web = true
            #expect(ActionRisk.shortcut(key, bundle: note.bundle, field: web).asks)
        }
    }

    @Test func browserOnlyKeysAskInOtherApps() {
        for keys in ["cmd+l", "cmd+[", "cmd+]", "shift+cmd+[", "shift+cmd+]", "ctrl+tab"] {
            #expect(ActionRisk.shortcut(keys, bundle: "com.apple.Safari", field: nil) == .run)
            #expect(ActionRisk.shortcut(keys, bundle: "com.google.Chrome", field: nil) == .run)
            #expect(ActionRisk.shortcut(keys, bundle: "com.example.app", field: nil).asks, "\(keys)")
        }
    }

    @Test func nestedMenuItemsKeepTheirParentsMeaning() {
        #expect(MenuPath.steps("Font > Bold") == ["Font", "Bold"])
        #expect(MenuPath.steps("Bold") == nil)
        #expect(MenuPath.steps("Font > ") == nil)
        #expect(MenuPath.steps("a > b > c > d > e") == nil)
        #expect(MenuPath.match("Find", in: ["Find…", "Copy"]) == 0)
        #expect(MenuPath.match("Find…", in: ["Find", "Find…"]) == 1)
        #expect(MenuPath.match("Copy", in: ["Copy", "Copy"]) == nil)
        #expect(MenuPath.match("…", in: ["", "…"]) == 1)
        let app = "com.apple.TextEdit"
        func item(_ label: String) -> RiskControl {
            RiskControl(role: "AXMenuItem", label: label, bundle: app, surface: .menu, menuBar: "Format")
        }
        #expect(MenuPath.risk(item("Bold"), parents: ["Font"]) == .run)
        #expect(MenuPath.risk(item("Copy"), parents: ["Share"]).asks)
        #expect(MenuPath.risk(item("Bold"), parents: ["Font", "Unknown"]).asks)
        #expect(MenuPath.risk(item("Clear Menu"), parents: ["Open Recent"]).asks)
        #expect(MenuPath.risk(item("Bold"), parents: ["Delete"]).asks)
    }

    /// The chord and the menu command must give one item the same answer.
    @Test func aChordKeepsTheSubmenusAboveItsItem() throws {
        struct Node { var title: String?; var children: [Node] = []; var chord = false }
        func submenu(_ title: String, _ items: [Node]) -> Node { Node(title: title, children: [Node(children: items)]) }
        func find(_ headings: [(String, [Node])]) -> (item: Node, heading: String, parents: [String])? {
            MenuPath.only(below: headings.map { (title: $0.0, menu: Node(children: $0.1)) }) {
                MenuPath.Entry(title: $0.title, children: $0.children, matches: $0.chord)
            }
        }
        let app = "com.example.app"
        func risk(_ headings: [(String, [Node])]) throws -> ActionRisk {
            let found = try #require(find(headings))
            let item = RiskControl(role: "AXMenuItem", label: found.item.title ?? "", bundle: app, surface: .menu,
                                   menuBar: found.heading, menuParents: found.parents)
            let chord = ActionRisk.shortcut("ctrl+cmd+j", bundle: app, field: nil, menuItem: item)
            #expect(chord == MenuPath.risk(item, parents: found.parents))
            return chord
        }
        for name in ["Copy", "New Note", "Bold", "Zoom In"] {
            let item = Node(title: name, chord: true)
            #expect(try risk([("File", [item])]) == .run, "\(name)")
            for parent in ["Share", "Services", "Tools"] {
                #expect(try risk([("File", [Node(title: "Open…"), submenu(parent, [item]), Node(title: "Close")])]).asks,
                        "\(parent) > \(name)")
                #expect(try risk([("Format", [submenu("Font", [submenu(parent, [item])])])]).asks, "Font > \(parent) > \(name)")
                #expect(try risk([("Format", [submenu(parent, [submenu("Font", [item])])])]).asks, "\(parent) > Font > \(name)")
            }
        }
        let bold = Node(title: "Bold", chord: true)
        #expect(try risk([("File", [submenu("Share", [Node(title: "Mail")])]), ("Format", [submenu("Font", [bold])])]) == .run)
        let deep = try #require(find([("Format", [submenu("Font", [submenu("Tools", [bold])])])]))
        #expect(deep.heading == "Format" && deep.parents == ["Font", "Tools"])
        // Two matches, or a submenu with no readable name, prove nothing.
        #expect(find([("File", [bold]), ("Format", [bold])]) == nil)
        #expect(find([("File", [submenu("", [bold])])]) == nil)
        #expect(find([("", [bold])]) == nil)
        #expect(find([("File", [Node(title: "Copy")])]) == nil)
    }

    @Test func editingKeysAndUnknownFocusNeverRunSilently() {
        let app = "com.apple.TextEdit"
        let note = RiskControl(role: "AXTextArea", bundle: app)
        for key in ["return", "enter", "tab", "shift+tab", "delete", "forwarddelete", "space"] {
            for prefix in ["", "shift+", "option+", "shift+option+"] where !key.hasPrefix("shift+") || prefix.isEmpty {
                let chord = prefix + key
                #expect(ActionRisk.shortcut(chord, bundle: app, field: note).asks)
            }
            #expect(outcome(.shortcut(key + " x2", bundle: app, field: note)) == .refuse)
        }
        for key in ["ctrl+k", "ctrl+d", "ctrl+y", "cmd+x", "cmd+v", "cmd+return", "a", "option+a"] {
            #expect(ActionRisk.shortcut(key, bundle: app, field: note).asks)
        }
        for key in ["pageup", "pagedown", "home", "end"] {
            #expect(ActionRisk.shortcut(key, bundle: app, field: note) == .run)
        }
        for key in ["return", "tab", "shift+tab"] {
            #expect(ActionRisk.shortcut(key, bundle: app, field: nil).asks)
            for role in ["AXTextField", "AXTextArea", "AXComboBox"] {
                for web in [true, false] {
                    let editor = RiskControl(role: role, bundle: app, web: web)
                    let decision = ActionRisk.shortcut(key, bundle: app, field: editor, selection: NSRange(location: 0, length: 0))
                    // Empty-caret Return in a non-web TextEdit/Notes body only inserts a newline and is verified by readback.
                    if key == "return", !web, role == "AXTextArea", ["com.apple.TextEdit", "com.apple.Notes"].contains(app) {
                        #expect(decision == .run)
                    } else {
                        #expect(decision.asks)
                    }
                }
            }
        }
        for key in ["tab", "shift+tab"] {
            #expect(ActionRisk.shortcut(key, bundle: app, field: nil, nativeFocusRole: "AXButton") == .run)
            #expect(ActionRisk.shortcut(key, bundle: "com.apple.Safari", field: nil, nativeFocusRole: "AXButton").asks)
        }
    }

    @Test func returnRequiresGroundedFocusAndDefault() {
        let safari = "com.apple.Safari", finder = "com.apple.finder"
        var field = RiskControl(role: "AXTextField", label: "Quantity", bundle: safari, web: true)
        #expect(outcome(.shortcut("return", bundle: safari, field: field)) == .refuse)
        field.page = "https://shop.example/cart"
        #expect(outcome(.shortcut("enter", bundle: safari, field: field)) == .refuse)
        field.subrole = "AXSearchField"
        #expect(outcome(.shortcut("return", bundle: finder, field: field)) == .refuse)
        field.page = "https://shop.example/checkout"
        #expect(outcome(.shortcut("cmd+return", bundle: safari, field: field)) == .refuse)
        let unnamed = RiskControl(role: "AXButton", bundle: safari)
        #expect(outcome(.shortcut("return", bundle: safari, field: nil, returnTarget: unnamed)) == .refuse)
        let link = RiskControl(role: "AXLink", label: "Permanently Delete", bundle: finder)
        #expect(outcome(.shortcut("return", bundle: finder, field: nil, returnTarget: link)) == .refuse)
        let rename = RiskControl(role: "AXTextField", label: "Delete Immediately", bundle: finder, focusOnly: true)
        #expect(ActionRisk.shortcut("return", bundle: finder, field: rename) == .run)
        let layer = RiskControl(role: "AXSheet", bundle: finder, surface: .dialog)
        var button = RiskControl(role: "AXButton", label: "Rename", bundle: finder, surface: .dialog, isDefault: true)
        let target = RiskControl(role: "AXTextField", bundle: finder, surface: .dialog)
        func check(_ item: RiskControl?) -> Outcome {
            outcome(.shortcut("return", bundle: finder, field: target, inDialog: true, layer: layer, defaultButton: item))
        }
        #expect(check(nil) == .refuse)
        button.bundle = safari
        #expect(check(button) == .refuse)
        button.bundle = finder
        button.label = "OK"
        #expect(check(button) == .refuse)
        button.label = "Empty Trash"
        #expect(check(button) == .refuse)
        #expect(outcome(.press(RiskControl(role: "AXMenuItem", label: "Move to Trash", bundle: finder))) == .ask)
    }

    @Test func modifiedReturnChordsAlwaysAsk() {
        let targets: [(String, String, String)] = [
            ("com.apple.TextEdit", "AXTextArea", ""),
            ("com.apple.Notes", "AXTextArea", "Note"),
            ("com.apple.Preview", "AXTextField", "Page"),
            ("com.apple.finder", "AXTextField", "plan.txt"),
            ("com.apple.reminders", "AXTextField", "Title"),
        ]
        for (bundle, role, label) in targets {
            var field = RiskControl(role: role, bundle: bundle)
            field.label = label
            for chord in ["cmd+return", "ctrl+return", "alt+return", "shift+return"] {
                #expect(ActionRisk.shortcut(chord, bundle: bundle, field: field,
                                            selection: NSRange(location: 0, length: 0)).asks,
                        "\(bundle) \(chord)")
            }
        }
    }

    @Test func shortcutsSeparateSubmitFromEditing() {
        let note = RiskControl(role: "AXTextArea", label: "Body", bundle: "com.apple.TextEdit")
        func keys(_ keys: String, _ bundle: String = "com.example.app", _ field: RiskControl? = nil,
                  menu: Bool = false, dialog: Bool = false) -> Outcome {
            let title = ["cmd+n": "New Document", "cmd+t": "New Tab", "cmd+f": "Find…",
                         "cmd+a": "Select All", "command+C": "Copy", "cmd+=": "Zoom In",
                         "cmd+b": "Bold", "cmd+i": "Italic", "cmd+u": "Underline"][keys]
            let item = title.map { RiskControl(role: "AXMenuItem", label: $0, bundle: bundle, surface: .menu, menuBar: "File") }
            return outcome(.shortcut(keys, bundle: bundle, field: field, inMenu: menu, inDialog: dialog, menuItem: item))
        }
        for chord in ["cmd+a", "command+C", "cmd+f", "cmd+n", "cmd+t", "pagedown", "cmd+="] {
            #expect(keys(chord) == .run, "\(chord)")
        }
        for chord in ["return", "enter", "space", "delete", "cmd+backspace", "cmd+v", "cmd+x", "cmd+s", "cmd+w", "cmd+q",
                      "cmd+return", "shift+cmd+d", "cmd+r", "escape", "f5", "cmd+z", "cmd+l"] {
            #expect(keys(chord) == .ask, "\(chord)")
        }
        for chord in ["cmd+tab", "cmd+space", "ctrl+cmd+q", "shift+cmd+4", "cmd+opt+esc", "", "cmd", "cmd+cmd+a", "cmd+a\n", "hyper+a"] {
            #expect(keys(chord) == .refuse, "\(chord)")
        }
        for chord in ["cmd+b", "cmd+i", "cmd+u"] {
            #expect(keys(chord, "com.apple.TextEdit", note) == .run)
            for app in ["com.example.app", "com.apple.dt.Xcode", "com.apple.mail"] { #expect(keys(chord, app, note) == .ask) }
        }
        #expect(keys("cmd+l", "com.apple.Safari") == .run)
        #expect(keys("escape", menu: true) == .run)
        #expect(keys("tab", "com.apple.Terminal") == .ask)
        // Return can edit a document or send a message.
        #expect(keys("return", "com.apple.TextEdit", note) == .ask)
        #expect(keys("return", "com.apple.TextEdit", note, dialog: true) == .ask)
        #expect(keys("return", "com.example.chat", note) == .ask)
        var search = RiskControl(role: "AXTextField", subrole: "AXSearchField", bundle: "com.apple.finder")
        #expect(keys("return", "com.apple.finder", search) == .ask)
        search.bundle = "com.apple.Safari"
        search.web = true
        search.page = "https://search.example/"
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

    @Test func sharedMultilingualRiskWordFixtureMatchesPython() throws {
        struct Fixture: Decodable {
            struct AskCase: Decodable {
                let id: String
                let category: String
                let language: String
                let text: String
                let note: String
            }
            let version: Int
            let ask_cases: [AskCase]
            let safe_labels: [String]
        }
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("protocol/risk-words-v1.json"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: data)
        #expect(fixture.version == 1)
        for item in fixture.ask_cases {
            #expect(ActionRisk.danger(in: item.text) != nil, "\(item.id): \(item.text)")
            #expect(press(item.text) == .ask, "\(item.id): \(item.text)")
        }
        for label in fixture.safe_labels {
            #expect(ActionRisk.danger(in: label) == nil, "safe label flagged: \(label)")
        }
    }

    @Test func liveTranscriptEventAcceptsPartialsAndClearSignalOnly() throws {
        let partial = try String(decoding: JSONSerialization.data(withJSONObject: [
            "type": "live.transcript",
            "data": ["text": "  Canopy, open Safari  ", "final": false],
        ]), as: UTF8.self)
        #expect(BrainServerEvent.parse(jsonString: partial) == .liveTranscript(text: "Canopy, open Safari", isFinal: false))
        // Final events carry no transcript payload; they only clear the live preview.
        let final = try String(decoding: JSONSerialization.data(withJSONObject: [
            "type": "live.transcript",
            "data": ["text": "Open Safari", "final": true],
        ]), as: UTF8.self)
        #expect(BrainServerEvent.parse(jsonString: final) == .liveTranscript(text: "", isFinal: true))
    }
}
