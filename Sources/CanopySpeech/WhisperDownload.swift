import Darwin
import Foundation

protocol WhisperDownloadTransport: Sendable {
    func response(for request: URLRequest) async throws -> WhisperDownloadResponse
}

struct WhisperDownloadResponse: Sendable {
    let http: HTTPURLResponse
    let consume: @Sendable (@Sendable (Data) throws -> Void) async throws -> Void
}

struct WhisperHTTPSDownload: WhisperDownloadTransport {
    private final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            guard let url = request.url, url.scheme == "https", url.user == nil, url.password == nil,
                  url.port == nil || url.port == 443,
                  let host = url.host,
                  host == "huggingface.co" || host.hasSuffix(".huggingface.co") ||
                  host.hasSuffix(".hf.co") else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    func response(for request: URLRequest) async throws -> WhisperDownloadResponse {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60 * 60
        let session = URLSession(configuration: config, delegate: Redirects(), delegateQueue: nil)
        do {
            let (body, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw WhisperBaseError.invalidResponse }
            // The response owns the session until consumption or rejection.
            let stream = HTTPBody(session: session, bytes: body)
            return WhisperDownloadResponse(http: http) { try await stream.consume($0) }
        } catch {
            session.invalidateAndCancel()
            throw error
        }
    }

    private final class HTTPBody: @unchecked Sendable {
        private let session: URLSession
        private let bytes: URLSession.AsyncBytes

        init(session: URLSession, bytes: URLSession.AsyncBytes) {
            self.session = session
            self.bytes = bytes
        }

        deinit { session.invalidateAndCancel() }

        // Each response has exactly one consumer.
        func consume(_ write: @Sendable (Data) throws -> Void) async throws {
            var chunk = Data()
            chunk.reserveCapacity(64 * 1024)
            for try await byte in bytes {
                chunk.append(byte)
                if chunk.count == 64 * 1024 {
                    try write(chunk)
                    chunk.removeAll(keepingCapacity: true)
                }
            }
            if !chunk.isEmpty { try write(chunk) }
        }
    }
}

private struct DownloadValidator: Equatable, Codable {
    static let attribute = "io.canopy.whisper-download-validator"
    let resource: String
    let etag: String

    init?(response: HTTPURLResponse) {
        guard let etag = response.value(forHTTPHeaderField: "ETag"),
              etag.utf8.count <= 1024, etag.count > 2, etag.first == "\"", etag.last == "\"",
              etag.dropFirst().dropLast().utf8.allSatisfy({ $0 == 33 || (35...126).contains($0) }),
              let url = response.url, var resource = URLComponents(url: url, resolvingAgainstBaseURL: false),
              resource.scheme == "https", resource.host != nil else { return nil }
        // Signed CDN URLs rotate their query. The resource and strong validator still must match.
        resource.query = nil
        resource.fragment = nil
        guard let key = resource.string, key.utf8.count <= 4096 else { return nil }
        self.resource = key
        self.etag = etag
    }

    static func load(from fd: Int32) -> Self? {
        var data = Data(count: 8_192)
        let count = data.withUnsafeMutableBytes {
            fgetxattr(fd, attribute, $0.baseAddress, $0.count, 0, 0)
        }
        guard count > 0 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data.prefix(count))
    }

    static func store(_ validator: Self?, on fd: Int32) throws {
        guard let validator else {
            if fremovexattr(fd, attribute, 0) != 0, errno != ENOATTR {
                throw WhisperBaseError.fileOperation(errno)
            }
            return
        }
        let data = try JSONEncoder().encode(validator)
        let result = data.withUnsafeBytes { fsetxattr(fd, attribute, $0.baseAddress, $0.count, 0, 0) }
        guard result == 0 else { throw WhisperBaseError.fileOperation(errno) }
    }
}

struct WhisperDownload {
    let transport: any WhisperDownloadTransport
    let pin: WhisperBasePin

