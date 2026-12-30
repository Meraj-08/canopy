import AppKit
import CanopyBrainClient
import SwiftUI
import Testing
@testable import Canopy

/// One of every row in section 3.4, made up for tests only.
@MainActor
private enum Sample {
    static let long = (1...60).map { "Line \($0) of a long message that goes on." }.joined(separator: "\n") + "\nTHE END"
    static let address = "https://example.com/" + String(repeating: "a-very-long-part/", count: 60) + "?to=someone@evil.example"

    static func picture(_ size: CGSize = CGSize(width: 800, height: 500),
                        at point: CGPoint = CGPoint(x: 610, y: 120)) throws -> ApprovalCard.Picture {
        let view = ZStack {
            Color(white: 0.93)
            RoundedRectangle(cornerRadius: 8).fill(.blue).frame(width: 120, height: 36).position(x: 610, y: 120)
            Text("Canvas").font(.largeTitle).foregroundStyle(.black)
        }
        let image = try RenderSupport.image(of: view, size: size, scale: 1)
        let data = try #require(image.representation(using: .png, properties: [:]))
        return try #require(ApprovalCard.Picture(data: data, point: point, size: size))
    }

    static func mail(_ text: String = "Hi, shall we have the picnic on Sunday?") -> ApprovalCard {
        ApprovalCard(situation: .send(.init(kind: .email, to: "test@example.com", subject: .some("Picnic"), text: text)),
                     app: "Mail", window: "Picnic", control: .init(name: "Send", isOutlined: true))
    }

    static func steps(isPrivate: Bool = false) throws -> ApprovalCard {
        ApprovalCard(situation: .steps(try #require(.init([
            .init(action: .open, app: "Notes", window: "All notes"),
            .init(action: .press("New Note"), app: "Notes", window: "All notes"),
            .init(action: .type("Milk, bread, apples", into: "Body", isFromRequest: true, isPrivate: isPrivate),
                  app: "Notes", window: "New note"),
            .init(action: .type("Bought on Sunday", into: "Body", isFromRequest: false, isPrivate: isPrivate),
                  app: "Notes", window: "New note"),
            .init(action: .select("Shopping"), app: "Notes", window: "All notes")
        ]))))
    }

    static func press(_ index: Int?, _ total: Int?, name: String = "Load more", row: String? = nil) -> ApprovalCard {
        ApprovalCard(situation: .unclear, app: "Safari", window: "Orders",
                     control: .init(name: name, row: row, isOutlined: true), press: .init(index: index, total: total))
    }

    static func all() throws -> [(name: String, card: ApprovalCard)] {
        var again = mail()
        again.mayHaveWorked = true
        var countedDelete = press(2, 5, name: "Delete", row: "Trip to Goa")
        countedDelete.situation = .delete(item: "Trip to Goa")
        return [
            ("send", mail()),
            ("delete", .init(situation: .delete(item: "plan.txt"), app: "Finder", window: "Documents",
                             control: .init(name: "Move to Trash", isOutlined: true))),
            ("pay", .init(situation: .pay(amount: "₹1,499", seller: nil), app: "Safari", window: "Checkout",
                          control: .init(name: "Pay now", isOutlined: true))),
            ("password", .init(situation: .password, app: "Safari", window: "Sign in")),
            ("replace", .init(situation: .replace(before: "Meet at 5", after: "Meet at 6"), app: "TextEdit", window: "plan.txt")),
            ("save", .init(situation: .save(file: "plan.txt"), app: "TextEdit", window: "plan.txt")),
            ("close", .init(situation: .close(name: "plan.txt"), app: "TextEdit", window: "plan.txt")),
            ("paste", .init(situation: .paste, app: "Notes", window: "Shopping")),
            ("type", .init(situation: .type("See you at six", isPrivate: false), app: "Messages", window: "Family")),
            ("steps", try steps()),
            ("rename", .init(situation: .rename(from: "plan.txt", to: "trip.txt"), app: "Finder", window: "Documents")),
            ("unclear", .init(situation: .unclear, app: "Preview", window: "map.pdf", control: .init(name: nil, isOutlined: true))),
            ("repeat", again),
            ("counted", countedDelete),
            ("counted-no-numbers", press(nil, nil)),
            ("position", .init(situation: .position(try picture()), app: "Chess", window: "Game 1")),
            ("request", .init(situation: .request(agent: "Claude Code", text: "Open Finder and make a folder named Receipts.", mode: "Act"))),
            ("check-first", .init(situation: .checkFirst, app: "Mail")),
            ("long-text", mail(long)),
            ("long-address", .init(situation: .unclear, app: "Safari", window: "News", control: .init(name: "Read more", isOutlined: true),
                                   address: .known(address))),
            ("long-names", .init(situation: .rename(from: String(repeating: "old name ", count: 30), to: String(repeating: "new", count: 90)),
                                 app: String(repeating: "App ", count: 40), window: String(repeating: "Window ", count: 40),
                                 mayHaveWorked: true, reasons: [String(repeating: "A long reason. ", count: 30)])),
            ("counted-save", .init(situation: .save(file: "plan.txt"), app: "TextEdit", window: "plan.txt",
                                   control: .init(name: "Save", isOutlined: true), press: .init(index: 2, total: 3))),
            ("look-alike", .init(situation: .rename(from: "plan final.txt", to: "plan  final.txt\u{200D}"),
                                 app: "Finder", window: "Documents")),
            ("hindi", .init(situation: .send(.init(kind: .email, to: "mitra@example.com", subject: .some("रविवार की पिकनिक"),
                                                  text: "नमस्ते, क्या हम रविवार को मिलें?\nकृपया बताइए।")),
                            app: "Mail", window: "रविवार की पिकनिक", control: .init(name: "भेजें", isOutlined: true)))
        ]
    }
}

