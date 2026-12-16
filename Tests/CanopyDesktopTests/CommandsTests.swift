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

extension CommandsTests {
    @Test func quadrantsCoverNonPrimaryScreen() {
        let screen = CGRect(x: -1601, y: -115, width: 1601, height: 951)
        let frames = [Placement.topLeft,.topRight,.bottomLeft,.bottomRight].map { $0.frame(in: screen) }
        #expect(frames.reduce(CGRect.null) { $0.union($1) } == screen)
        #expect(frames.reduce(0) { $0 + $1.width * $1.height } == screen.width * screen.height)
        #expect(frames[0].maxY == frames[2].minY)
        #expect(frames[0].maxX == frames[1].minX)
    }

    @Test func transcriptCommands() throws {
        #expect(try Commands.parse("Minimize Chrome and open Freeform left and Photo Booth right") ==
            [.minimize(.chrome), .open(.freeform,.left), .open(.booth,.right)])
        #expect(try Commands.parse("Photoshop right and ChatGPT left") ==
            [.open(.photoshop,.right), .open(.chatGPT,.left)])
        #expect(try Commands.parse("move notes to the bottom right and minimize it") ==
            [.open(.notes,.bottomRight), .minimize(.notes)])
        #expect(try Commands.parse("सफारी को ऊपर बाएं रखो") == [.open(.safari,.topLeft)])
        #expect(try Commands.parse("open web workspace") == [.browser])
        #expect(throws: CommandError.self) { try Commands.parse("minimize everything") }
    }
}

extension CommandsTests {
    @Test func preventClampedHeightOnTextEdit() {
        let target = CGRect(x: 0, y: 33, width: 735, height: 856)
        let original = CGRect(x: 300, y: 72, width: 800, height: 700)
        #expect(WindowStep.plan(from: original, to: target) == [
            .resize(CGSize(width: 735, height: 700)), .move(target.origin), .resize(target.size)
        ])
        #expect(WindowStep.plan(from: target, to: target).isEmpty)
        let right = target.offsetBy(dx: 735, dy: 0)
        #expect(WindowStep.plan(from: target, to: right) == [.move(right.origin)])
    }
}
