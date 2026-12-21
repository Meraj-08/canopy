import CryptoKit
import Darwin
import Foundation
import Security

protocol WhisperModelSelfTest: Sendable {
    func preflight() async throws
    func run(model: URL) async throws
}

struct BundledWhisperSelfTest: WhisperModelSelfTest {
    let helper: URL
    let fixture: URL

    init(bundle: Bundle = .main) {
        helper = bundle.bundleURL.appendingPathComponent("Contents/MacOS/whisper-cli")
        fixture = bundle.bundleURL.appendingPathComponent("Contents/Resources/whisper-self-test.wav")
    }

    init(helper: URL, fixture: URL) {
        self.helper = helper
        self.fixture = fixture
    }

    static func validFixture(_ data: Data) -> Bool {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            == "3e1cf3f3a819a80feeed7833b21a121a04a08593bd22f5f5a119041dce4432e5"
    }

    private func verifyHelper() throws {
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures).union(.noNetworkAccess)
        guard SecStaticCodeCreateWithPath(helper as CFURL, SecCSFlags(), &code) == errSecSuccess,
              let code, SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess
        else { throw WhisperBaseError.incompatibleHelper }

        // A legacy signed pair can predate the manifest. Never ignore a bad manifest.
        let manifest = fixture.deletingLastPathComponent().appendingPathComponent("whisper-helper-manifest.json")
        var info = stat()
        guard lstat(manifest.path, &info) == 0 else {
            if errno == ENOENT { return }
            throw WhisperBaseError.incompatibleHelper
        }
        guard info.st_mode & S_IFMT == S_IFREG, (1...65536).contains(info.st_size),
              let metadata = try? Data(contentsOf: manifest),
              let json = try? JSONSerialization.jsonObject(with: metadata) as? [String: Any],
              json["schema_version"] as? Int == 1,
              let binary = try? Data(contentsOf: helper, options: .mappedIfSafe),
              json["binary_size_bytes"] as? Int == binary.count,
              json["binary_sha256"] as? String == SHA256.hash(data: binary).map({ String(format: "%02x", $0) }).joined()
        else { throw WhisperBaseError.incompatibleHelper }
    }

    private func checkFiles() throws {
        var info = stat()
        guard lstat(helper.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              access(helper.path, X_OK) == 0 else { throw WhisperBaseError.missingHelper }
        try verifyHelper()
        guard lstat(fixture.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 44, info.st_size <= 512 * 1024,
              let data = try? Data(contentsOf: fixture), Self.validFixture(data) else { throw WhisperBaseError.missingFixture }
    }

    func preflight() async throws {
        try checkFiles()
        try await inScratchDirectory { directory in
            let help = directory.appendingPathComponent("help")
            guard FileManager.default.createFile(atPath: help.path, contents: nil) else {
                throw WhisperBaseError.incompatibleHelper
            }
            let output = try FileHandle(forWritingTo: help)
            defer { try? output.close() }
            let status = try await invoke(["--help"], in: directory, output: output, timeout: .seconds(5),
                                          failure: .incompatibleHelper)
            guard status == 0 || status == 1,
                  let text = try? readText(help, limit: 32_768),
                  ["--model", "--file", "--language", "--output-txt", "--output-file", "--no-timestamps"]
                    .allSatisfy({ text.contains($0) }) else { throw WhisperBaseError.incompatibleHelper }
        }
    }

    func run(model: URL) async throws {
        try checkFiles()
        try await inScratchDirectory { directory in
            let output = directory.appendingPathComponent("result")
            let status = try await invoke(
                ["-m", model.path, "-f", fixture.path, "-l", "en", "-nt", "-otxt", "-of", output.path],
                in: directory, output: .nullDevice, timeout: .seconds(60), failure: .selfTest
            )
            guard status == 0,
                  let transcript = try? readText(output.appendingPathExtension("txt"), limit: 4096) else {
                throw WhisperBaseError.selfTest
            }
            // This phrase was synthesized offline with the built-in Samantha voice.
            let words = transcript.lowercased().split { !$0.isLetter }
            guard words == ["the", "quick", "brown", "fox", "jumps", "over", "the", "lazy", "dog"] else {
                throw WhisperBaseError.selfTest
            }
        }
    }

    private func inScratchDirectory(_ body: (URL) async throws -> Void) async throws {
        try Task.checkCancellation()
        var template = Array((NSTemporaryDirectory() + "canopy-whisper-test.XXXXXX").utf8CString)
        guard let path = mkdtemp(&template) else { throw WhisperBaseError.fileOperation(errno) }
        let directory = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory)
    }

    private func readText(_ url: URL, limit: Int64) throws -> String {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...limit).contains(info.st_size) else { throw WhisperBaseError.selfTest }
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func invoke(
        _ arguments: [String], in directory: URL, output: FileHandle, timeout: Duration,
        failure: WhisperBaseError
    ) async throws -> Int32 {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = helper
        process.arguments = arguments
        process.environment = ["LC_ALL": "C", "TMPDIR": directory.path, "HOME": directory.path]
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        do { try process.run() }
        catch { throw WhisperBaseError.incompatibleHelper }

        defer {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }
        let deadline = ContinuousClock.now + timeout
        while process.isRunning {
            guard ContinuousClock.now < deadline else { throw failure }
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        return process.terminationStatus
    }
}