@MainActor
struct ApprovalWordsTests {
    @Test func everySituationHasItsTitleAndReason() throws {
        let expected: [String: (title: String, warning: String?)] = [
            "send": ("Send this email?", "This leaves your Mac. Pip can’t undo it."),
            "delete": ("Delete this?", "Pip can’t undo this."),
            "pay": ("Allow this payment step?", "Check the amount and the seller yourself. Pip can’t undo this."),
            "password": ("Pip doesn’t type passwords", "Sign in yourself, then choose Continue."),
            "replace": ("Replace this?", "The new text takes the place of the old text."),
            "save": ("Save changes to “plan.txt”?", "Saving replaces the previous version."),
            "close": ("Close “plan.txt”?", "Unsaved changes may be lost."),
            "paste": ("Paste here?", "Pip can’t see what is on the clipboard."),
            "type": ("Type this here?", "Others may see this as soon as it is typed."),
            "steps": ("Do these 5 steps?", "Others may see this as soon as it is typed."),
            "rename": ("Rename “plan.txt” to “trip.txt”?", nil),
            "unclear": ("Is this the right button?", "Pip isn’t sure what it does."),
            "repeat": ("Do this again?", "It may already have worked."),
            "counted": ("Press “Delete” again? (2 of 5)", "The button may now belong to another item."),
            "position": ("Click here?", nil),
            "request": ("“Claude Code” wants Canopy to do this", nil),
            "check-first": ("Check Mail first", "An earlier task may have changed something there.")
        ]
        let cards = Dictionary(uniqueKeysWithValues: try Sample.all().map { ($0.name, $0.card) })
        for (name, words) in expected {
            let card = try #require(cards[name])
            #expect(card.title == words.title)
            if let warning = words.warning { #expect(card.warnings.contains(warning), "\(name)") }
        }
    }

    @Test func aRepeatStillSaysWhatItRepeatsAndKeepsEveryWarning() {
        var card = Sample.mail()
        card.mayHaveWorked = true
        card.reasons = ["Text in a terminal can run commands."]
        #expect(card.cannotBeUndone)
        #expect(card.details.first == .facts([
            .init(name: "Step", value: "Send this email"), .init(name: "To", value: "test@example.com"),
            .init(name: "Subject", value: "Picnic"), .init(name: "Button", value: "Send")
        ]))
        #expect(card.warnings == ["This leaves your Mac. Pip can’t undo it.", "It may already have worked.",
                                  "The button is outlined on screen.", "Text in a terminal can run commands."])
        card.press = .init(index: 2, total: 3)
        #expect(card.title == "Press “Send” again? (2 of 3)")
        #expect(card.warnings.contains("This leaves your Mac. Pip can’t undo it."))
        #expect(card.warnings.contains("It may already have worked."))
    }

    @Test func impossibleNumbersShowNoPlaceAndStillAskAsARepeat() {
        for (index, total) in [(nil, nil), (2, nil), (nil, 5), (0, 5), (6, 5), (-1, 5), (1, 1), (2, 21)] as [(Int?, Int?)] {
            let card = Sample.press(index, total)
            #expect(card.title == "Press “Load more” again?")
            #expect(card.press?.stopped == "You stopped the rest.")
            #expect(card.yesAnswer == .allowed)
        }
        #expect(Sample.press(1, 5).title == "Press “Load more”? (1 of 5)")
        #expect(Sample.press(2, 5).press?.stopped == "Pressed 1 of 5 times. You stopped the rest.")
        #expect(Sample.press(20, 20).title.hasSuffix("(20 of 20)"))
    }

    @Test func whatCannotBeReadIsSaid() {
        let card = ApprovalCard(situation: .send(.init(to: nil, subject: .some(nil), text: nil)), address: .unreadable)
        #expect(card.place == "Pip can’t read the app’s name · window without a name")
        #expect(card.details == [
            .facts([.init(name: "To", value: nil), .init(name: "Subject", value: nil), .init(name: "Address", value: nil)]),
            .text("Pip can’t read the text.", title: nil)
        ])
        let unclear = ApprovalCard(situation: .unclear, app: "Preview", window: "map.pdf")
        #expect(unclear.warnings.contains("Pip can’t outline it on screen."))
        #expect(!unclear.warnings.contains("It is outlined on screen."))
    }

    @Test func listsHoldTwoToFiveStepsAndMarkSharedText() throws {
        let step = ApprovalCard.Step(action: .open, app: "Notes")
        for count in [0, 1, 6, 40] { #expect(ApprovalCard.StepList(Array(repeating: step, count: count)) == nil) }
        for count in 2...5 { #expect(ApprovalCard.StepList(Array(repeating: step, count: count))?.steps.count == count) }
        #expect(try Sample.steps(isPrivate: false).warnings == [ApprovalCard.othersMaySee])
        #expect(try Sample.steps(isPrivate: true).warnings.isEmpty)
    }

    @Test func aSpotThatCannotBeShownIsNoQuestion() throws {
        let good = try Sample.picture()
        for point in [CGPoint(x: -1, y: 5), CGPoint(x: 800, y: 5), CGPoint(x: 5, y: 500), CGPoint(x: CGFloat.nan, y: 5)] {
            #expect(ApprovalCard.Picture(data: good.data, point: point, size: good.size) == nil)
        }
        #expect(ApprovalCard.Picture(data: Data("no".utf8), point: .zero, size: good.size) == nil)
        #expect(ApprovalCard.Picture(data: good.data, point: .zero, size: CGSize(width: 500, height: 800)) == nil)
        #expect(ApprovalCard.Picture(data: good.data, point: .zero, size: .zero) == nil)
    }

    @Test func textFromAppsCannotHideOrReorderAnything() {
        #expect(ApprovalText.exact("a\u{202E}b\u{200B}c\u{3164}") == "a[hidden character]b[hidden character]c[hidden character]")
        #expect(ApprovalText.exact("one\r\ntwo\u{2028}three\tfour") == "one\ntwo\nthree\tfour")
        #expect(ApprovalText.exact("क्\u{200D}ष 👩\u{200D}💻 ❤️") == "क्\u{200D}ष 👩\u{200D}💻 ❤️")
        #expect(ApprovalText.exact("\u{200D}\u{200D}") == "[hidden character][hidden character]")
        #expect(ApprovalText.line("") == nil)
        #expect(ApprovalText.quoted("שלום") == "“\u{2068}שלום\u{2069}”")
        // Our own words can't be imitated with a line break in a name.
        let card = ApprovalCard(situation: .close(name: "a”?\nPip can undo this"), app: "X\nY", window: "Z")
        #expect(!card.title.contains("\n"))
        #expect(card.place == "X[line break]Y · Z")
    }

    /// Two names and how they differ.
    private static let twins: [(String, String, String)] = [
        ("plan final.txt", "plan  final.txt", "spaces or line breaks"),
        ("plan final.txt", " plan final.txt", "spaces or line breaks"),
        ("plan final.txt", "plan final.txt ", "spaces or line breaks"),
        ("plan final.txt", "plan\u{00A0}final.txt", "spaces or line breaks"),
        ("plan final.txt", "plan\tfinal.txt", "spaces or line breaks"),
        ("plan final.txt", "plan\nfinal.txt", "spaces or line breaks"),
        ("plan final.txt", "plan\u{FE0F} final.txt", "hidden characters"),
        ("plan final.txt", "plan\u{FE01} final.txt", "hidden characters"),
        ("plan final.txt", "plan\u{200C} final.txt", "hidden characters"),
        ("plan final.txt", "plan final.txt\u{200D}", "hidden characters"),
        ("plan final.txt", "plan f\u{200B}inal.txt", "hidden characters"),
        ("plan final.txt", "plan  final.txt\u{200D}", "spaces or line breaks and hidden characters")
    ]

    @Test func namesThatDifferNeverLookTheSame() {
        for (one, other, way) in Self.twins {
            let shown = ApprovalText.line(other) ?? ""
            #expect(ApprovalText.line(one) == one)
            #expect(shown != one)
            #expect(shown.contains("["))
            for (old, new) in [(one, other), (other, one)] {
                let card = ApprovalCard(situation: .rename(from: old, to: new), app: "Finder", window: "Documents")
                #expect(card.title == "Rename “\(old == one ? one : shown)” to “\(new == one ? one : shown)”?")
                #expect(card.details == [.facts([.init(name: "Name now", value: ApprovalText.line(old)),
                                                 .init(name: "New name", value: ApprovalText.line(new))])])
                #expect(card.warnings.first == "The names look alike but are not the same. They differ in \(way).")
            }
            // The same holds for whoever or whatever a single name stands for.
            let mail = { ApprovalCard(situation: .send(.init(to: $0))).details }
            let save = { ApprovalCard(situation: .save(file: $0)).title }
            let link = { ApprovalCard(situation: .unclear, address: .known($0)).details }
            #expect(mail(one) != mail(other))
            #expect(save(one) != save(other))
            #expect(link(one) != link(other))
        }
    }

    @Test func namesDrawnTheSameAreExplained() {
        for (one, other, way) in [
            ("café.txt", "cafe\u{0301}.txt", "how the same letters are stored"),
            ("plan.txt", "pl\u{0430}n.txt", "letters that look the same"),
            ("क्त", "क्\u{200D}त", "hidden characters"),
            ("❤\u{FE0F}\u{200D}🔥", "❤\u{200D}🔥", "hidden characters")
        ] {
            #expect(ApprovalText.hiddenDifference(one, other) == way)
            #expect(ApprovalText.hiddenDifference(other, one) == way)
            #expect(ApprovalCard(situation: .rename(from: one, to: other)).warnings.first?.hasSuffix("They differ in \(way).") == true)
        }
        // Both read "a[space]" on the card.
        #expect(ApprovalText.hiddenDifference("a[space]", "a ") != nil)
        #expect(ApprovalText.hiddenDifference("a", "a") == nil)
        #expect(ApprovalText.hiddenDifference("plan.txt", "trip.txt") == nil)
        #expect(ApprovalCard(situation: .replace(before: "a b", after: "a  b")).warnings
            .contains("The old and new text look alike but are not the same. They differ in spaces or line breaks."))
    }

    /// The same name without anything that can't be seen.
    private static func bare(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { ![0x200C, 0x200D, 0xFE0E, 0xFE0F].contains($0.value) }))
    }

    @Test func joinersStayOnlyWhereTheyBelong() {
        for text in ["क्\u{200D}ष", "क्\u{200C}ष", "उन्\u{200D}हें", "ज़्\u{200D}य", "ক্\u{200C}ষ", "ක්\u{200D}ෂ", "👩\u{200D}💻", "❤\u{FE0F}",
                     "🏳\u{FE0F}\u{200D}🌈", "👨\u{200D}👩\u{200D}👧\u{200D}👦", "👩🏻\u{200D}❤\u{FE0F}\u{200D}💋\u{200D}👨🏼", "👩🏽\u{200D}🚀",
                     "Hi 👩\u{200D}💻, क्\u{200D}ष", "1\u{FE0F}\u{20E3}"] {
            #expect(Array(ApprovalText.exact(text).unicodeScalars) == Array(text.unicodeScalars))
            #expect(!ApprovalCard(situation: .save(file: text)).title.contains(ApprovalText.hidden))
            // Kept, but still pointed out when it is the only difference.
            for (old, new) in [(text, Self.bare(text)), (Self.bare(text), text)] {
                #expect(ApprovalCard(situation: .rename(from: old, to: new)).warnings.first
                    == "The names look alike but are not the same. They differ in hidden characters.")
            }
        }
        for text in ["क्\u{200C}A.txt", "क्\u{200D}A.txt", "क्\u{200C}अ", "क्\u{200C}ষ", "क्\u{200C}1", "A्\u{200C}क", "्\u{200C}क",
                     "क्\u{200C}\u{200C}ष", "👩\u{200D}🔥", "😀\u{200D}😀", "👩\u{200D}💻\u{200D}🔥", "👩\u{200D}\u{200D}💻",
                     "👩\u{FE0F}\u{200D}💻", "a\u{200D}", "a\u{200D}b", "क\u{200D}ष", "क्\u{200D}", "👩\u{200D}", "👩\u{200D}a", "a\u{FE0F}", "1\u{FE0F}",
                     "😀\u{FE0F}", "❤\u{FE0E}", "❤\u{FE0F}\u{FE0F}", "\u{FE0F}"] {
            let shown = ApprovalText.exact(text)
            #expect(shown.contains(ApprovalText.hidden), "\(text.unicodeScalars.map(\.value))")
            #expect(!shown.unicodeScalars.contains { $0.value == 0x200C || $0.value == 0x200D })
            // A single name, a recipient and either side of a rename.
            #expect(ApprovalCard(situation: .save(file: text)).title.contains(ApprovalText.hidden))
            if case .facts(let facts)? = ApprovalCard(situation: .send(.init(to: text))).details.first {
                #expect(facts.first == .init(name: "To", value: shown))
            } else {
                Issue.record("The card has no recipient row")
            }
            for (old, new) in [(text, Self.bare(text)), (Self.bare(text), text)] where !Self.bare(text).isEmpty {
                let card = ApprovalCard(situation: .rename(from: old, to: new))
                #expect(card.title.contains(ApprovalText.hidden))
                #expect(card.warnings.first == "The names look alike but are not the same. They differ in hidden characters.")
            }
        }
    }

    @Test func aSingleNameShowsAJoinerThatJoinsNothing() {
        let card = ApprovalCard(situation: .save(file: "क्\u{200C}A.txt"), app: "TextEdit", window: "Notes")
        #expect(card.title == "Save changes to “क्[hidden character]A.txt”?")
    }

    @Test func aMovedSpaceOrHiddenCharacterIsNamed() {
        for (one, other, way) in [
            ("a aa", "aa a", "spaces or line breaks"),
            ("é aa", "e\u{0301}a a", "spaces or line breaks"),
            ("aa\u{200B}a", "a\u{200B}aa", "hidden characters"),
            ("a\u{200B} b", "a \u{200B}b", "hidden characters"),
            ("a b\u{200B}", "a  b\u{200B}", "spaces or line breaks"),
            ("é b", "e\u{0301} b", "how the same letters are stored"),
            ("a aa", "aa \u{0430}", "spaces or line breaks and letters that look the same")
        ] {
            #expect(ApprovalText.hiddenDifference(one, other) == way)
            #expect(ApprovalText.hiddenDifference(other, one) == way)
        }
    }

    @Test func aCountOrRepeatNeverHidesTheStepOrItsTarget() throws {
        let targets: [(ApprovalCard.Situation, [ApprovalCard.Fact])] = [
            (.save(file: "a.txt"), [.init(name: "Step", value: "Save changes to “a.txt”"), .init(name: "File", value: "a.txt")]),
            (.close(name: "a.txt"), [.init(name: "Step", value: "Close “a.txt”"), .init(name: "Window", value: "a.txt")]),
            (.rename(from: "a.txt", to: "b.txt"), [.init(name: "Step", value: "Rename “a.txt” to “b.txt”"),
                                                   .init(name: "Name now", value: "a.txt"), .init(name: "New name", value: "b.txt")]),
            (.delete(item: "a.txt"), [.init(name: "Step", value: "Delete this"), .init(name: "Item", value: "a.txt")]),
            (.paste, [.init(name: "Step", value: "Paste here")]),
            // A plain press: the title already says it, and the button follows.
            (.unclear, [])
        ]
        for (situation, facts) in targets {
            let plain = ApprovalCard(situation: situation, app: "TextEdit", window: "a.txt", control: .init(name: "OK", isOutlined: true))
            for (count, repeated) in [(ApprovalCard.CountedPress(index: 2, total: 5), false), (.init(index: 1, total: 5), false),
                                      (.init(index: nil, total: nil), true), (nil, true)] {
                var card = plain
                card.press = count
                card.mayHaveWorked = repeated
                let isPress = situation == .unclear && count == nil
                #expect(card.details == [.facts((isPress ? [.init(name: "Step", value: "Press “OK”")] : facts)
                                                + [.init(name: "Button", value: "OK")])])
                if let count { #expect(card.title == "Press “OK”" + (count.isRepeat ? " again?" : "?") + (count.place.map { " (\($0))" } ?? "")) }
                #expect(Set(plain.warnings.filter { !$0.contains("outlined") }).isSubset(of: card.warnings))
            }
        }
    }

    @Test func aShortenedNameIsGivenInFullBelow() throws {
        let name = String(repeating: "x", count: 200) + ".command"
        let card = ApprovalCard(situation: .rename(from: "a.txt", to: name), app: "Finder", window: "Documents")
        #expect(card.title.count < 100)
        #expect(card.title.contains(".command"))
        #expect(card.details == [.facts([.init(name: "Name now", value: "a.txt"), .init(name: "New name", value: name)])])
        let piled = "a" + String(repeating: "\u{0301}", count: 5000) + ".app"
        #expect(ApprovalText.short(piled).unicodeScalars.count < 60)
        #expect(ApprovalText.short(piled).hasSuffix(".app"))
        let reason = String(repeating: "Why ", count: 100) + "end."
        let asked = ApprovalCard(situation: .paste, app: "Notes", window: "A", reasons: [reason])
        #expect(asked.details == [.facts([.init(name: "Reason", value: reason)])])
    }
}

