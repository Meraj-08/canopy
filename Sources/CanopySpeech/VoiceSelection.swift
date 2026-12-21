import Foundation

package struct VoiceSelection: Codable, Equatable {
    package enum Provider: String, Codable { case typing, apple, whisper }
    package let version: Int
    package let id: UUID
    package let provider: Provider
    package let language: VoiceLanguage
    package let revision: String?
    package let modelID: String?
    package let destination: String

    package init(_ provider: Provider, language: VoiceLanguage, revision: String? = nil, model: WhisperModel = .base) {
        version = 1
        id = UUID()
        self.provider = provider
        self.language = language
        self.revision = revision
        modelID = provider == .whisper ? model.id : nil
        destination = "local"
    }

    package var model: WhisperModel? { modelID.flatMap(WhisperModel.init(rawValue:)) }

    package func conflict(environment: [String: String], helper: URL?, model: URL?) -> Bool {
        if provider == .typing { return false }
        // BrainProcessManager preserves overrides as supplied. A model override
        // suppresses bundled helper discovery, even for the managed model path.
        if environment["CANOPY_WHISPER_MODEL"] != nil && environment["CANOPY_WHISPER_BIN"] == nil {
            return true
        }
        let backend = environment["CANOPY_STT"]?.lowercased()
        if let backend, backend != "local" || provider != .whisper { return true }
        for (key, path) in [("CANOPY_WHISPER_MODEL", model), ("CANOPY_WHISPER_BIN", helper)] {
            if let override = environment[key], provider != .whisper || override != path?.path { return true }
        }
        return false
    }

    package func available(continuous: Bool, appleOnDevice: Bool, verifiedRevision: String?) -> Bool {
        guard version == 1, destination == "local" else { return false }
        switch provider {
        case .typing: return false
        case .apple: return !continuous && language != .hinglish && appleOnDevice && modelID == nil && revision == nil
        case .whisper: return model != nil && revision != nil && revision == verifiedRevision
        }
    }
}

package struct ReviewedRoute: Equatable {
    package let selection: VoiceSelection
    package let helper: URL?
    package let model: URL?

    package init(selection: VoiceSelection, helper: URL? = nil, model: URL? = nil) {
        self.selection = selection
        self.helper = helper
        self.model = model
    }
}
