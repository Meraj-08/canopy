import CryptoKit
import Foundation

/// Offline verification result for a pinned non-Whisper candidate's local artifacts.
/// Intentionally does NOT report runnable transcription readiness: no non-Whisper
/// runtime adapter is currently wired or qualified inside Canopy.
package enum LocalASRArtifactCheck: Equatable, Sendable {
    case artifactsVerified(verifiedFiles: [String])
    case unsupportedLanguage(language: VoiceLanguage)
    case unsupportedArchitecture
    case unsafePath(reason: String)
    case missingArtifacts(missing: [String])
    case sizeMismatch(filename: String, expectedBytes: Int64, actualBytes: Int64)
    case integrityMismatch(filename: String, expectedSHA256: String, actualSHA256: String)

    package var isArtifactsVerified: Bool {
        if case .artifactsVerified = self { return true }
        return false
    }

    package var userMessage: String {
        switch self {
        case .artifactsVerified(let files):
            "Verified \(files.count) pinned artifact file(s) offline. Runtime integration is not yet supported in Canopy."
        case .unsupportedLanguage(let language):
            "This model does not support \(language.rawValue) in Canopy."
        case .unsupportedArchitecture:
            "This model requires Apple Silicon (arm64)."
        case .unsafePath(let reason):
            "Rejected unsafe artifact path: \(reason)"
        case .missingArtifacts(let missing):
            "Missing pinned model files: \(missing.joined(separator: ", "))."
        case .sizeMismatch(let filename, let expected, let actual):
            "Size mismatch for \(filename): expected \(expected) bytes, found \(actual)."
        case .integrityMismatch(let filename, _, _):
            "Checksum mismatch for \(filename). Artifact was rejected."
        }
    }
}

/// Pure, fail-closed offline verifier for pinned non-Whisper ASR artifacts.
/// Never downloads weights, never executes model repo code, and never claims a
/// candidate is runnable inside Canopy.
public struct LocalASRArtifactVerifier: Sendable {
    public init() {}

    package func verify(
        candidate: LocalASRCandidate,
        modelDirectory: URL,
        language: VoiceLanguage,
        isAppleSilicon: Bool = LocalASRArtifactVerifier.currentIsAppleSilicon
    ) -> LocalASRArtifactCheck {
        guard candidate.supports(language) else {
            return .unsupportedLanguage(language: language)
        }

        if candidate.requiresAppleSilicon && !isAppleSilicon {
            return .unsupportedArchitecture
        }

        if candidate.executesRemoteRepoCode {
            return .unsafePath(reason: "remote repository code execution is forbidden")
        }

        let fm = FileManager.default
        let baseURL = modelDirectory.resolvingSymlinksInPath()
        var missing: [String] = []
        var verified: [String] = []

        for artifact in candidate.artifacts {
            let relativeComponents = artifact.filename.split(separator: "/")
            if artifact.filename.hasPrefix("/") || relativeComponents.contains("..") {
                return .unsafePath(reason: artifact.filename)
            }
            let fileURL = baseURL.appendingPathComponent(artifact.filename)
            guard fm.fileExists(atPath: fileURL.path) else {
                missing.append(artifact.filename)
                continue
            }
            let resolved = fileURL.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(baseURL.path + "/") else {
                return .unsafePath(reason: "symlink escapes model directory: \(artifact.filename)")
            }
            guard let attrs = try? fm.attributesOfItem(atPath: resolved.path),
                  let actualSize = attrs[.size] as? Int64 else {
                missing.append(artifact.filename)
                continue
            }
            if actualSize != artifact.byteCount {
                return .sizeMismatch(
                    filename: artifact.filename,
                    expectedBytes: artifact.byteCount,
                    actualBytes: actualSize
                )
            }
            guard let digest = Self.sha256Hex(of: resolved) else {
                missing.append(artifact.filename)
                continue
            }
            if digest != artifact.sha256.lowercased() {
                return .integrityMismatch(
                    filename: artifact.filename,
                    expectedSHA256: artifact.sha256,
                    actualSHA256: digest
                )
            }
            verified.append(artifact.filename)
        }

        if !missing.isEmpty {
            return .missingArtifacts(missing: missing)
        }
        return .artifactsVerified(verifiedFiles: verified)
    }

    public static var currentIsAppleSilicon: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    public static func sha256Hex(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            guard let chunk = try? handle.read(upToCount: 1_048_576), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
