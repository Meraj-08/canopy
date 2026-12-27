import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Multilingual command intent parser")
struct CommandIntentParserTests {

    // MARK: - Same Intent Across English, Hindi, and Hinglish

    @Test(arguments: [
        // Stop
        ("Stop", "रुको", "ruko", CommandIntent.stop),
        ("Stop it.", "बंद करो।", "band karo", .stop),
        ("Canopy, stop", "कैनोपी, रुको।", "Canopy, band kar do", .stop),
        // Pause
        ("Pause", "पॉज़ करो", "pause karo", .pause),
        ("Hold on", "एक मिनट", "ek minute", .pause),
        ("Wait a moment", "थोड़ा रुको", "thoda ruko", .pause),
        // Resume
        ("Resume", "जारी रखो", "resume karo", .resume),
        ("Keep going", "आगे बढ़ो", "aage badho", .resume),
        // Continue here
        ("Do the same here", "यहाँ भी वही करो", "yahan bhi wahi karo", .continueHere),
        ("Do the same in this window.", "इस विंडो में भी वही करो।", "is window mein bhi wahi karo", .continueHere),
        ("Continue here", "यहीं जारी रखो", "yahin jari rakho", .continueHere),
        // Stroke nudge & resize
        ("a little up", "थोड़ा ऊपर", "thoda upar", .stroke(.shift(.up, .small))),
        ("move it a little up", "इसको थोड़ा ऊपर करो", "isko thoda upar karo", .stroke(.shift(.up, .small))),
        ("a bit left", "थोड़ा बाएँ", "thoda baayen", .stroke(.shift(.left, .small))),
        ("move it down a lot", "इसे बहुत नीचे करो", "ise bahut neeche karo", .stroke(.shift(.down, .large))),
        ("make it smaller", "छोटा करो", "chhota karo", .stroke(.scale(grow: false, .normal))),
        ("a little bigger", "थोड़ा बड़ा करो", "thoda bada karo", .stroke(.scale(grow: true, .small))),
        ("stop there", "यहीं रोको", "yahin roko", .stroke(.stopHere)),
        ("skip the rest", "बाकी छोड़ दो", "baaki chhod do", .stroke(.skipRest)),
    ])
    func sameIntentAcrossEnglishHindiAndHinglish(
        english: String, hindi: String, hinglish: String, expected: CommandIntent
    ) {
        #expect(CommandIntentParser.parse(english) == expected)
        #expect(CommandIntentParser.parse(hindi) == expected)
        #expect(CommandIntentParser.parse(hinglish) == expected)
    }

