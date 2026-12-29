import Foundation

/// Only explicit catalog downloads may ask the local daemon to contact its registry.
struct OllamaLibrary: Sendable {
    static let catalog: [String: Int64] = [
        "qwen3:4b": 2_500_000_000, "llama3.2:3b": 2_000_000_000,
        "qwen3:8b": 5_200_000_000, "gemma3:4b": 3_400_000_000
    ]

    enum Failure: LocalizedError, Equatable {
        case protectedModel, disk, interrupted, unavailable
        var errorDescription: String? {
            switch self {
            case .protectedModel: "This model is in use or the library changed. Refresh and try again."
            case .disk: "Free up disk space before downloading this model."
            case .interrupted: "Download interrupted. Retry the download in Ollama or here."
            case .unavailable: "Couldn’t reach the local Ollama library. Start Ollama and refresh."
            }
        }
    }

    struct Listing: Decodable {
        struct Item: Decodable {
            let name: String
            let size: Int64?
        }
        let models: [Item]
    }

    struct Event: Decodable {
        let status: String?
        let total: Int64?
        let completed: Int64?
        let error: String?

        func progress() throws -> Double? {
            if let error {
                if error.localizedCaseInsensitiveContains("no space") { throw Failure.disk }
                throw Failure.interrupted
            }
            guard status != nil else { throw Failure.interrupted }
            guard let total, total > 0, let completed else { return nil }
            guard (0...total).contains(completed) else { throw Failure.interrupted }
            return Double(completed) / Double(total)
        }
    }

    typealias Progress = @Sendable (Double?) -> Void
    var fetch: LocalModelCheck.Fetch = LocalModelCheck.loopback
    var stream: @Sendable (URLRequest, @escaping Progress) async throws -> Void = Self.transfer
    var available: @Sendable () throws -> Int64 = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return try home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage ?? 0
    }

    private func request(_ path: String, model: String? = nil) throws -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:11434/api/" + path)!)
        if let model {
            request.httpMethod = path == "delete" ? "DELETE" : "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["model": model])
        }
        return request
    }

    func inventory(_ path: String = "tags") async throws -> [String: Int64] {
        let data = try await fetch(request(path))
        guard data.count <= 512_000 else { throw Failure.unavailable }
        let list = try JSONDecoder().decode(Listing.self, from: data)
        return list.models.reduce(into: [:]) { $0[$1.name] = $1.size ?? 0 }
    }

    func pull(_ name: String, allowed: @MainActor @Sendable () -> Bool,
              progress: @escaping Progress) async throws {
        guard let size = Self.catalog[name], await allowed() else { throw Failure.protectedModel }
        guard try available() >= size + 512_000_000 else { throw Failure.disk }
        guard try await inventory()[name] == nil, await allowed() else { throw Failure.protectedModel }
        try Task.checkCancellation()
        try await stream(request("pull", model: name), progress)
        try Task.checkCancellation()
        guard try await inventory()[name] != nil else { throw Failure.interrupted }
    }

    func unload(_ name: String, allowed: @MainActor @Sendable () -> Bool) async throws {
        guard await allowed(), await LocalModelCheck(fetch: fetch).ollamaModels().contains(name),
              try await inventory("ps")[name] != nil, await allowed() else { throw Failure.protectedModel }
        var release = try request("generate", model: name)
        release.httpBody = try JSONSerialization.data(withJSONObject: ["model": name, "keep_alive": 0, "stream": false])
        try Task.checkCancellation()
        let data = try await fetch(release)
        struct Receipt: Decodable { let done: Bool; let done_reason: String? }
        let receipt = try JSONDecoder().decode(Receipt.self, from: data)
        guard receipt.done, receipt.done_reason == "unload" else { throw Failure.unavailable }
    }

    func remove(_ name: String, unloadIfNeeded: Bool = false, allowed: @MainActor @Sendable () -> Bool) async throws {
        guard await allowed(), try await inventory()[name] != nil else { throw Failure.protectedModel }
        if try await inventory("ps")[name] != nil {
            guard unloadIfNeeded else { throw Failure.protectedModel }
            try await unload(name, allowed: allowed)
            guard try await inventory("ps")[name] == nil else { throw Failure.protectedModel }
        }
        guard await allowed() else { throw Failure.protectedModel }
        try Task.checkCancellation()
        _ = try await fetch(request("delete", model: name))
    }

    private static func transfer(_ request: URLRequest, progress: @escaping Progress) async throws {
        guard request.url?.host == "127.0.0.1", request.url?.scheme == "http",
              request.url?.port == 11434, request.url?.path == "/api/pull" else { throw URLError(.badURL) }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 90
        let session = URLSession(configuration: config, delegate: LocalModelCheck.NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.unavailable }
        try await withTaskCancellationHandler {
            for try await line in bytes.lines {
                try Task.checkCancellation()
                guard line.utf8.count <= 8192 else { throw Failure.interrupted }
                let event = try JSONDecoder().decode(Event.self, from: Data(line.utf8))
                let fraction = try event.progress()
                if event.status == "success" { return }
                progress(fraction)
            }
            throw Failure.interrupted
        } onCancel: {
            session.invalidateAndCancel()
        }
    }
}

extension OllamaLibrary {
    static func protected(_ name: String, by specs: [String]) -> Bool {
        func canonical(_ raw: String) -> String {
            var id = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            for prefix in ["ollama:", "registry.ollama.ai/", "library/"] where id.hasPrefix(prefix) {
                id.removeFirst(prefix.count)
            }
            if id.hasSuffix(":latest") { id.removeLast(7) }
            return id
        }
        return specs.contains { canonical($0) == canonical(name) }
    }
}
