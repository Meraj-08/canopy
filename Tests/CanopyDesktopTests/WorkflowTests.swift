import Testing
@testable import CanopyDesktop

struct WorkflowTests {
    @Test func equivalentHindiAndEnglishHandoff() throws {
        for phrase in ["बेंगलुरु से मैसूर की ट्रेन खोजो फिर टेक्स्ट एडिट में सेव करो",
                       "Find trains from Bengaluru to Mysore then save result to TextEdit"] {
            #expect(try Commands.parse(phrase) == [.trains, .saveResult])
        }
        #expect(throws: CommandError.self) { try Commands.parse("Open Safari then save result to TextEdit") }
        #expect(throws: CommandError.self) { try Commands.parse("Save result to TextEdit") }
    }

    @Test func keepTaskDataOpaque() throws {
        let text = "Wind & Rain, then open Safari! और कैलकुलेटर खोलो"
        #expect(try Commands.parse("Draft in TextEdit: " + text) == [.draft(text)])
        #expect(try Commands.parse("Search Finder for " + text) == [.native(.finder, .search(text), "")])
        #expect(try Commands.parse("Search YouTube for " + text) == [.video(text)])
        #expect(try Commands.parse("Weather in New Delhi") == [.weather("New Delhi")])
        #expect(try Commands.parse("Bengaluru airport route from MG Road") == [.route("MG Road")])
    }

    @Test func narrowNativeActions() throws {
        #expect(try Commands.parse("Press Back in Safari") == [.native(.safari, .press, "Back")])
        #expect(try Commands.parse("Scroll up in Preview") == [.native(.preview, .scrollUp, "")])
        for phrase in ["Press Send in Notes", "Search Finder for Test\nReturn", "Draft in TextEdit:"] {
            #expect(throws: CommandError.self) { try Commands.parse(phrase) }
        }
    }
}