    @Test(arguments: [
        ("use the other document", "use the other document"),
        ("दूसरा डॉक्यूमेंट यूज़ करो", "दूसरा डॉक्यूमेंट यूज़ करो"),
        ("dusra document use karo", "dusra document use karo"),
        ("wait use the other document", "use the other document"),
        ("रुको दूसरा डॉक्यूमेंट यूज़ करो", "दूसरा डॉक्यूमेंट यूज़ करो"),
        ("ruko dusra document use karo", "dusra document use karo"),
        ("Actually, use Friday", "Actually, use Friday"),
        ("Actually, type \"Friday\" instead", "Actually, type \"Friday\" instead"),
        ("Actually, type \"A  B\"", "Actually, type \"A  B\""),
        ("Actually, type \"It’s ५\"", "Actually, type \"It’s ५\""),
        ("No, type \"Friday\"", "type \"Friday\""),
        ("Redirect: type \"Friday\"", "type \"Friday\""),
        ("Wait, type \"stop\"", "type \"stop\""),
        ("Wait, -5 instead", "-5 instead"),
        ("Wait, .gitignore instead", ".gitignore instead"),
        ("Wait — -5 instead", "-5 instead"),
        ("Wait, \"Friday\" type karo", "\"Friday\" type karo"),
        ("रुको, \"शुक्रवार\" लिखो", "\"शुक्रवार\" लिखो"),
        ("दरअसल, \"शुक्रवार\" लिखो", "दरअसल, \"शुक्रवार\" लिखो"),
        ("दरअसल, शुक्रवार वाला कर दो", "दरअसल, शुक्रवार वाला कर दो"),
        ("Darasal, Friday wala kar do", "Darasal, Friday wala kar do"),
    ])
    func correctionsMatchAcrossAllThreeForms(input: String, expectedPayload: String) {
        let parsed = CommandIntentParser.parse(input)
        guard case .correction(let payload) = parsed else {
            Issue.record("Expected .correction for \(input), got \(parsed)")
            return
        }
        #expect(payload.unicodeScalars.elementsEqual(expectedPayload.unicodeScalars),
                "Payload scalars were modified for: \(input)")
    }

    @Test func implicitReplacementsDoNotBlockIdleSubmissionsWhileExplicitCorrectionsDo() {
        // Implicit replacements parse as .correction (for active/paused tasks) but are not
        // treated as explicit mid-task corrections when idle.
        for standalone in ["Open another tab", "Select the next row", "use the other document",
                           "दूसरा डॉक्यूमेंट यूज़ करो", "dusra document use karo"] {
            #expect(CommandIntentParser.parse(standalone) == .correction(standalone.precomposedStringWithCanonicalMapping))
            #expect(!CommandIntentParser.isMidTaskCorrection(standalone))
        }
        // Explicit mid-task correction leads (including those with quoted literal payloads) remain mid-task corrections,
        // while wait/ruko/no, leads stay out of isMidTaskCorrection so idle TaskFollowUp flows still work.
        for explicit in ["Actually, type \"Friday\" instead", "दरअसल, \"शुक्रवार\" लिखो"] {
            #expect(CommandIntentParser.isMidTaskCorrection(explicit))
        }
        for activeOnly in ["Wait, keep the latest five.", "Wait, type \"stop\"", "wait use the other document"] {
            #expect(!CommandIntentParser.isMidTaskCorrection(activeOnly))
        }
    }

    // MARK: - Negatives: Quoted Text, Negation, Mixed App Names, Ambient Speech

    @Test(arguments: [
        // Quoted & reported/meta speech
        "\"stop\"",
        "\"रुको\"",
        "'chhota karo'",
        "“थोड़ा ऊपर”",
        "\"यहाँ भी वही करो\"",
        "\"use the other document\"",
        "Type stop here",
        "Type Wait, keep the latest five",
        "he said stop",
        "she said \"a bit left\"",
        "\"रुको\" लिखो",
        "likho \"chhota karo\"",
        "usne kaha ruko",
        // Negation
        "मत रुको",
        "mat ruko",
        "don't stop",
        "do not stop",
        "रुकना मत",
        "rukna mat",
        "बंद मत करो",
        "band mat karo",
        "थोड़ा ऊपर मत करो",
        "chhota mat karo",
        "don't make it smaller",
        "don't move it left",
        "यहाँ मत करो",
        "यहाँ भी वही मत करो",
        "yahan mat karo",
        "don't do the same here",
        // Mixed app names / non-drawing objects
        "Safari थोड़ा ऊपर करो",
        "Safari ko thoda upar karo",
        "Finder विंडो छोटी करो",
        "move Safari left",
        "move the window left",
        "window chhota karo",
        "open the left panel",
        "make Notes bigger",
        "Safari में यहाँ भी वही करो",
        "do the same in Safari",
        // Ambiguous / bare / ambient
        "",
        "   ",
        "Canopy,",
        "left",
        "ऊपर",
        "upar",
        "छोटा",
        "chhota",
        "Wait for the download",
        "I'll resume after lunch",
        "Darasal aaj mausam accha hai",
        "I like apples and oranges",
        "Open Safari",
    ])
    func negativesReturnUnclear(_ input: String) {
        #expect(CommandIntentParser.parse(input) == .unclear)
        #expect(!CommandIntentParser.isBareStop(input))
    }

    // MARK: - Missing Punctuation, Unicode NFC, Devanagari Digits, Danda, Length Limits

    @Test func missingPunctuationAndUnicodeNormalization() {
        // Missing comma
        #expect(CommandIntentParser.parse("wait use the other document") == .correction("use the other document"))
        #expect(CommandIntentParser.parse("Canopy wait actually keep the latest five") == .correction("keep the latest five"))
        #expect(CommandIntentParser.parse("ruko dusra document use karo") == .correction("dusra document use karo"))
        #expect(CommandIntentParser.parse("रुको दूसरा डॉक्यूमेंट यूज़ करो") == .correction("दूसरा डॉक्यूमेंट यूज़ करो".precomposedStringWithCanonicalMapping))

        // NFD vs NFC equivalence (Devanagari nukta ड़)
        let nfd = "थोड़ा ऊपर करो।".decomposedStringWithCanonicalMapping
        let nfc = "थोड़ा ऊपर करो।".precomposedStringWithCanonicalMapping
        #expect(CommandIntentParser.parse(nfd) == .stroke(.shift(.up, .small)))
        #expect(CommandIntentParser.parse(nfc) == .stroke(.shift(.up, .small)))

        // Devanagari digits normalized for matching, but preserved verbatim in correction payloads
        #expect(CommandIntentParser.normalizeText("रुको, नवीनतम ५ रखो।") == "रुको, नवीनतम 5 रखो।".precomposedStringWithCanonicalMapping)
        if case .correction(let payload) = CommandIntentParser.parse("रुको, नवीनतम ५ रखो।") {
            #expect(payload.unicodeScalars.elementsEqual("नवीनतम ५ रखो।".unicodeScalars))
        } else {
            Issue.record("Expected .correction for Devanagari digit revision")
        }

        // Danda and double danda
        #expect(CommandIntentParser.parse("रुको।") == .stop)
        #expect(CommandIntentParser.parse("रुको॥") == .stop)
        #expect(CommandIntentParser.parse("यहाँ भी वही करो।") == .continueHere)
        #expect(CommandIntentParser.parse("छोटा करो॥") == .stroke(.scale(grow: false, .normal)))

        // Bidi override, control chars, and length limits
        #expect(CommandIntentParser.parse("stop\u{202e}") == .unclear)
        #expect(CommandIntentParser.parse("थोड़ा ऊपर\u{202e}") == .unclear)
        #expect(CommandIntentParser.parse("stop\nopen mail") == .unclear)
        #expect(CommandIntentParser.parse(String(repeating: "a bit left ", count: 30)) == .unclear)
    }

    // MARK: - Ordered Compound Clauses (and / aur / और)

    @Test func compoundClausesPreserveOrderAcrossLanguages() {
        #expect(
            CommandIntentParser.parse("इसको थोड़ा ऊपर करो और heading bold कर दो")
                == .compound([.stroke(.shift(.up, .small)), .correction("heading bold कर दो")])
        )
        #expect(
            CommandIntentParser.parse("Isko thoda upar karo aur heading bold kar do")
                == .compound([.stroke(.shift(.up, .small)), .correction("heading bold kar do")])
        )
        #expect(
            CommandIntentParser.parse("Move it a little up and make the heading bold")
                == .compound([.stroke(.shift(.up, .small)), .correction("make the heading bold")])
        )

        // Clause order is preserved
        #expect(
            CommandIntentParser.parse("थोड़ा ऊपर करो और छोटा करो")
                == .compound([.stroke(.shift(.up, .small)), .stroke(.scale(grow: false, .normal))])
        )
        #expect(
            CommandIntentParser.parse("छोटा करो और थोड़ा ऊपर करो")
                == .compound([.stroke(.scale(grow: false, .normal)), .stroke(.shift(.up, .small))])
        )

        // Atomic phrases containing "and" are not split
        #expect(CommandIntentParser.parse("finish this stroke and stop") == .stroke(.skipRest))

        // Continuity + extra action becomes compound so ContinuityScope.requested refuses it
        #expect(
            CommandIntentParser.parse("do the same here and click confirm")
                == .compound([.continueHere, .correction("click confirm")])
        )
    }
}
