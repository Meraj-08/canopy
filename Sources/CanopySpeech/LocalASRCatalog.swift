import Foundation

/// Non-Whisper local ASR model families tracked alongside Canopy's bundled Whisper Base path.
/// Every entry is pinned to an immutable Hugging Face commit revision with exact byte counts
/// and SHA-256 digests for weights, configs, tokenizers, and manifests.
///
/// Informational only: no candidate is currently runnable inside Canopy, and no weights
/// are downloaded or executed by this catalog.
public enum LocalASRFamily: String, Codable, CaseIterable, Sendable, Hashable {
    case parakeet
    case phonon
    case qwen3ASR = "qwen3-asr"

    public var displayName: String {
        switch self {
        case .parakeet: "NVIDIA Parakeet"
        case .phonon: "Fermion Phonon"
        case .qwen3ASR: "Qwen3-ASR"
        }
    }
}

public enum LocalASRRuntimeKind: String, Codable, Equatable, Sendable, Hashable {
    case parakeetMLX = "parakeet-mlx"
    case fermionResearch = "fermion-research"
    case mlxQwen3ASR = "mlx-qwen3-asr"

    public var displayName: String {
        switch self {
        case .parakeetMLX: "parakeet-mlx (Apple Silicon MLX)"
        case .fermionResearch: "fermion-research (Python 3.10–3.13 / MLX)"
        case .mlxQwen3ASR: "mlx-qwen3-asr (Apple Silicon MLX)"
        }
    }
}

public enum LocalASRCodeSwitchStatus: String, Codable, Equatable, Sendable, Hashable {
    case unsupported
    case unverified
    case qualified
}

public enum LocalASRArtifactRole: String, Codable, Equatable, Sendable, Hashable {
    case weights
    case config
    case tokenizer
    case manifest
}

public struct LocalASRArtifact: Codable, Equatable, Sendable, Hashable {
    public let filename: String
    public let role: LocalASRArtifactRole
    public let byteCount: Int64
    public let sha256: String
    public let format: String

    public init(filename: String, role: LocalASRArtifactRole, byteCount: Int64, sha256: String, format: String) {
        self.filename = filename
        self.role = role
        self.byteCount = byteCount
        self.sha256 = sha256
        self.format = format
    }
}

public struct LocalASRCandidate: Codable, Equatable, Identifiable, Sendable, Hashable {
    public let id: String
    public let family: LocalASRFamily
    public let displayName: String
    public let repositoryID: String
    public let revision: String
    public let license: String
    public let codeLicense: String?
    public let artifacts: [LocalASRArtifact]
    public let supportedLanguages: [String]
    public let supportsHindi: Bool
    public let hinglishStatus: LocalASRCodeSwitchStatus
    public let requiredRuntime: LocalASRRuntimeKind
    public let runtimeExecutableNames: [String]
    public let requiresAppleSilicon: Bool
    /// Always false: Canopy never runs remote `trust_remote_code` scripts from model repos.
    public let executesRemoteRepoCode: Bool
    public let languageSummary: String
    public let notes: String

    public var totalByteCount: Int64 {
        artifacts.reduce(0) { $0 + $1.byteCount }
    }

    public var title: String {
        displayName
    }

    public var availability: String {
        "Unsupported in Canopy right now — requires \(requiredRuntime.displayName) • \(formattedSize) • \(license.uppercased()) • \(languageSummary)"
    }

    public var sourceURL: URL? {
        URL(string: "https://huggingface.co/\(repositoryID)/tree/\(revision)")
    }

    public var formattedSize: String {
        let megabytes = Double(totalByteCount) / 1_000_000.0
        if megabytes >= 1000 {
            return String(format: "%.2f GB", megabytes / 1000.0)
        }
        return String(format: "%.0f MB", megabytes)
    }

