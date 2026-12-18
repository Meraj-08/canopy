import Testing
@testable import CanopyDesktop

struct WrittenGuideTests {
    @Test func captionsIdentifyTheReviewedAppInBothLanguages() {
        #expect(WrittenGuide.caption(app: "TextEdit", hindi: true) == "कैनोपी TextEdit की विंडो दिखा रहा है।")
        #expect(WrittenGuide.caption(app: "Preview", hindi: false) == "Canopy is pointing to the Preview window.")
    }
}
