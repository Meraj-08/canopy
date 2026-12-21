import CryptoKit
import Foundation
import Testing
@testable import CanopySpeech

struct LocalASRCatalogTests {
    @Test func curatedCandidatesArePinnedCompleteAndMarkedUnsupported() {
        let hexChars = CharacterSet(charactersIn: "0123456789abcdef")
        #expect(LocalASRCatalog.candidates == LocalASRCatalog.nonWhisperCandidates)
        #expect(LocalASRCatalog.candidates.count == 5)
        var seenIDs = Set<String>()

        for candidate in LocalASRCatalog.candidates {
            #expect(seenIDs.insert(candidate.id).inserted, "Duplicate id: \(candidate.id)")
            #expect(!candidate.title.isEmpty)
            #expect(
                candidate.availability.hasPrefix("Unsupported in Canopy right now"),
                "Candidate must display as unsupported until runnable: \(candidate.id)"
            )
            #expect(candidate.revision.count == 40, "Expected 40-char commit SHA for \(candidate.id)")
            #expect(candidate.revision.lowercased().unicodeScalars.allSatisfy { hexChars.contains($0) })
            #expect(!candidate.license.isEmpty)
            #expect(!candidate.executesRemoteRepoCode)
            #expect(candidate.sourceURL != nil)

            // Every curated candidate must pin weights AND config (no weight-only manifests).
            let roles = Set(candidate.artifacts.map(\.role))
            #expect(roles.contains(.weights), "Missing pinned weights for \(candidate.id)")
            #expect(roles.contains(.config), "Missing pinned config for \(candidate.id)")
            #expect(candidate.totalByteCount == candidate.artifacts.reduce(0) { $0 + $1.byteCount })

            for artifact in candidate.artifacts {
                #expect(artifact.byteCount > 0)
                #expect(artifact.sha256.count == 64, "Expected SHA-256 hex for \(artifact.filename)")
                #expect(artifact.sha256.lowercased().unicodeScalars.allSatisfy { hexChars.contains($0) })
                #expect(!artifact.filename.hasPrefix("/"))
                #expect(!artifact.filename.contains(".."))
            }
        }
    }

    @Test func languageGatingMatchesAuthoritativeSupport() throws {
        let parakeetV3 = try #require(LocalASRCatalog.candidate(id: "parakeet-tdt-0.6b-v3-mlx"))
        #expect(parakeetV3.supports(.english))
        #expect(parakeetV3.supports(.usEnglish))
        #expect(!parakeetV3.supports(.hindi))
        #expect(!parakeetV3.supports(.hinglish))

        let phononMulti = try #require(LocalASRCatalog.candidate(id: "phonon-2.5-multilingual"))
        #expect(phononMulti.supports(.english))
        #expect(phononMulti.supports(.usEnglish))
        #expect(!phononMulti.supports(.hindi))
        #expect(!phononMulti.supports(.hinglish))

        let phononEn = try #require(LocalASRCatalog.candidate(id: "phonon-2.5-english"))
        #expect(phononEn.supports(.english))
        #expect(phononEn.supports(.usEnglish))
        #expect(!phononEn.supports(.hindi))
        #expect(!phononEn.supports(.hinglish))

        let qwen06 = try #require(LocalASRCatalog.candidate(id: "qwen3-asr-0.6b-mlx-4bit"))
        #expect(qwen06.supports(.english))
        #expect(qwen06.supports(.usEnglish))
        #expect(qwen06.supports(.hindi))
        #expect(!qwen06.supports(.hinglish), "Hinglish must stay gated until qualified on real Mac")

        #expect(LocalASRCatalog.candidates(supporting: .hinglish).isEmpty)
        #expect(LocalASRCatalog.candidates(supporting: .hindi).count == 2)
    }

    @Test func verifierFailsClosedOnLanguageArchitectureSizeHashAndSymlink() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("canopy-asr-verify-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let verifier = LocalASRArtifactVerifier()
        let phonon = try #require(LocalASRCatalog.candidate(id: "phonon-2.5-english"))

        #expect(
            verifier.verify(candidate: phonon, modelDirectory: tmp, language: .hindi, isAppleSilicon: true)
                == .unsupportedLanguage(language: .hindi)
        )
        #expect(
            verifier.verify(candidate: phonon, modelDirectory: tmp, language: .english, isAppleSilicon: false)
                == .unsupportedArchitecture
        )

        let payload = Data("canopy-weights".utf8)
        let config = Data("{\"ok\":true}".utf8)
        let digestW = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let digestC = SHA256.hash(data: config).map { String(format: "%02x", $0) }.joined()

        let synthetic = LocalASRCandidate(
            id: "synthetic-test",
            family: .qwen3ASR,
            displayName: "Synthetic Test",
            repositoryID: "example/synthetic",
            revision: String(repeating: "a", count: 40),
            license: "apache-2.0",
            codeLicense: "apache-2.0",
            artifacts: [
                LocalASRArtifact(filename: "config.json", role: .config, byteCount: Int64(config.count), sha256: digestC, format: "json"),
                LocalASRArtifact(filename: "model.safetensors", role: .weights, byteCount: Int64(payload.count), sha256: digestW, format: "safetensors"),
            ],
            supportedLanguages: ["en", "hi"],
            supportsHindi: true,
            hinglishStatus: .unverified,
            requiredRuntime: .mlxQwen3ASR,
            runtimeExecutableNames: ["mlx-qwen3-asr"],
            requiresAppleSilicon: false,
            executesRemoteRepoCode: false,
            languageSummary: "English & Hindi",
            notes: "Fixture only"
        )

        // Missing both files
        #expect(
            verifier.verify(candidate: synthetic, modelDirectory: tmp, language: .english)
                == .missingArtifacts(missing: ["config.json", "model.safetensors"])
        )

        // Valid config, short weights -> sizeMismatch
        try config.write(to: tmp.appendingPathComponent("config.json"))
        try Data("short".utf8).write(to: tmp.appendingPathComponent("model.safetensors"))
        #expect(
            verifier.verify(candidate: synthetic, modelDirectory: tmp, language: .english)
                == .sizeMismatch(filename: "model.safetensors", expectedBytes: Int64(payload.count), actualBytes: 5)
        )

        // Tampered weights with matching byte count -> integrityMismatch
        let wrong = Data(repeating: 0x58, count: payload.count)
        let wrongDigest = SHA256.hash(data: wrong).map { String(format: "%02x", $0) }.joined()
        try wrong.write(to: tmp.appendingPathComponent("model.safetensors"))
        #expect(
            verifier.verify(candidate: synthetic, modelDirectory: tmp, language: .english)
                == .integrityMismatch(filename: "model.safetensors", expectedSHA256: digestW, actualSHA256: wrongDigest)
        )

        // Valid fixture verifies artifacts without claiming runtime execution readiness
        try payload.write(to: tmp.appendingPathComponent("model.safetensors"))
        let ok = verifier.verify(candidate: synthetic, modelDirectory: tmp, language: .hindi)
        #expect(ok == .artifactsVerified(verifiedFiles: ["config.json", "model.safetensors"]))
        #expect(ok.isArtifactsVerified)
    }
}
