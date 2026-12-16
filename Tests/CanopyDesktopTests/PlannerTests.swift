import Testing
import Foundation
@testable import CanopyDesktop

struct PlannerTests {
    @Test func requestBoundaries() throws {
        for provider in LocalProvider.allCases {
            let request = try LocalPlanner.request("split my windows", model: "example:8b", provider: provider)
            #expect(request.url?.host == "127.0.0.1")
            #expect(request.url?.port == (provider == .ollama ? 11434 : 1234))
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let body = try #require(request.httpBody)
            #expect(!String(decoding: body, as: UTF8.self).contains("image_url"))
        }
        #expect(throws: LocalPlanner.Failure.self) { try LocalPlanner.request("a",model:"name:cloud",provider:.ollama) }
    }

    @Test func strictReview() throws {
        func encoded(_ content: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["choices":[["message":["content":content]]]])
        }
        let plan = "move TextEdit top left and open Safari right"
        #expect(try LocalPlanner.validated(encoded(plan)) == plan)
        for bad in ["open notes then send a message", "UNSUPPORTED", "minimize it", "open terminal", ""] {
            #expect(throws: LocalPlanner.Failure.self) { try LocalPlanner.validated(encoded(bad)) }
        }
        #expect(throws: LocalPlanner.Failure.self) { try LocalPlanner.validated(Data(repeating: 0, count: 32769)) }
    }
}