@MainActor
struct ApprovalSessionTests {
    private final class Clock {
        var time = ContinuousClock.now
        var answers: [ApprovalAnswer] = []
    }

    private func session(_ card: ApprovalCard, _ clock: Clock, deadline: ContinuousClock.Instant? = nil) -> ApprovalSession {
        let session = ApprovalSession(card, deadline: deadline, now: { clock.time }) { clock.answers.append($0) }
        session.becameVisible()
        return session
    }

    private let paste = ApprovalCard(situation: .paste, app: "Notes", window: "Shopping")

    @Test func ordinaryCardStartsOnlyAtFirstVisibility() {
        let clock = Clock()
        let session = ApprovalSession(paste, now: { clock.time }) { clock.answers.append($0) }
        session.read(length: 100, seenTo: 100, visible: 100)
        #expect(!session.canSayYes)
        session.sayYes(.realClick)
        clock.time += .seconds(45)
        #expect(session.tick() == nil)
        #expect(clock.answers.isEmpty)
        session.becameVisible()
        #expect(session.secondsLeft == 30)
        #expect(session.canSayYes)
        clock.time += .seconds(29)
        session.becameVisible()
        session.tick()
        #expect(session.secondsLeft == 1)
        clock.time += .seconds(1)
        session.sayYes(.realClick)
        #expect(clock.answers == [.expired])
    }

