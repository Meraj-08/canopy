import Foundation
import Testing
import CoreGraphics
@testable import CanopyDesktop

struct CommandsTests {
    @Test func split() throws {
        #expect(try Commands.parse("Open Text Edit on the left and Safari right.") == [.open(.textEdit,.left), .open(.safari,.right)])
        #expect(try Commands.parse("move that one to the right",previous:.safari) == [.open(.safari,.right)])
    }

    @Test func hindi() throws {
        #expect(try Commands.parse("कैलकुलेटर खोलो।") == [.open(.calculator,nil)])
        #expect(try Commands.parse("सफारी खोलो और इसे बाएं रखो") == [.open(.safari,nil),.open(.safari,.left)])
        #expect(try Commands.parse("Chrome kholo") == [.open(.chrome,nil)])
        #expect(try Commands.parse("पोस्टर बनाओ") == [.poster])
        #expect(try Commands.parse("Play rock, paper, scissors") == [.game])
    }

    @Test(arguments: ["move it left", "open calculator then delete", "open notes and", "run terminal", ""])
    func reject(_ text: String) { #expect(throws: CommandError.self) { try Commands.parse(text) } }

    @Test func geometry() {
        let screen = CGRect(x:-500,y:20,width:1501,height:900)
        let l = Placement.left.frame(in:screen), r = Placement.right.frame(in:screen)
        #expect(l.maxX == r.minX)
        #expect(l.union(r) == screen)
        #expect(Placement.center.frame(in:screen).midX == screen.midX)
    }
}

extension CommandsTests {
    @Test func systemBundleIdentifiers() throws {
        for app in MacApp.allCases where ![.chrome,.safari,.finder].contains(app) {
            let url = URL(fileURLWithPath: "/System/Applications/" + app.rawValue + ".app")
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            #expect(Bundle(url: url)?.bundleIdentifier == app.bundle)
        }
    }
}