    package func supports(_ language: VoiceLanguage) -> Bool {
        switch language {
        case .english, .usEnglish:
            return supportedLanguages.contains("en")
        case .hindi:
            return supportsHindi && supportedLanguages.contains("hi")
        case .hinglish:
            // Fail closed: no non-Whisper candidate is qualified for Hindi–English code-switching yet.
            return hinglishStatus == .qualified
        }
    }
}

public enum LocalASRCatalog {
    /// Curated, runtime-matched non-Whisper candidates with all essential weights, configs,
    /// tokenizers, and manifests pinned via read-only Hugging Face API metadata.
    ///
    /// Excluded intentionally:
    /// - GGUF paired with sherpa-onnx (runtime/format mismatch)
    /// - NeMo paired with parakeet-mlx (runtime/format mismatch)
    /// - Phonon Core ML (requires external unverified xcframework binary)
    public static let nonWhisperCandidates: [LocalASRCandidate] = [
        // MARK: 1. NVIDIA Parakeet TDT 0.6B v3 (MLX)
        LocalASRCandidate(
            id: "parakeet-tdt-0.6b-v3-mlx",
            family: .parakeet,
            displayName: "Parakeet TDT 0.6B v3 (MLX)",
            repositoryID: "mlx-community/parakeet-tdt-0.6b-v3",
            revision: "ed2b7e8c15f9aaa0b5772e2efb986255eaef7e15",
            license: "cc-by-4.0",
            codeLicense: nil,
            artifacts: [
                LocalASRArtifact(
                    filename: "config.json",
                    role: .config,
                    byteCount: 244_093,
                    sha256: "f320f1292511f34ec47f513755fe20fd01dbfc09a925d42730e66059a6e1ef4c",
                    format: "json"
                ),
                LocalASRArtifact(
                    filename: "model.safetensors",
                    role: .weights,
                    byteCount: 2_508_288_736,
                    sha256: "05e01c7f396c298cf7d23f61da7b504adeab698f0aaeafd9c82d198625464592",
                    format: "safetensors"
                ),
                LocalASRArtifact(
                    filename: "tokenizer.model",
                    role: .tokenizer,
                    byteCount: 360_916,
                    sha256: "eacec2b0a77f336d4a2ca4a25a7047575d3c2b74de47e997f4c205126ed3135e",
                    format: "sentencepiece"
                ),
                LocalASRArtifact(
                    filename: "tokenizer.vocab",
                    role: .tokenizer,
                    byteCount: 101_024,
                    sha256: "41130ff456706304a1adec782ccc9e003c4d417e8e324353d281be958cac4e17",
                    format: "vocab"
                ),
                LocalASRArtifact(
                    filename: "vocab.txt",
                    role: .tokenizer,
                    byteCount: 46_772,
                    sha256: "3cde1409fd78783a79b29ed4d32da57c746993856f7c8263bcb905d2e5839db7",
                    format: "txt"
                ),
            ],
            supportedLanguages: [
                "en", "bg", "hr", "cs", "da", "nl", "et", "fi", "fr", "de", "el", "hu",
                "it", "lv", "lt", "mt", "pl", "pt", "ro", "ru", "sk", "sl", "es", "sv", "uk",
            ],
            supportsHindi: false,
            hinglishStatus: .unsupported,
            requiredRuntime: .parakeetMLX,
            runtimeExecutableNames: ["parakeet-mlx"],
            requiresAppleSilicon: true,
            executesRemoteRepoCode: false,
            languageSummary: "25 European languages incl. English (no Hindi/Hinglish)",
            notes: "Runtime-matched MLX safetensors bundle. Requires external parakeet-mlx runtime on Apple Silicon."
        ),

        // MARK: 2. Fermion Phonon 2.5 (Multilingual)
        LocalASRCandidate(
            id: "phonon-2.5-multilingual",
            family: .phonon,
            displayName: "Phonon 2.5 (Multilingual)",
            repositoryID: "FermionResearch/Phonon-2.5",
            revision: "2af4bb8ccceb66a8ce06c4081bb968f1802c1e58",
            license: "cc-by-4.0",
            codeLicense: "apache-2.0",
            artifacts: [
                LocalASRArtifact(
                    filename: "config.json",
                    role: .config,
                    byteCount: 1_343,
                    sha256: "b89828e6b711f6b324eb99142929dff84bd673051cbc82b4dedcea1f47a6b37f",
                    format: "json"
                ),
                LocalASRArtifact(
                    filename: "packed_manifest.json",
                    role: .manifest,
                    byteCount: 503,
                    sha256: "2c98e5d0e1349fa146f21cdc168d681b186711c78abcfac47af16c25649f5c89",
                    format: "json"
                ),
                LocalASRArtifact(
                    filename: "SHA256SUMS.txt",
                    role: .manifest,
                    byteCount: 1_020,
                    sha256: "e81292b0309842b64baf0693abe805905d650fc73a025596f68b8f7d26a3af68",
                    format: "txt"
                ),
                LocalASRArtifact(
                    filename: "phonon-2.5.fsq",
                    role: .weights,
                    byteCount: 156_181_652,
                    sha256: "49da2dbe8301433caf7486368afa98c8d1a0e0477fbbc465895713ff6b510a66",
                    format: "FSQ"
                ),
            ],
            supportedLanguages: [
                "en", "es", "fr", "de", "it", "pt", "nl", "pl", "ru", "uk", "ro", "cs",
                "sk", "bg", "hr", "sv", "da", "fi", "et", "lv", "lt", "hu", "sl", "mt", "el",
            ],
            supportsHindi: false,
            hinglishStatus: .unsupported,
            requiredRuntime: .fermionResearch,
            runtimeExecutableNames: ["fermion-research"],
            requiresAppleSilicon: true,
            executesRemoteRepoCode: false,
            languageSummary: "25 European languages incl. English (no Hindi/Hinglish)",
            notes: "Distilled FSQ container for fermion-research runtime. No Hindi or Hinglish support."
        ),

        // MARK: 3. Fermion Phonon 2.5 (English)
        LocalASRCandidate(
            id: "phonon-2.5-english",
            family: .phonon,
            displayName: "Phonon 2.5 (English)",
            repositoryID: "FermionResearch/Phonon-2.5-English",
            revision: "da200358d638886bc96c758c672ad5568828b119",
            license: "cc-by-4.0",
            codeLicense: "apache-2.0",
            artifacts: [
                LocalASRArtifact(
                    filename: "config.json",
                    role: .config,
                    byteCount: 1_174,
                    sha256: "f45eff94df3922cfdf17a2f8b2c59b7567cc17cc63a4565c45b67bf16889ef5f",
                    format: "json"
                ),
                LocalASRArtifact(
                    filename: "packed_manifest.json",
                    role: .manifest,
                    byteCount: 507,
                    sha256: "9584d9ad34be1fd5fa1347310fc8c37cd7ee185e10036b2b3615c9f989759ae0",
                    format: "json"
                ),
                LocalASRArtifact(
                    filename: "SHA256SUMS.txt",
                    role: .manifest,
                    byteCount: 1_034,
                    sha256: "08813e3eb041ea5ac040221acb1f126bc43f2cccd5d54b332537b6263a0b04b1",
                    format: "txt"
                ),
                LocalASRArtifact(
                    filename: "phonon-2.5-en.fsq",
                    role: .weights,
                    byteCount: 157_616_598,
                    sha256: "87dacb412f42c736967345a42455c05fa7b1835fd2d0b40ce2fbfbfd415bdadd",
                    format: "FSQ"
                ),
            ],
            supportedLanguages: ["en"],
            supportsHindi: false,
            hinglishStatus: .unsupported,
            requiredRuntime: .fermionResearch,
            runtimeExecutableNames: ["fermion-research"],
            requiresAppleSilicon: true,
            executesRemoteRepoCode: false,
            languageSummary: "English only (no Hindi/Hinglish)",
            notes: "English-only FSQ container for fermion-research runtime."
        ),

        // MARK: 4. Qwen3-ASR 0.6B (MLX 4-bit)
        LocalASRCandidate(
            id: "qwen3-asr-0.6b-mlx-4bit",
            family: .qwen3ASR,
            displayName: "Qwen3-ASR 0.6B (MLX 4-bit)",
            repositoryID: "mlx-community/Qwen3-ASR-0.6B-4bit",
            revision: "313d850181767edf09f00a9c289becca70e58cd0",
            license: "apache-2.0",
            codeLicense: "apache-2.0",
            artifacts: [
                LocalASRArtifact(
                    filename: "chat_template.json",
                    role: .config,
                    byteCount: 1_161,
                    sha256: "75a8cfca24f00de72d796fbfed6858fc9614ef3dabd8696684cc3bc03a9c58ff",
                    format: "json"
                ),
                LocalASRArtifact(
                    filename: "config.json",
                    role: .config,
                    byteCount: 7_187,
                    sha256: "923618cf5ca452fda0253a6be5c1a17f94a2e4851d3b98beb45848565587bd72",
                    format: "json"
                ),
                LocalASRArtifact(
                    filename: "generation_config.json",
                    role: .config,
                    byteCount: 142,
                    sha256: "1da527824d81e07118facff437e03f2e24a23311e3bdeb2368973fe77e5f275c",
                    format: "json"
                ),
                LocalASRArtifact(
                    filename: "merges.txt",
                    role: .tokenizer,
                    byteCount: 1_671_853,
                    sha256: "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5",
                    format: "txt"
                ),
                LocalASRArtifact(
                    filename: "model.safetensors",
                    role: .weights,
                    byteCount: 708_236_945,
                    sha256: "70c7e67e588062adce4f10796e47ad42ead51c6671eda61a0987eae38ca95ddf",
                    format: "safetensors"
                ),
                LocalASRArtifact(
                    filename: "model.safetensors.index.json",
                    role: .manifest,
                    byteCount: 71_814,
                    sha256: "e3bb80ef0fd42a5be07b04e90c97d60460bbde8af3531e0bfe9100a61404d81a",
                    format: "json"
                ),
                LocalASRArtifact(
                    filename: "preprocessor_config.json",
                    role: .config,
                    byteCount: 330,
                    sha256: "45e120a4eda2c20c5d7f2ea9354e63536bf35e27aa573fb7cdf78017b378770d",
                    format: "json"
                ),
                LocalASRArtifact(
                    filename: "tokenizer_config.json",
                    role: .tokenizer,
                    byteCount: 12_487,
                    sha256: "4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c",
                    format: "json"
                ),
                LocalASRArtifact(
                    filename: "vocab.json",
                    role: .tokenizer,
                    byteCount: 2_776_833,
                    sha256: "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910",
                    format: "json"
                ),
            ],
            supportedLanguages: [
                "zh", "en", "yue", "ar", "de", "fr", "es", "pt", "id", "it", "ko", "ru",
                "th", "vi", "ja", "tr", "hi", "ms", "nl", "sv", "da", "fi", "pl", "cs",
                "fil", "fa", "el", "hu", "mk", "ro",
            ],
            supportsHindi: true,
            hinglishStatus: .unverified,
            requiredRuntime: .mlxQwen3ASR,
            runtimeExecutableNames: ["mlx-qwen3-asr"],
            requiresAppleSilicon: true,
            executesRemoteRepoCode: false,
            languageSummary: "30 languages incl. English & Hindi + 22 Chinese dialects (Hinglish unverified)",
            notes: "Smallest Qwen3-ASR MLX 4-bit variant (Apache 2.0). Includes pinned config, tokenizer, and weights."
        ),

        // MARK: 5. Qwen3-ASR 1.7B (MLX 4-bit)
        LocalASRCandidate(
            id: "qwen3-asr-1.7b-mlx-4bit",
            family: .qwen3ASR,
            displayName: "Qwen3-ASR 1.7B (MLX 4-bit)",
            repositoryID: "mlx-community/Qwen3-ASR-1.7B-4bit",
            revision: "78a389c776a5483b2d0d4ea5494e11012e0d6159",
            license: "apache-2.0",
            codeLicense: "apache-2.0",
            artifacts: [
                LocalASRArtifact(
                    filename: "chat_template.json",
                    role: .config,
                    byteCount: 1_161,
                    sha256: "75a8cfca24f00de72d796fbfed6858fc9614ef3dabd8696684cc3bc03a9c58ff",
                    format: "json"
                ),
                LocalASRArtifact(
                    filename: "config.json",
                    role: .config,
                    byteCount: 7_188,
                    sha256: "539c6c9d482349066e2e740241e39896f3bf4de0866c245f6539c85dbb19d93c",
                    format: "json"
                ),
                LocalASRArtifact(
                    filename: "generation_config.json",
                    role: .config,
                    byteCount: 142,
                    sha256: "1da527824d81e07118facff437e03f2e24a23311e3bdeb2368973fe77e5f275c",
                    format: "json"
                ),
                LocalASRArtifact(
                    filename: "merges.txt",
                    role: .tokenizer,
                    byteCount: 1_671_853,
                    sha256: "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5",
                    format: "txt"
                ),
                LocalASRArtifact(
                    filename: "model.safetensors",
                    role: .weights,
                    byteCount: 1_603_081_617,
                    sha256: "9848eaf7a5c1589c671b35035ac27b72e248dd0c604eacae547e7e403d29db45",
                    format: "safetensors"
                ),
                LocalASRArtifact(
                    filename: "model.safetensors.index.json",
                    role: .manifest,
                    byteCount: 78_968,
                    sha256: "2612ab715223843b3dec0742737bc85f50914ca1484ade45955f99b4e012f2bb",
                    format: "json"
                ),
                LocalASRArtifact(
                    filename: "preprocessor_config.json",
                    role: .config,
                    byteCount: 330,
                    sha256: "45e120a4eda2c20c5d7f2ea9354e63536bf35e27aa573fb7cdf78017b378770d",
                    format: "json"
                ),
                LocalASRArtifact(
                    filename: "tokenizer_config.json",
                    role: .tokenizer,
                    byteCount: 12_487,
                    sha256: "4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c",
                    format: "json"
                ),
                LocalASRArtifact(
                    filename: "vocab.json",
                    role: .tokenizer,
                    byteCount: 2_776_833,
                    sha256: "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910",
                    format: "json"
                ),
            ],
            supportedLanguages: [
                "zh", "en", "yue", "ar", "de", "fr", "es", "pt", "id", "it", "ko", "ru",
                "th", "vi", "ja", "tr", "hi", "ms", "nl", "sv", "da", "fi", "pl", "cs",
                "fil", "fa", "el", "hu", "mk", "ro",
            ],
            supportsHindi: true,
            hinglishStatus: .unverified,
            requiredRuntime: .mlxQwen3ASR,
            runtimeExecutableNames: ["mlx-qwen3-asr"],
            requiresAppleSilicon: true,
            executesRemoteRepoCode: false,
            languageSummary: "30 languages incl. English & Hindi + 22 Chinese dialects (Hinglish unverified)",
            notes: "Larger Qwen3-ASR MLX 4-bit variant (Apache 2.0). Includes pinned config, tokenizer, and weights."
        ),
    ]

    public static var candidates: [LocalASRCandidate] {
        nonWhisperCandidates
    }

    public static func candidate(id: String) -> LocalASRCandidate? {
        nonWhisperCandidates.first { $0.id == id }
    }

    public static func candidates(family: LocalASRFamily) -> [LocalASRCandidate] {
        nonWhisperCandidates.filter { $0.family == family }
    }

    package static func candidates(supporting language: VoiceLanguage) -> [LocalASRCandidate] {
        nonWhisperCandidates.filter { $0.supports(language) }
    }
}