    @Test func replacementRespectsAnEarlierOwnerExpiry() {
        let clock = Clock()
        let card = ApprovalCard(situation: .replace(before: "draft", after: "outline"), app: "Notes")
        let end = clock.time + .seconds(25)
        let session = ApprovalSession(card, deadline: end, now: { clock.time }) { clock.answers.append($0) }
        clock.time += .seconds(15)
        session.becameVisible()
        #expect(session.secondsLeft == 10)
        session.read(length: 100, seenTo: 100, visible: 100)
        #expect(session.canSayYes)
        clock.time = end
        session.sayYes(.realClick)
        #expect(clock.answers == [.expired])
    }

    @Test func visibilityCannotRenewAuthorityOrUndoStop() {
        let clock = Clock()
        let end = clock.time + .seconds(10)
        let session = ApprovalSession(paste, deadline: end, now: { clock.time }) { clock.answers.append($0) }
        let stopped = ApprovalSession(paste, now: { clock.time }) { clock.answers.append($0) }
        stopped.withdraw()
        clock.time = end
        stopped.becameVisible()
        session.becameVisible()
        session.sayYes(.realClick)
        #expect(clock.answers == [.withdrawn, .expired])
    }

    @Test func thirtySecondsOfSilenceMeansNo() {
        let clock = Clock(), session = session(paste, clock)
        clock.time += .seconds(29)
        #expect(session.tick() != nil)
        #expect(session.secondsLeft == 1)
        #expect(clock.answers.isEmpty)
        clock.time += .seconds(1)
        // Even a press at that very moment comes too late.
        #expect(!session.canSayYes)
        session.sayYes(.realClick)
        #expect(clock.answers == [.expired])
        session.sayYes(.realClick)
        session.sayNo()
        session.withdraw()
        #expect(clock.answers == [.expired])
    }

