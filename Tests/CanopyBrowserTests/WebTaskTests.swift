import Foundation
import Testing
@testable import CanopyBrowser

struct WebTaskTests {
    @Test func evidenceRequiresOriginalRequest() throws {
        for job in [WebJob.trains, .weather("Delhi"), .route("MG Road"), .video("A+B & C")] {
            let url = try #require(job.target.destination(job.query()))
            #expect(job.accepts(url))
            #expect(!job.accepts(URL(string: "https://example.org/")!))
        }
        let weather = WebJob.weather("Delhi")
        #expect(!weather.accepts(URL(string: "https://www.google.com/search?q=Delhi%20weather%20now&q=Paris")!))
        #expect(throws: WebTaskError.invalidRequest) { try WebJob.video(" ").query() }
    }

    @Test @MainActor func cancelledTaskCannotReadAnotherPage() {
        let task = WebTask()
        task.cancel()
        do { _ = try task.poll(); Issue.record("Unexpected evidence") }
        catch { #expect(error as? WebTaskError == .cancelled) }
    }
}
