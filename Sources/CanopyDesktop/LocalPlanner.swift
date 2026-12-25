import Foundation

public enum LocalProvider: String, CaseIterable, Sendable {
    case ollama = "Ollama"
    case studio = "LM Studio"

    var endpoint: URL {
        let port = self == .ollama ? 11434 : 1234
        return URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

public enum LocalPlanner {
    enum Failure: LocalizedError {
        case invalid, unavailable, rejected
        var errorDescription: String? {
            switch self {
            case .invalid: "Enter the name of a locally installed model and a short request."
            case .unavailable: "Cannot reach the selected local model. Check its server and model name."
            case .rejected: "No supported plan returned. Refine the request or use the built-in commands."
            }
        }
    }

    private static func validText(_ text: String) -> Bool {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
        let forbidden = CharacterSet.controlCharacters.union(.newlines).subtracting(CharacterSet(charactersIn: "\n"))
        return !lines.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            lines.rangeOfCharacter(from: forbidden) == nil && !lines.contains(RoutineTemplate.token)
    }

    static func request(_ input: String, model: String, provider: LocalProvider) throws -> URLRequest {
        guard (1...128).contains(model.utf8.count), !model.contains(where: { $0.isWhitespace }),
              !model.localizedCaseInsensitiveContains("cloud"),
              model.rangeOfCharacter(from: .controlCharacters) == nil,
              validText(input),
              (1...4096).contains(input.utf8.count) else { throw Failure.invalid }
        let instructions = """
        Translate English or Hindi requests into at most five reviewed Mac steps. Return only commands, one per line.
        Use the command vocabulary below. Preserve Hindi and English data exactly. No numbering, Markdown or templates.
        Open APP, Minimize APP, Move APP POSITION, Inspect APP, Open web workspace, Create a poster, Play rock paper scissors.
        Weather in CITY, Bengaluru airport route from ORIGIN, Search YouTube for QUERY, Find trains from Bengaluru to Mysore.
        Search APP for QUERY, Scroll down in APP, Scroll up in APP, Press Back in APP, Press Forward in APP.
        Draft in TextEdit: TEXT or Create PDF: TEXT. Keep each literal on a single line. Never split literal data into commands.
        Use Read APP for visible content in TextEdit, Preview, Finder, Mail, Safari, Chrome, Notes, Calendar, Numbers or Excel. Read Preview is one example. Inspect APP checks the foreground window geometry.
        Only when requested, put Save result to TextEdit or Save result as PDF immediately after a web lookup or document read.
        Save result as PDF can also follow a TextEdit draft or Save result to TextEdit. Each save counts as a step.
        APP must be one of: \(MacApp.allCases.map(\.rawValue).joined(separator: ", ")).
        POSITION must be one of: \(Placement.allCases.map(\.rawValue).joined(separator: ", ")).
        If any requested action is unsupported, ambiguous or needs screen information, return UNSUPPORTED. Never invent additional actions.
        """
        var req = URLRequest(url: provider.endpoint, timeoutInterval: 40)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "temperature": 0, "max_tokens": 512, "stream": false,
            "messages": [["role":"system","content":instructions], ["role":"user","content":input]]
        ])
        return req
    }

    static func validated(_ data: Data) throws -> String {
        struct Reply: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String }
                let message: Message
                let finish_reason: String?
            }
            let choices: [Choice]
        }
        guard data.count <= 32768, let reply = try? JSONDecoder().decode(Reply.self, from: data),
              let choice = reply.choices.first,
              choice.finish_reason == nil || choice.finish_reason == "stop",
              choice.message.content.utf8.count <= 512, validText(choice.message.content),
              (try? WorkflowPlan.parse(choice.message.content, previous: nil)) != nil else { throw Failure.rejected }
        return choice.message.content.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func propose(_ input: String, model: String, provider: LocalProvider) async throws -> String {
        let req = try request(input, model: model, provider: provider)
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: req)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.unavailable }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 32768 else { throw Failure.rejected }
                data.append(byte)
            }
            try Task.checkCancellation()
            return try validated(data)
        } catch let error as Failure { throw error }
        catch { throw Failure.unavailable }
    }
}