    @Test func aCallerCanShortenTheTimeButNotExtendIt() {
        let clock = Clock()
        #expect(session(paste, clock, deadline: clock.time + .seconds(500)).secondsLeft == 30)
        #expect(session(paste, clock, deadline: clock.time + .seconds(4)).secondsLeft == 4)
        let late = session(paste, clock, deadline: clock.time - .seconds(1))
        late.sayYes(.realClick)
        #expect(clock.answers == [.expired])
    }

    @Test func onlyCardsThatAllowNothingWaitFiveMinutes() throws {
        for (name, card) in try Sample.all() {
            let waits = name == "password" || name == "check-first"
            #expect(card.limit == (waits ? .seconds(300) : .seconds(30)), "\(name)")
            #expect((card.yesAnswer == .allowed) == !waits, "\(name)")
            let clock = Clock(), session = session(card, clock, deadline: clock.time + .seconds(9000))
            clock.time += card.limit - .seconds(1)
            #expect(session.tick() != nil, "\(name)")
            clock.time += .seconds(1)
            #expect(session.tick() == nil, "\(name)")
            // Silence never counts as signed in or checked either.
            #expect(clock.answers == [.expired], "\(name)")
        }
        #expect([300, 61, 60, 23.2, 0, -5].map(ApprovalCard.timeLeft) == ["5:00", "1:01", "60 s", "24 s", "0 s", "0 s"])
    }

