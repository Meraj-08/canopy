import ApplicationServices
import Foundation
import Testing
@testable import CanopyDesktop

struct WindowTraversalTests {
    @Test func pagingBoundsLargeContainersWithoutRejectingEarlyChildren() throws {
        #expect(try WindowReader.childRange(count: 10000, offset: 0, remaining: 160) == 0..<16)
        #expect(try WindowReader.childRange(count: 10000, offset: 16, remaining: 3) == 16..<19)
        #expect(try WindowReader.childRange(count: 19, offset: 19, remaining: 0) == nil)
        #expect(throws: WindowReader.Failure.exhausted) {
            try WindowReader.childRange(count: 20, offset: 19, remaining: 0)
        }
        #expect(throws: WindowReader.Failure.changed) {
            try WindowReader.childRange(count: 10, offset: 16, remaining: 30)
        }
    }

    @Test func nestedScrollViewportsClipVisibleText() {
        let content = CGRect(x: -100, y: 10, width: 400, height: 500)
        let outer = CGRect(x: 10, y: 20, width: 100, height: 100)
        let inner = CGRect(x: 20, y: 10, width: 100, height: 50)
        #expect(WindowInspection.visiblePortion(of: content, within: [outer, inner]) ==
                CGRect(x: 20, y: 20, width: 90, height: 40))
        #expect(WindowInspection.visiblePortion(of: content, within: [outer, inner.offsetBy(dx: 100, dy: 0)]) == nil)
    }

    @Test func protectedContainersAreExcludedFromDocumentTraversal() {
        #expect(WindowReader.policy(app: .textEdit, role: kAXTabGroupRole, subrole: nil,
                                    inScrollArea: false, protected: false) == .descend)
        for label in ["AXPrivate", "AXSecureTextField", "password", "Incognito"] {
            #expect(WindowReader.sensitive(label))
            #expect(WindowReader.policy(app: .preview, role: kAXGroupRole, subrole: label,
                                        inScrollArea: true, protected: false) == .skip)
        }
    }
}
