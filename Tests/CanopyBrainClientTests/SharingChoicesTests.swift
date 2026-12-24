import Foundation
import Testing
@testable import CanopyBrainClient

struct SharingChoicesTests {
    private func decode(_ json: String) throws -> SharingChoices {
        try JSONDecoder().decode(SharingChoices.self, from: Data(json.utf8))
    }

    @Test func missingDamagedOrUnknownValuesAreOffAndNeverThrow() throws {
        for json in ["{}", "[]", "true", "3", "\"openai\"", #"{"openai":true}"#, #"{"openai":["text"]}"#,
                     #"{"openai":null}"#, #"{"openai":{"text":1,"pictures":"true","notes":null}}"#,
                     #"{"OpenAI":{"text":true}}"#, #"{"other":{"text":true}}"#] {
            #expect(try decode(json) == SharingChoices(), "\(json)")
        }
        // Damage in one place does not turn on, or lose, a neighbor.
        var expected = SharingChoices()
        expected.set(.text, .openai, true)
        #expect(try decode(#"{"openai":{"text":true,"pictures":7},"google":"x"}"#) == expected)
    }

    @Test func eachChoiceIsSeparateAndSurvivesARestart() throws {
        for company in SharingCompany.allCases {
            for kind in SharingKind.allCases {
                var choices = SharingChoices()
                choices.set(kind, company, true)
                let restored = try JSONDecoder().decode(SharingChoices.self, from: JSONEncoder().encode(choices))
                #expect(restored == choices)
                #expect(restored.wire == [company.rawValue: [kind.rawValue: true]])
                for other in SharingCompany.allCases {
                    for otherKind in SharingKind.allCases {
                        #expect(restored.allows(otherKind, other) == (other == company && otherKind == kind))
                    }
                }
                choices.set(kind, company, false)
                #expect(choices == SharingChoices())
            }
        }
    }

    @Test func routesMapToOneCompanyAndLocalModelsAreNotAffected() {
        var choices = SharingChoices()
        choices.set(.text, .openai, true)
        #expect(choices.allows(.text, providerSpec: "openai:any"))
        #expect(choices.allows(.text, providerSpec: "codex-acp:any"))
        #expect(choices.allows(.text, company: "OpenAI"))
        for route in ["openrouter:openai/model", "gemini:any", "claude-code:any", "grok-acp:any", "custom:any", "", "openai"] {
            #expect(!choices.allows(.text, providerSpec: route))
        }
        #expect(!choices.allows(.text, company: "openai") && !choices.allows(.pictures, company: "OpenAI"))
        for local in ["ollama:any", "lmstudio:any", "vllm:any"] {
            #expect(SharingChoices().allows(.pictures, providerSpec: local))
        }
    }
}
