import CryptoKit
import Foundation
import Testing
@testable import CanopySpeech

struct WhisperBaseStoreTests {
    @Test func fixtureMatchesBrainPinAndRejectsAlteration() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        var bytes = try Data(contentsOf: root.appendingPathComponent("scripts/fixtures/whisper-self-test.wav"))
        #expect(BundledWhisperSelfTest.validFixture(bytes))
        bytes[bytes.count - 1] ^= 1
        #expect(!BundledWhisperSelfTest.validFixture(bytes))
    }

    private static let bytes = Data("offline Base fixture".utf8)

    @Test func explicitImportVerifiesACopyWithoutDownloadingOrMovingTheOriginal() async throws {
        let setup = try Fixture()
        let source = setup.home.appendingPathComponent("recovered.bin")
        try Self.bytes.write(to: source)
        let queue = ResponseQueue([])
        let store = setup.store(queue)
        let lease = try await store.importBase(from: source)
        #expect(lease.url == setup.model && lease.isCurrent)
        #expect(try Data(contentsOf: source) == Self.bytes)
        try Data("different".utf8).write(to: source)
        #expect(try Data(contentsOf: lease.url) == Self.bytes)
        #expect(lease.isCurrent)
        #expect(await queue.requests.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: setup.directory.path) == ["ggml-base.bin"])
    }

    @Test func importRejectsBadFilesAndLeavesResumableDownloadUntouched() async throws {
        let setup = try Fixture()
        let source = setup.home.appendingPathComponent("recovered.bin")
        let queue = ResponseQueue([.init(body: Self.bytes.prefix(4), status: 200)])
        let store = setup.store(queue)
        await #expect(throws: WhisperBaseError.incompleteDownload) { try await store.prepare() }
        try Data("short".utf8).write(to: source)
        await #expect(throws: WhisperBaseError.integrity) { try await store.importBase(from: source) }
        try Data(repeating: 0, count: Self.bytes.count).write(to: source)
        await #expect(throws: WhisperBaseError.integrity) { try await store.importBase(from: source) }
        try Self.bytes.write(to: source)
        let link = setup.home.appendingPathComponent("link.bin")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        await #expect(throws: WhisperBaseError.invalidImport) { try await store.importBase(from: link) }
        await #expect(throws: WhisperBaseError.invalidImport) { try await store.importBase(from: setup.home) }
        let remote = try #require(URL(string: "https://example.invalid/ggml-base.bin"))
        await #expect(throws: WhisperBaseError.invalidImport) { try await store.importBase(from: remote) }
        let failing = setup.store(queue, selfTest: SelfTest(error: .selfTest))
        await #expect(throws: WhisperBaseError.selfTest) { try await failing.importBase(from: source) }
        #expect(try Data(contentsOf: source) == Self.bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: setup.directory.path) == [setup.pin.partialName])
        #expect(try Data(contentsOf: setup.directory.appendingPathComponent(setup.pin.partialName)) == Self.bytes.prefix(4))
        #expect(await queue.requests.count == 1)
    }

    @Test func importNeverReplacesAnExistingManagedFile() async throws {
        let setup = try Fixture()
        let source = setup.home.appendingPathComponent("recovered.bin")
        try Self.bytes.write(to: source)
        let queue = ResponseQueue([])
        let store = setup.store(queue)
        try FileManager.default.createDirectory(at: setup.directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let original = Data("already here".utf8)
        try original.write(to: setup.model)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: setup.model.path)
        await #expect(throws: WhisperBaseError.alreadyInstalled) { try await store.importBase(from: source) }
        #expect(try Data(contentsOf: setup.model) == original)
        #expect(await queue.requests.isEmpty)
    }

    @Test func independentLeasesAndDownloads() async throws {
        let setup = try Fixture()
        let base = setup.store(ResponseQueue([.init(body: Self.bytes, status: 200)]))
        let first = try await base.prepare()
        for model in [WhisperModel.small, .turbo] {
            var pin = setup.pin
            pin.model = model
            let transport = ResponseQueue([.init(body: Self.bytes, status: 200)])
            let store = WhisperBaseStore(home: setup.home, pin: pin, transport: transport, selfTest: SelfTest())
            do {
                let next = try await store.prepare()
                #expect(next.id == model.id)
                #expect(next.url.lastPathComponent == model.filename)
                #expect(await transport.requests.first?.url == pin.source)
                await #expect(throws: WhisperBaseError.busy) { try await store.remove() }
                #expect(next.isCurrent && first.isCurrent)
            }
            try await store.remove()
            #expect(!(await store.hasManagedCopy()))
            #expect(first.isCurrent)
        }
    }

    @Test func unsignedHelperIsRejectedBeforeDownload() async throws {
        let setup = try Fixture()
        let helper = setup.home.appendingPathComponent("unsigned")
        try Data("not a signed executable".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let identity = try HelperIdentity(url: helper)
        let queue = ResponseQueue([])
        let store = setup.store(queue, selfTest: BundledWhisperSelfTest(helper: helper, fixture: helper))
        await #expect(throws: WhisperBaseError.incompatibleHelper) { try await store.prepare() }
        #expect(await queue.requests.isEmpty)
        try Data("changed".utf8).write(to: helper)
        #expect(!identity.isCurrent)
    }

    @Test func retryAfterRestartUsesStrongValidatorAndPublishesOneCopy() async throws {
        let setup = try Fixture()
        let old = ResponseQueue([.init(body: Self.bytes.prefix(7), status: 200)])
        let first = setup.store(old)
        await #expect(throws: WhisperBaseError.incompleteDownload) { try await first.prepare() }
        #expect(!FileManager.default.fileExists(atPath: setup.model.path))

        let next = ResponseQueue([.init(body: Self.bytes.dropFirst(7), status: 206,
                                        range: "bytes 7-\(Self.bytes.count - 1)/\(Self.bytes.count)")])
        let restarted = setup.store(next)
        let lease = try await restarted.prepare()
        #expect(lease.url == setup.model)
        #expect(try Data(contentsOf: lease.url) == Self.bytes)
        let request = try #require(await next.requests.first)
        #expect(request.value(forHTTPHeaderField: "Range") == "bytes=7-")
        #expect(request.value(forHTTPHeaderField: "If-Range") == "\"fixture-v1\"")
        #expect(try FileManager.default.contentsOfDirectory(atPath: setup.directory.path) == ["ggml-base.bin"])
    }

    @Test(arguments: [false, true]) func changedValidatorOrIgnoredRangeStartsOver(ignored: Bool) async throws {
        let setup = try Fixture()
        let head = Response(body: Self.bytes.prefix(4), status: 200)
        let full = Response(body: Self.bytes, status: 200, etag: "\"fixture-v2\"")
        let invalid = Response(body: Self.bytes.dropFirst(4), status: 206, etag: "\"fixture-v2\"",
                               range: "bytes 4-\(Self.bytes.count - 1)/\(Self.bytes.count)")
        let queue = ResponseQueue(ignored ? [head, full] : [head, invalid, full])
        let store = setup.store(queue)
        await #expect(throws: WhisperBaseError.incompleteDownload) { try await store.prepare() }
        let lease = try await store.prepare()
        #expect(try Data(contentsOf: lease.url) == Self.bytes)
        let requests = await queue.requests
        #expect(requests.count == (ignored ? 2 : 3))
        if !ignored { #expect(requests.last?.value(forHTTPHeaderField: "Range") == nil) }
    }

    @Test(arguments: [false, true]) func rejectsWrongDigestAndOversizedBody(oversized: Bool) async throws {
        let setup = try Fixture()
        let body = Data(repeating: 0, count: Self.bytes.count + (oversized ? 1 : 0))
        let store = setup.store(ResponseQueue([.init(body: body, status: 200)]))
        await #expect(throws: oversized ? WhisperBaseError.invalidResponse : .integrity) {
            try await store.prepare()
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: setup.directory.path).isEmpty)
    }

    @Test func helperFailureLeavesExistingCopyAndCleansNewCandidate() async throws {
        let setup = try Fixture()
        let queue = ResponseQueue([.init(body: Self.bytes, status: 200)])
        let failing = setup.store(queue, selfTest: SelfTest(error: .selfTest))
        await #expect(throws: WhisperBaseError.selfTest) { try await failing.prepare() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: setup.directory.path).isEmpty)

        try Self.bytes.write(to: setup.model)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: setup.model.path)
        await #expect(throws: WhisperBaseError.selfTest) { try await failing.prepare() }
        let lease = try await failing.installed()
        #expect(try Data(contentsOf: lease.url) == Self.bytes)
        #expect(await queue.requests.count == 1)
    }

    @Test func capturesAndOtherInstancesProtectManagedCopy() async throws {
        let setup = try Fixture()
        let queue = ResponseQueue([.init(body: Self.bytes, status: 200)])
        var active: WhisperBaseLease? = try await setup.store(queue).prepare()
        let other = setup.store(queue)
        var capture: WhisperBaseLease? = try await other.installed()
        #expect(active?.url == capture?.url)
        active = nil
        await #expect(throws: WhisperBaseError.busy) { try await other.remove() }
        #expect(capture?.url == setup.model)
        capture = nil
        try await other.remove()
        #expect(!FileManager.default.fileExists(atPath: setup.model.path))
    }

    @Test func rejectsLinkedModelAndNeverDeletesImportedOriginal() async throws {
        let setup = try Fixture()
        let queue = ResponseQueue([.init(body: Self.bytes, status: 200)])
        let store = setup.store(queue)
        do { _ = try await store.prepare() }
        try await store.remove()
        let original = setup.home.appendingPathComponent("original")
        try Self.bytes.write(to: original)
        try FileManager.default.createSymbolicLink(at: setup.model, withDestinationURL: original)
        await #expect(throws: WhisperBaseError.unsafePath) { try await store.remove() }
        await #expect(throws: WhisperBaseError.unsafePath) { try await store.prepare() }
        #expect(try Data(contentsOf: original) == Self.bytes)
        #expect(await queue.requests.count == 1)
    }

    @Test func explicitCancelDiscardsItsStageAndAllowsRetry() async throws {
        let setup = try Fixture()
        let (phases, continuation) = AsyncStream.makeStream(of: WhisperBaseProgress.self)
        let queue = ResponseQueue([.init(body: Self.bytes.prefix(4), status: 200, wait: true),
                                   .init(body: Self.bytes, status: 200)])
        let store = setup.store(queue)
        let task = Task { try await store.prepare { continuation.yield($0) } }
        for await phase in phases {
            if case .downloading = phase { break }
        }
        await #expect(throws: WhisperBaseError.busy) { try await setup.store(queue).prepare() }
        await store.cancelDownload()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: setup.directory.path).isEmpty)
        let lease = try await store.prepare()
        #expect(try Data(contentsOf: lease.url) == Self.bytes)
        #expect(await queue.requests.last?.value(forHTTPHeaderField: "Range") == nil)
    }

    @Test func missingHelperFailsBeforeStoreCreationOrDelivery() async throws {
        let setup = try Fixture()
        let queue = ResponseQueue([])
        let helper = setup.home.appendingPathComponent("absent-helper")
        let fixture = setup.home.appendingPathComponent("absent-fixture")
        let store = setup.store(queue, selfTest: BundledWhisperSelfTest(helper: helper, fixture: fixture))
        await #expect(throws: WhisperBaseError.missingHelper) { try await store.prepare() }
        await #expect(throws: WhisperBaseError.missingModel) { try await store.installed() }
        #expect(!FileManager.default.fileExists(atPath: setup.directory.path))
        #expect(await queue.requests.isEmpty)
    }

    @Test func restartChecksFixtureWithoutDownloading() async throws {
        let setup = try Fixture()
        let queue = ResponseQueue([])
        let store = setup.store(queue)
        await #expect(throws: WhisperBaseError.missingModel) {
            try await store.prepare(allowDownload: false)
        }
        #expect(!FileManager.default.fileExists(atPath: setup.directory.path))
        try FileManager.default.createDirectory(at: setup.directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Self.bytes.write(to: setup.model)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: setup.model.path)
        let failing = setup.store(queue, selfTest: SelfTest(error: .selfTest))
        await #expect(throws: WhisperBaseError.selfTest) { try await failing.prepare(allowDownload: false) }
        let lease = try await store.prepare(allowDownload: false)
        #expect(lease.isCurrent)
        #expect(await queue.requests.isEmpty)
    }

    @Test(arguments: [false, true]) func editOrReplacementInvalidatesLease(replace: Bool) async throws {
        let setup = try Fixture()
        let store = setup.store(ResponseQueue([.init(body: Self.bytes, status: 200)]))
        let lease = try await store.prepare()
        #expect(lease.isCurrent)
        if replace {
            try FileManager.default.moveItem(at: setup.model, to: setup.directory.appendingPathComponent("old"))
            try Self.bytes.write(to: setup.model)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: setup.model.path)
        } else {
            let file = try FileHandle(forWritingTo: setup.model)
            try file.write(contentsOf: Data([0]))
            try file.close()
        }
        #expect(!lease.isCurrent)
    }

    private final class Fixture {
        let home: URL
        var directory: URL { home.appendingPathComponent("Library/Application Support/Canopy/SpeechModels") }
        var model: URL { directory.appendingPathComponent("ggml-base.bin") }
        let pin = WhisperBasePin(revision: "fixture", byteCount: Int64(WhisperBaseStoreTests.bytes.count),
                                 sha256: SHA256.hash(data: WhisperBaseStoreTests.bytes)
                                     .map { String(format: "%02x", $0) }.joined())

        init() throws {
            home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }

        deinit { try? FileManager.default.removeItem(at: home) }

        func store(_ transport: ResponseQueue, selfTest: any WhisperModelSelfTest = SelfTest()) -> WhisperBaseStore {
            WhisperBaseStore(home: home, pin: pin, transport: transport, selfTest: selfTest)
        }
    }

    private struct SelfTest: WhisperModelSelfTest {
        var error: WhisperBaseError?
        func preflight() async throws {}
        func run(model: URL) async throws {
            if let error { throw error }
            #expect(try Data(contentsOf: model) == WhisperBaseStoreTests.bytes)
        }
    }

    private struct Response: Sendable {
        let body: Data
        let status: Int
        var etag: String = "\"fixture-v1\""
        var range: String?
        var wait = false
    }

    private actor ResponseQueue: WhisperDownloadTransport {
        var requests: [URLRequest] = []
        var pending: [Response]

        init(_ pending: [Response]) { self.pending = pending }

        func response(for request: URLRequest) throws -> WhisperDownloadResponse {
            requests.append(request)
            guard !pending.isEmpty else { throw WhisperBaseError.invalidResponse }
            let response = pending.removeFirst()
            var headers = ["ETag": response.etag]
            headers["Content-Range"] = response.range
            let http = try #require(HTTPURLResponse(url: URL(string: "https://example.invalid/model")!,
                                                  statusCode: response.status, httpVersion: nil,
                                                  headerFields: headers))
            return WhisperDownloadResponse(http: http) { write in
                try write(response.body)
                if response.wait { try await Task.sleep(for: .seconds(60)) }
            }
        }
    }
}
