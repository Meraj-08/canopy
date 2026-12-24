import Foundation

/// Finds chat models that really run on this Mac. Ollama and LM Studio can also list
/// models that run somewhere else, so a name in the list is not enough. It asks only
/// servers on this Mac, sends no task or screen content, and leaves out what it can't confirm.
struct LocalModelCheck: Sendable {
    typealias Fetch = @Sendable (URLRequest) async throws -> Data
    var fetch: Fetch = LocalModelCheck.loopback

    /// Connection ID to model IDs, as the connection helper expects them.
    func confirmed() async -> [String: [String]] {
        async let ollama = ollamaModels()
        async let studio = studioModels()
        async let vllm = vllmModels()
        return await ["ollama-local": ollama, "lmstudio-local": studio, "vllm-local": vllm].filter { !$0.value.isEmpty }
    }

    private struct Tags: Decodable {
        struct Model: Decodable { let name: String; let size: Int64?; let remote_host: String?; let remote_model: String? }
        let models: [Model]
    }
    private struct Details: Decodable { let capabilities: [String]?; let remote_host: String?; let remote_model: String? }

    private func ollamaModels() async -> [String] {
        let base = "http://127.0.0.1:11434/api/"
        guard let tags: Tags = await read(URLRequest(url: URL(string: base + "tags")!)) else { return [] }
        var found: [String] = []
        for model in tags.models.prefix(40) where Self.stays(model.remote_host, model.remote_model)
            && (model.size ?? 0) > 1_000_000 && !model.name.lowercased().contains("cloud") {
            var request = URLRequest(url: URL(string: base + "show")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONEncoder().encode(["model": model.name])
            guard let details: Details = await read(request), Self.stays(details.remote_host, details.remote_model),
                  details.capabilities?.contains("completion") == true else { continue }
            found.append(model.name)
        }
        return found
    }

    private static func stays(_ host: String?, _ model: String?) -> Bool { (host ?? "").isEmpty && (model ?? "").isEmpty }

    private struct Studio: Decodable {
        struct Model: Decodable { let id: String; let type: String?; let state: String? }
        let data: [Model]
    }

    /// Only models loaded in LM Studio, so a check never starts a large load by itself.
    private func studioModels() async -> [String] {
        guard let list: Studio = await read(URLRequest(url: URL(string: "http://127.0.0.1:1234/api/v0/models")!)) else { return [] }
        return list.data.filter { ["llm", "vlm"].contains($0.type) && $0.state == "loaded" && !$0.id.lowercased().contains("cloud") }.map(\.id)
    }

    private struct Served: Decodable {
        struct Model: Decodable { let id: String; let owned_by: String? }
        let data: [Model]
    }

    private func vllmModels() async -> [String] {
        guard let list: Served = await read(URLRequest(url: URL(string: "http://127.0.0.1:8000/v1/models")!)) else { return [] }
        return list.data.filter { $0.owned_by == "vllm" && !$0.id.lowercased().contains("cloud") }.map(\.id)
    }

    private func read<Value: Decodable>(_ request: URLRequest) async -> Value? {
        guard let data = try? await fetch(request), data.count <= 512_000 else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    @Sendable static func loopback(_ request: URLRequest) async throws -> Data {
        guard request.url?.host == "127.0.0.1" else { throw URLError(.badURL) }
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 2
        settings.timeoutIntervalForResource = 4
        settings.connectionProxyDictionary = [:]
        let session = URLSession(configuration: settings, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }
}
