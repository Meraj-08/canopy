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

    static func request(_ input: String, model: String, provider: LocalProvider) throws -> URLRequest {
        guard (1...128).contains(model.utf8.count), !model.contains(where: { $0.isWhitespace }),
              !model.localizedCaseInsensitiveContains("cloud"),
              (1...4096).contains(input.utf8.count) else { throw Failure.invalid }
        let instructions = """
        Translate the user's request to at most five Mac commands. Respond in English with ONLY the commands separated by " and ".
        Valid commands: open APP, minimize APP, move APP POSITION, open web workspace, create a poster, play rock paper scissors.
        Alternatively use ONE standalone workflow: Weather in CITY, Bengaluru airport route from ORIGIN, Search YouTube for QUERY, Find trains from Bengaluru to Mysore. Only append " then save result to TextEdit" if explicitly asked to save.
        Other standalone workflows: Search APP for QUERY, Scroll down in APP, Scroll up in APP, Press Back in APP, Press Forward in APP, Draft in TextEdit: TEXT. Preserve literal text.
        APP must be one of: \(MacApp.allCases.map(\.rawValue).joined(separator: ", ")).
        POSITION must be one of: \(Placement.allCases.map(\.rawValue).joined(separator: ", ")).
        If any requested action is unsupported, ambiguous or needs screen information, return UNSUPPORTED. Never invent additional actions.
        """
        var req = URLRequest(url: provider.endpoint, timeoutInterval: 40)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "temperature": 0, "max_tokens": 160, "stream": false,
            "messages": [["role":"system","content":instructions], ["role":"user","content":input]]
        ])
        return req
    }

    static func validated(_ data: Data) throws -> String {
        struct Reply: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String }
                let message: Message
            }
            let choices: [Choice]
        }
        guard data.count <= 32768, let reply = try? JSONDecoder().decode(Reply.self, from: data),
              let text = reply.choices.first?.message.content.trimmingCharacters(in: .whitespacesAndNewlines),
              text.utf8.count <= 512, (try? Commands.parse(text)) != nil else { throw Failure.rejected }
        return text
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