    @Test func aRepeatOrACountGivesNoCardMoreTime() {
        var card = ApprovalCard(situation: .paste, app: "Notes", window: "A", mayHaveWorked: true)
        card.press = .init(index: 2, total: 5)
        #expect(card.limit == .seconds(30))
    }

    @Test func theRunningClockAnswersNoByItself() async throws {
        let clock = Clock()
        let session = ApprovalSession(paste, deadline: .now + .milliseconds(60)) { clock.answers.append($0) }
        session.start()
        let limit = ContinuousClock.now + .seconds(5)
        while clock.answers.isEmpty, .now < limit { try await Task.sleep(for: .milliseconds(10)) }
        #expect(clock.answers == [.expired])
    }

    @Test func yesWaitsForTheEndOfTheText() {
        let clock = Clock(), session = session(Sample.mail(Sample.long), clock)
        #expect(!session.canSayYes)
        session.sayYes(.realClick)
        session.read(length: 1200, seenTo: 200, visible: 200)
        session.sayYes(.realClick)
        #expect(clock.answers.isEmpty)
        session.read(length: 1200, seenTo: 1200, visible: 200)
        #expect(session.canSayYes)
        // Reading back up is fine. New text is not.
        session.read(length: 1200, seenTo: 200, visible: 200)
        #expect(session.canSayYes)
        session.read(length: 1500, seenTo: 1200, visible: 200)
        #expect(!session.canSayYes)
        session.read(length: 1500, seenTo: 1500, visible: 200)
        session.sayYes(.realClick)
        #expect(clock.answers == [.allowed])
    }

