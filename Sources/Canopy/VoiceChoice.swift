import CanopyBrainClient
import CanopySpeech
import SwiftUI

@MainActor
final class VoiceChoice: ObservableObject {
    static let key = "canopy.voice.selection.v1"
    @Published private(set) var selection: VoiceSelection
    @Published private(set) var status = ""
    @Published private(set) var busy = false
    @Published private(set) var installedBytes: Int64?
    @Published private(set) var lease: WhisperBaseLease?
    var beforeChange: () -> Void = {}
    private let defaults: UserDefaults
    private let store: WhisperBaseStore
    private let environment: [String: String]
    private var job: Task<Void, Never>?
    private var operation = UUID()
    let helper: URL?

    init(defaults: UserDefaults, store: WhisperBaseStore = WhisperBaseStore(),
         environment: [String: String] = ProcessInfo.processInfo.environment,
         helper: URL? = BrainProcessManager.whisperSelfTestFixture() == nil ? nil : BrainProcessManager.whisperHelper()) {
        self.defaults = defaults
        self.store = store
        self.environment = environment
        self.helper = helper
        selection = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(VoiceSelection.self, from: $0) }
            ?? VoiceSelection(.typing, language: .english)
        if selection.provider == .whisper {
            prepare(download: false, restoring: true)
        }
    }

    var selectionLabel: String {
        switch selection.provider {
        case .typing: return "Voice off · Typing"
        case .apple: return "Selected · Apple Speech · Review only · \(selection.language.name)"
        case .whisper:
            let pin = selection.revision?.prefix(8) ?? ""
            return "Selected · Whisper Base · \(pin) · \(selection.language.name)"
        }
    }

    var managedModelPath: String? {
        guard liveRoute() != nil else { return nil }
        return lease?.url.path
    }

    func permitted(_ provider: VoiceSelection.Provider) -> Bool {
        let candidate = VoiceSelection(provider, language: selection.language)
        let managed = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Canopy/SpeechModels/ggml-base.bin")
        return !candidate.conflict(environment: environment, helper: helper, model: lease?.url ?? managed)
    }

    var conflict: Bool {
        selection.conflict(environment: environment, helper: helper, model: lease?.url)
    }

    var reviewed: ReviewedRoute? {
        guard !conflict, selection.available(continuous: false,
            appleOnDevice: selection.provider == .apple && selection.language.onDevice,
            verifiedRevision: verifiedRevision) else { return nil }
        return ReviewedRoute(selection: selection, helper: helper, model: lease?.url)
    }

    private var verifiedRevision: String? {
        guard helper != nil, let lease, lease.isCurrent, lease.revision == VoiceRoute.revision else { return nil }
        return lease.revision
    }

    func liveRoute(recording: UUID = UUID()) -> VoiceRoute? {
        guard !conflict, selection.available(continuous: true, appleOnDevice: false,
                                             verifiedRevision: verifiedRevision) else { return nil }
        return VoiceRoute(selection: selection.id, recording: recording, language: selection.language.whisperCode)
    }

    func choose(_ provider: VoiceSelection.Provider, language: VoiceLanguage) {
        if provider == .apple && !language.onDevice {
            status = "Apple Speech is unavailable for this language. Choose typing or Whisper first."
            return
        }
        if provider == .whisper && verifiedRevision == nil { return }
        commit(VoiceSelection(provider, language: language, revision: provider == .whisper ? verifiedRevision : nil),
               candidate: provider == .whisper ? lease : nil)
    }

    private func commit(_ next: VoiceSelection, candidate: WhisperBaseLease?) {
        guard !next.conflict(environment: environment, helper: helper, model: candidate?.url) else {
            status = "Launch speech settings conflict with this choice. Check CANOPY_STT and Whisper overrides."
            return
        }
        guard let data = try? JSONEncoder().encode(next) else { return }
        beforeChange()
        defaults.set(data, forKey: Self.key)
        selection = next
        lease = candidate
        status = next.provider == .typing ? "Typing selected." : "Ready. Click the mic to start."
    }

    func inspect() async {
        guard !busy, lease == nil else { return }
        let token = operation
        let installed = try? await store.installed()
        guard token == operation else { return }
        installedBytes = installed?.byteCount
    }

    func prepare(download: Bool, restoring: Bool = false) {
        guard !busy, helper != nil else { return }
        guard permitted(.whisper) else {
            status = "Launch speech settings conflict with Whisper Base. Check CANOPY_STT and Whisper overrides."
            return
        }
        let saved = selection
        let token = UUID()
        operation = token
        busy = true
        status = "Checking Whisper Base…"
        job = Task { [weak self, store] in
            defer { self?.finish(token) }
            do {
                let candidate = try await store.prepare(allowDownload: download) { [weak self] progress in
                    Task { @MainActor in self?.update(progress, token: token, selectionID: saved.id) }
                }
                guard let self, operation == token, !Task.isCancelled else { return }
                installedBytes = candidate.byteCount
                guard selection.id == saved.id else {
                    status = "Whisper Base installed. Your newer choice is unchanged."
                    return
                }
                guard candidate.id == "whisper-base", candidate.revision == VoiceRoute.revision,
                      candidate.isCurrent else { throw WhisperBaseError.integrity }
                if restoring {
                    guard saved.available(continuous: true, appleOnDevice: false, verifiedRevision: candidate.revision),
                          !saved.conflict(environment: environment, helper: helper, model: candidate.url)
                    else { throw WhisperBaseError.integrity }
                    lease = candidate
                    status = "Whisper Base is ready. Click the mic to start."
                } else {
                    commit(VoiceSelection(.whisper, language: saved.language, revision: candidate.revision), candidate: candidate)
                }
            } catch {
                guard let self, operation == token, selection.id == saved.id else { return }
                status = error.localizedDescription + (saved.provider == .typing || restoring
                    ? " Voice setup is incomplete. You can keep typing." : " Your previous choice is unchanged.")
            }
        }
    }

    private func update(_ progress: WhisperBaseProgress, token: UUID, selectionID: UUID) {
        guard busy, operation == token, selection.id == selectionID else { return }
        switch progress {
        case let .downloading(bytes, total):
            status = "Downloading · \(bytes / 1_000_000) MB of \((total + 999_999) / 1_000_000) MB"
        case .verifying: status = "Verifying…"
        case .testingModel: status = "Testing model offline…"
        case .ready: break // The returned lease is the load acknowledgement.
        }
    }

    func cancel() {
        guard job != nil else { return }
        job?.cancel()
        finish(operation)
        status = "Cancelled. Your previous choice is unchanged."
    }

    private func finish(_ token: UUID) {
        guard operation == token else { return }
        operation = UUID()
        busy = false
        job = nil
    }

    func remove() async {
        guard !busy, selection.provider != .whisper, lease == nil else { return }
        busy = true
        operation = UUID()
        defer { busy = false }
        do {
            try await store.remove()
            installedBytes = nil
            status = "Managed copy removed."
        } catch { status = error.localizedDescription }
    }
}