    func install(
        in directory: ModelDirectory, selfTest: any WhisperModelSelfTest, importing source: URL? = nil,
        progress: @escaping @Sendable (WhisperBaseProgress) -> Void
    ) async throws -> ModelFingerprint {
        // Imports never write to or remove a resumable download.
        let file: ModelFile
        if source != nil {
            file = try directory.open(".base-\(UUID()).import", flags: O_RDWR | O_CREAT | O_EXCL)
        } else {
            file = try directory.openIfPresent(pin.partialName, flags: O_RDWR)
                ?? directory.open(pin.partialName, flags: O_RDWR | O_CREAT | O_EXCL)
        }
        var retained = false
        defer {
            if !retained { try? directory.unlink(file) }
        }
        do {
            if let source {
                try copyLocal(source, to: file, in: directory)
            } else {
                try await transfer(file, directory: directory, progress: progress)
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            let interrupted = error is URLError || (error as? WhisperBaseError) == .incompleteDownload
            if source == nil, interrupted, DownloadValidator.load(from: file.fd) != nil {
                retained = fsync(file.fd) == 0
            }
            throw error
        }

        try Task.checkCancellation()
        progress(.verifying)
        try file.verify(pin)
        progress(.testingModel)
        try await selfTest.run(model: directory.path(of: file))
        try Task.checkCancellation()
        let verified = try file.checkVerified()
        try DownloadValidator.store(nil, on: file.fd)
        guard fsync(file.fd) == 0 else { throw WhisperBaseError.fileOperation(errno) }
        let fingerprint = try directory.publish(file, verified: verified)
        retained = true
        return fingerprint
    }

    private func copyLocal(_ source: URL, to file: ModelFile, in directory: ModelDirectory) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let fd = Darwin.open(source.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw WhisperBaseError.invalidImport }
        defer { close(fd) }
        let info = try ModelFile.stat(fd)
        guard info.st_mode & S_IFMT == S_IFREG else { throw WhisperBaseError.invalidImport }
        guard info.st_size == pin.byteCount else { throw WhisperBaseError.integrity }
        try checkSpace(in: directory, remaining: pin.byteCount)
        let writer = DownloadWriter(fd: file.fd, start: 0, total: pin.byteCount, progress: { _ in })
        var buffer = Data(count: 256 * 1024)
        while writer.bytes < pin.byteCount {
            try Task.checkCancellation()
            let count = min(buffer.count, Int(pin.byteCount - writer.bytes))
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, count) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { throw WhisperBaseError.invalidImport }
            try writer.append(buffer.prefix(n))
        }
        guard try ModelFingerprint(info).unchanged(ModelFile.stat(fd)) else { throw WhisperBaseError.integrity }
    }

    private func transfer(
        _ file: ModelFile, directory: ModelDirectory,
        progress: @escaping @Sendable (WhisperBaseProgress) -> Void
    ) async throws {
        let size = try ModelFile.stat(file.fd).st_size
        let saved = DownloadValidator.load(from: file.fd)
        let offset = saved != nil && (1..<pin.byteCount).contains(size) ? size : 0
        if size == pin.byteCount, saved != nil { return }
        if offset == 0 { try reset(file) }
        try checkSpace(in: directory, remaining: pin.byteCount - offset)

        var response = try await request(offset: offset, validator: saved)
        var start: Int64 = 0
        if offset > 0 {
            if response.http.statusCode == 206, DownloadValidator(response: response.http) == saved,
               response.http.value(forHTTPHeaderField: "Content-Range") ==
                "bytes \(offset)-\(pin.byteCount - 1)/\(pin.byteCount)",
               valid(response.http, size: pin.byteCount - offset) {
                start = offset
            } else if response.http.statusCode == 200 {
                try reset(file)
            } else if [206, 412, 416].contains(response.http.statusCode) {
                try reset(file)
                try checkSpace(in: directory, remaining: pin.byteCount)
                response = try await request(offset: 0, validator: nil)
            } else {
                if (500...599).contains(response.http.statusCode) { throw WhisperBaseError.incompleteDownload }
                throw WhisperBaseError.invalidResponse
            }
        }
        let remaining = pin.byteCount - start
        guard valid(response.http, size: remaining),
              start > 0 || (response.http.statusCode == 200 &&
                            response.http.value(forHTTPHeaderField: "Content-Range") == nil) else {
            throw WhisperBaseError.invalidResponse
        }
        if start == 0 { try checkSpace(in: directory, remaining: remaining) }
        try DownloadValidator.store(DownloadValidator(response: response.http), on: file.fd)
        guard lseek(file.fd, start, SEEK_SET) == start else { throw WhisperBaseError.fileOperation(errno) }

        let writer = DownloadWriter(fd: file.fd, start: start, total: pin.byteCount, progress: progress)
        progress(.downloading(bytes: start, total: pin.byteCount))
        try await response.consume(writer.append)
        guard writer.bytes == pin.byteCount else { throw WhisperBaseError.incompleteDownload }
    }

    private func request(offset: Int64, validator: DownloadValidator?) async throws -> WhisperDownloadResponse {
        try Task.checkCancellation()
        var request = URLRequest(url: pin.source)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if offset > 0, let validator {
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
            request.setValue(validator.etag, forHTTPHeaderField: "If-Range")
        }
        return try await transport.response(for: request)
    }

    private func valid(_ response: HTTPURLResponse, size: Int64) -> Bool {
        let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        return (encoding == nil || encoding == "identity") &&
            (response.expectedContentLength == -1 || response.expectedContentLength == size)
    }

    private func reset(_ file: ModelFile) throws {
        try DownloadValidator.store(nil, on: file.fd)
        guard ftruncate(file.fd, 0) == 0 else { throw WhisperBaseError.fileOperation(errno) }
    }

    private func checkSpace(in directory: ModelDirectory, remaining: Int64) throws {
        var info = statfs()
        guard fstatfs(directory.fd, &info) == 0 else { throw WhisperBaseError.fileOperation(errno) }
        let reserve: Int64 = 4 * 1024 * 1024
        guard info.f_bavail >= UInt64((remaining + reserve + Int64(info.f_bsize) - 1) / Int64(info.f_bsize)) else {
            throw WhisperBaseError.insufficientSpace
        }
    }
}

/// Called sequentially by the response's single consumer.
private final class DownloadWriter: @unchecked Sendable {
    let fd: Int32
    let total: Int64
    let progress: @Sendable (WhisperBaseProgress) -> Void
    private(set) var bytes: Int64
    private var lastProgress: Int64

    init(fd: Int32, start: Int64, total: Int64, progress: @escaping @Sendable (WhisperBaseProgress) -> Void) {
        self.fd = fd
        self.total = total
        self.progress = progress
        bytes = start
        lastProgress = start
    }

    func append(_ chunk: Data) throws {
        try Task.checkCancellation()
        guard chunk.count <= total - bytes else { throw WhisperBaseError.invalidResponse }
        try chunk.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var written = 0
            while written < buffer.count {
                let result = write(fd, base + written, buffer.count - written)
                if result < 0, errno == EINTR { continue }
                guard result > 0 else { throw WhisperBaseError.fileOperation(result < 0 ? errno : EIO) }
                written += result
            }
        }
        bytes += Int64(chunk.count)
        if bytes == total || bytes - lastProgress >= 256 * 1024 {
            lastProgress = bytes
            progress(.downloading(bytes: bytes, total: total))
        }
    }
}