    @Test func measurementsThatMeanNothingKeepItClosed() {
        var gate = ApprovalReadGate()
        for (length, seen, visible) in [(0, 0, 0), (0, 50, 50), (100, 100, 0), (.nan, 100, 100), (100, .infinity, 100)]
            as [(CGFloat, CGFloat, CGFloat)] {
            gate.update(length: length, seenTo: seen, visible: visible)
            #expect(!gate.reachedEnd)
        }
    }

    @Test func noIsAlwaysAvailableAndStopTakesTheQuestionBack() {
        let clock = Clock()
        session(Sample.mail(Sample.long), clock).sayNo()
        session(Sample.mail(Sample.long), clock).withdraw()
        #expect(clock.answers == [.declined, .withdrawn])
    }

    @Test func signingInOrLookingAtAnAppNeverAllowsAStep() {
        let clock = Clock()
        session(.init(situation: .password, app: "Safari", window: "Sign in"), clock).sayYes()
        session(.init(situation: .checkFirst, app: "Mail"), clock).sayYes()
        #expect(clock.answers == [.signedIn, .checked])
    }

    @Test func onlyARealClickAllowsAStep() throws {
        for (name, card) in try Sample.all() {
            let clock = Clock(), session = session(card, clock)
            session.read(length: 100, seenTo: 100, visible: 100)
            // What VoiceOver, or any other app, does through Accessibility.
            session.sayYes(.other)
            #expect(clock.answers == (card.yesAnswer == .allowed ? [] : [card.yesAnswer]), "\(name)")
            session.sayYes(.realClick)
            #expect(clock.answers == [card.yesAnswer], "\(name)")
        }
        let own = HumanTakeoverConfig().injectedEventMagicTag
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            #expect(ApprovalClickSurface.isReal(type, process: 0, tag: 0))
            #expect(!ApprovalClickSurface.isReal(type, process: 42, tag: 0))
            #expect(!ApprovalClickSurface.isReal(type, process: 0, tag: own))
        }
        for type in [NSEvent.EventType.keyDown, .keyUp, .rightMouseUp, .mouseMoved] {
            #expect(!ApprovalClickSurface.isReal(type, process: 0, tag: 0))
        }
    }
}

@MainActor
struct ApprovalPanelTests {
    @Test func theWindowNeverTakesTheKeyboardAndIsNeverCaptured() {
        let panel = ApprovalPanel.makePanel(size: CGSize(width: 440, height: 300))
        defer { panel.close() }
        #expect(!panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.sharingType == .none)
        #expect(panel.defaultButtonCell == nil)
    }

    @Test func itSitsBesideTheControlWithoutCoveringIt() {
        let area = CGRect(x: 0, y: 0, width: 1440, height: 860), size = CGSize(width: 440, height: 500)
        for mark in [CGRect(x: 100, y: 400, width: 80, height: 30), CGRect(x: 1340, y: 400, width: 80, height: 30),
                     CGRect(x: 10, y: 5, width: 40, height: 20), CGRect(x: 1400, y: 840, width: 40, height: 20)] {
            let frame = CGRect(origin: ApprovalPanel.origin(for: size, beside: mark, in: area), size: size)
            #expect(area.contains(frame))
            #expect(!frame.intersects(mark))
        }
        let middle = CGPoint(x: 500, y: 180)
        #expect(ApprovalPanel.origin(for: size, beside: nil, in: area) == middle)
        #expect(ApprovalPanel.origin(for: size, beside: CGRect(x: 5000, y: 0, width: 9, height: 9), in: area) == middle)
        #expect(ApprovalPanel.flipped(CGRect(x: 10, y: 20, width: 30, height: 40), mainHeight: 900)
            == CGRect(x: 10, y: 840, width: 30, height: 40))
    }
}

@MainActor
@Suite(.serialized)
struct ApprovalRenderTests {
    /// A card in a window that is never shown, with its scroll view.
    private func hosted(_ card: ApprovalCard, _ body: (ApprovalSession, NSHostingView<ApprovalCardView>) throws -> Void) throws {
        let session = ApprovalSession(card) { _ in }
        session.becameVisible()
        let host = NSHostingView(rootView: ApprovalCardView(session: session))
        let size = host.fittingSize
        host.sizingOptions = []
        let window = ApprovalPanel.makePanel(size: size)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        settle(host)
        try body(session, host)
    }

    private func settle(_ view: NSView) {
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        view.layoutSubtreeIfNeeded()
    }