struct VoiceOptions: View {
    @ObservedObject var choice: VoiceChoice
    var compact = false
    var continuous = false
    var keepTyping: () -> Void = {}

    var body: some View {
        let language = choice.selection.language
        VStack(alignment: .leading, spacing: 6) {
            if choice.conflict || (!choice.permitted(.whisper) && !choice.permitted(.apple)) {
                Text("Speech launch overrides conflict with this choice. Voice is blocked.")
            }
            if choice.liveRoute() != nil {
                Text("Whisper Base · Local · \(VoiceRoute.revision.prefix(8)) · \(language.name)")
            } else if choice.selection.provider == .apple && choice.reviewed != nil {
                Text("Apple Speech · On device · Reviewed only · \(language.name)")
            } else if choice.selection.provider == .whisper && !choice.busy {
                Text("Whisper Base unavailable. Verify it again or keep typing.")
            }
            if !choice.status.isEmpty && (choice.busy || choice.lease?.isCurrent != false) {
                Text(choice.status).fixedSize(horizontal: false, vertical: true)
            }
            if !compact || (continuous ? choice.liveRoute() == nil : choice.reviewed == nil) {
                Picker("Language", selection: Binding(get: { language }, set: { next in
                    let provider = choice.selection.provider
                    choice.choose(provider, language: next)
                })) {
                    ForEach(VoiceLanguage.allCases, id: \.self) { Text($0.name).tag($0) }
                }
                if !continuous && choice.selection.provider != .apple && choice.permitted(.apple) && language.onDevice {
                    Button("Use Apple Speech for review") { choice.choose(.apple, language: language) }
                }
                if let bytes = choice.installedBytes {
                    Text("Whisper Base · \(bytes.formatted()) bytes on disk")
                }
                if choice.helper != nil && choice.permitted(.whisper) {
                    if choice.busy {
                        Button("Cancel preparation") { choice.cancel() }
                    } else if choice.liveRoute() == nil {
                        Button(choice.installedBytes == nil ? "Download and use Whisper Base · 148 MB" : "Use installed Whisper Base") {
                            choice.prepare(download: choice.installedBytes == nil)
                        }
                    }
                    if !compact {
                        Text("English, Hindi and mixed commands. Downloads contact Hugging Face without audio.")
                        if let lease = choice.lease {
                            Text("Last verified \(lease.verifiedAt.formatted())")
                        }
                    }
                } else if choice.helper == nil && (!compact || continuous) {
                    Text("The bundled Whisper helper or test audio is missing. You can keep typing.")
                }
                if !compact && !choice.busy && choice.installedBytes != nil && choice.selection.provider != .whisper {
                    Button("Remove managed copy", role: .destructive) { Task { await choice.remove() } }
                }
                Button("Keep typing") {
                    choice.choose(.typing, language: language)
                    keepTyping()
                }
                Text("Audio stays on this Mac. Your planner can receive submitted text and separately shared screen context. Replies are written.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.caption)
        .task { await choice.inspect() }
    }
}

struct ReviewedInput: View {
    @ObservedObject var choice: VoiceChoice
    @ObservedObject var voice: VoiceSession
    let beforeRecording: @MainActor () -> Void
    let canRecord: @MainActor () -> Bool
    let keepTyping: () -> Void
    let onCommand: @MainActor (String) -> Void

    var body: some View {
        VoiceOptions(choice: choice, compact: true, keepTyping: keepTyping)
        if voice.isActive || choice.reviewed != nil {
            VoiceControls(session: voice, beforeRecording: beforeRecording, canRecord: canRecord, onCommand: onCommand)
        }
    }
}