    /// The height the card asks for in the state it is in now.
    private func height(_ session: ApprovalSession) -> CGFloat {
        NSHostingView(rootView: ApprovalCardView(session: session)).fittingSize.height
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    @Test func noCardGrowsPastItsLimitAndShortOnesNeedNoScrolling() throws {
        for (name, card) in try Sample.all() {
            try hosted(card) { session, host in
                #expect(host.bounds.width == ApprovalCardView.width(card), "\(name)")
                #expect(host.bounds.height <= ApprovalCardView.maxHeight + 1, "\(name): \(host.bounds.height)")
                // The window is sized once, so the card may not change its height later.
                #expect(height(session) == host.bounds.height, "\(name)")
                let isLong = name.hasPrefix("long") || name == "steps"
                if !isLong { #expect(session.canSayYes, "\(name)") }
                if name.hasPrefix("long") { #expect(session.mustScroll, "\(name)") }
            }
        }
    }

    @Test func scrollingToTheEndTurnsYesOn() throws {
        for card in [Sample.mail(Sample.long),
                     .init(situation: .unclear, app: "Safari", window: "News", address: .known(Sample.address))] {
            try hosted(card) { session, host in
                let scroll = try #require(scrollView(in: host))
                let end = try #require(scroll.documentView).frame.height - scroll.contentView.bounds.height
                #expect(end > 50)
                for (y, open) in [(end / 2, false), (end, true)] {
                    scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    settle(host)
                    #expect(session.canSayYes == open)
                    #expect(height(session) == host.bounds.height)
                }
            }
        }
    }

    private func surface(in view: NSView) -> ApprovalClickSurface.Surface? {
        (view as? ApprovalClickSurface.Surface) ?? view.subviews.lazy.compactMap { surface(in: $0) }.first
    }

    private func event(_ type: NSEvent.EventType, _ view: NSView, outside: Bool = false) throws -> NSEvent {
        let window = try #require(view.window)
        let point = view.convert(CGPoint(x: outside ? -50 : view.bounds.midX, y: view.bounds.midY), to: nil)
        return try #require(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    @Test func pressAndReleaseOnTheButtonIsNeeded() throws {
        let window = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 300, height: 100),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let button = ApprovalClickSurface.Surface(isReal: { _ in true })
        button.frame = CGRect(x: 100, y: 30, width: 100, height: 34)
        try #require(window.contentView).addSubview(button)
        var clicks = 0
        button.click = { clicks += 1 }
        func use(down: Bool?, up: Bool) throws {
            if let down { button.mouseDown(with: try event(.leftMouseDown, button, outside: !down)) }
            button.mouseUp(with: try event(.leftMouseUp, button, outside: !up))
        }
        try use(down: true, up: true)
        #expect(clicks == 0, "off")
        button.isEnabled = true
        try use(down: nil, up: true)
        try use(down: true, up: false)
        try use(down: false, up: true)
        #expect(clicks == 0)
        try use(down: true, up: true)
        #expect(clicks == 1)
        // One press never counts twice.
        try use(down: nil, up: true)
        #expect(clicks == 1)
    }

    @Test func aClickMadeByAProgramAllowsNothing() throws {
        try hosted(.init(situation: .paste, app: "Notes", window: "Shopping")) { session, host in
            let button = try #require(surface(in: host))
            #expect(button.isEnabled)
            #expect(button.bounds.width > 60)
            #expect(button.acceptsFirstMouse(for: nil))
            #expect(!button.mouseDownCanMoveWindow)
            // These carry this process's own number, like any posted event.
            button.mouseDown(with: try event(.leftMouseDown, button))
            button.mouseUp(with: try event(.leftMouseUp, button))
            #expect(session.answer == nil)
            button.click?()
            #expect(session.answer == .allowed)
        }
        try hosted(Sample.mail(Sample.long)) { _, host in
            let button = try #require(surface(in: host))
            #expect(!button.isEnabled)
        }
    }

    @Test func returnDoesNothingInTheCard() throws {
        try hosted(.init(situation: .paste, app: "Notes", window: "Shopping")) { session, host in
            let window = try #require(host.window)
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = try #require(NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                    isARepeat: false, keyCode: 36))
                if type == .keyDown { #expect(!host.performKeyEquivalent(with: event)) }
                window.sendEvent(event)
            }
            settle(host)
            #expect(session.answer == nil)
        }
    }

    @Test func visualReviewShowsTheScrollAndReadyStates() throws {
        for (state, text) in [("scroll", Sample.long), ("ready", "Click “Next”")] {
            for look in RenderSupport.Look.both {
                let view = VStack { GestureDecision(text: text) { _ in Issue.record("Unexpected click") } }
                    .frame(width: 500).padding().background(.canopyCanvas)
                let image = try RenderSupport.image(of: view, look: look, settle: 0.15)
                try RenderSupport.save(image, "gesture-\(state)-\(look.name)")
                #expect(RenderSupport.colourCount(image) > 12)
            }
        }
    }

    @Test func picturesOfEveryCard() throws {
        for (name, card) in try Sample.all() {
            let now = ContinuousClock.now
            for look in RenderSupport.Look.both {
                let session = ApprovalSession(card, deadline: now + (card.limit * 4) / 5, now: { now }) { _ in }
                session.becameVisible()
                let view = ApprovalCardView(session: session).padding(20).background(.canopyCanvas)
                let image = try RenderSupport.image(of: view, look: look, settle: 0.15)
                try RenderSupport.save(image, "approval-\(name)-\(look.name)")
                #expect(RenderSupport.colourCount(image) > 12, "\(name)")
            }
        }
    }
}
