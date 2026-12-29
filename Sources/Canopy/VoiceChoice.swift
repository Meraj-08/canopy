import CanopyBrainClient
import CanopySpeech
import SwiftUI

extension VoiceRoute {
    var modelTitle: String { WhisperModel(rawValue: modelID)?.title ?? "Unknown Whisper model" }
}

@MainActor
final class VoiceChoice: ObservableObject {
    static let key = "canopy.voice.selection.v1"
    static let microphoneKey = "canopy.voice.microphone.uid.v1"
    static let microphoneNameKey = "canopy.voice.microphone.name.v1"
    @Published private(set) var selection: VoiceSelection
    @Published private(set) var status = ""
    @Published private(set) var busy = false
    @Published private(set) var preparing: WhisperModel?
    @Published private(set) var installed: Set<WhisperModel> = []
    @Published private(set) var lease: WhisperBaseLease?
    @Published private(set) var availableMicrophones: [VoiceInputDevice] = []
    @Published private(set) var selectedMicrophoneUID: String?
    @Published private(set) var selectedMicrophoneName: String?
    @Published private(set) var microphoneStatusMessage = ""
    var beforeChange: () -> Void = {}
    private let defaults: UserDefaults
    private let stores: [WhisperModel: WhisperBaseStore]
    private let environment: [String: String]
    private let listMicrophones: @MainActor () -> [VoiceInputDevice]
    let captureUsesSelectedMicrophone: Bool
    private var job: Task<Void, Never>?
    private var operation = UUID()
    let helper: URL?

    init(defaults: UserDefaults, stores: [WhisperModel: WhisperBaseStore] = [:],
         environment: [String: String] = ProcessInfo.processInfo.environment,
         helper: URL? = BrainProcessManager.whisperSelfTestFixture() == nil ? nil : BrainProcessManager.whisperHelper(),
         listMicrophones: @escaping @MainActor () -> [VoiceInputDevice] = VoiceInputDeviceMonitor.availableInputDevices,
         captureUsesSelectedMicrophone: Bool = true) {
        self.defaults = defaults
        self.stores = Dictionary(uniqueKeysWithValues: WhisperModel.allCases.map {
            ($0, stores[$0] ?? WhisperBaseStore(model: $0))
        })
        self.environment = environment
        self.helper = helper
        self.listMicrophones = listMicrophones
        self.captureUsesSelectedMicrophone = captureUsesSelectedMicrophone
        self.selectedMicrophoneUID = captureUsesSelectedMicrophone ? defaults.string(forKey: Self.microphoneKey) : nil
        self.selectedMicrophoneName = captureUsesSelectedMicrophone ? defaults.string(forKey: Self.microphoneNameKey) : nil
        selection = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(VoiceSelection.self, from: $0) }
            ?? VoiceSelection(.typing, language: .english)
        refreshMicrophones()
        if selection.provider == .whisper, let model = selection.model, selection.revision == model.revision {
            prepare(model, download: false, restoring: true)
        }
    }

    var showsMicrophoneChoice: Bool { captureUsesSelectedMicrophone }

    var selectedMicrophoneMissing: Bool {
        guard let uid = selectedMicrophoneUID else { return false }
        return !availableMicrophones.contains(where: { $0.id == uid })
    }

    var activeMicrophoneTitle: String {
        guard let uid = selectedMicrophoneUID else { return "System default" }
        if let match = availableMicrophones.first(where: { $0.id == uid }) {
            return match.name
        }
        return "\(selectedMicrophoneName ?? "Saved microphone") (Unavailable)"
    }

    func refreshMicrophones() {
        availableMicrophones = listMicrophones()
        if let uid = selectedMicrophoneUID,
           let match = availableMicrophones.first(where: { $0.id == uid }) {
            selectedMicrophoneName = match.name
            defaults.set(match.name, forKey: Self.microphoneNameKey)
            microphoneStatusMessage = ""
        } else if selectedMicrophoneUID != nil {
            let label = selectedMicrophoneName ?? "Selected microphone"
            microphoneStatusMessage = "Saved microphone \"\(label)\" is unavailable. Connect it or choose another."
        } else if availableMicrophones.isEmpty {
            microphoneStatusMessage = "No microphone available. Connect a microphone or keep typing."
        } else {
            microphoneStatusMessage = ""
        }
    }

    func selectMicrophone(_ uid: String?) {
        guard captureUsesSelectedMicrophone else { return }
        if let uid {
            selectedMicrophoneUID = uid
            defaults.set(uid, forKey: Self.microphoneKey)
            if let match = availableMicrophones.first(where: { $0.id == uid }) {
                selectedMicrophoneName = match.name
                defaults.set(match.name, forKey: Self.microphoneNameKey)
            }
        } else {
            selectedMicrophoneUID = nil
            selectedMicrophoneName = nil
            defaults.removeObject(forKey: Self.microphoneKey)
            defaults.removeObject(forKey: Self.microphoneNameKey)
        }
        refreshMicrophones()
    }

    var selectionLabel: String {
        switch selection.provider {
        case .typing: return "Voice off · Typing"
        case .apple: return "Selected · Apple Speech · Review only · \(selection.language.name)"
        case .whisper:
            let pin = selection.revision?.prefix(8) ?? ""
            return "Selected · \(selection.model?.title ?? "Unknown Whisper model") · \(pin) · \(selection.language.name)"
        }
    }

    var managedModelPath: String? {
        guard liveRoute() != nil else { return nil }
        return lease?.url.path
    }

    func permitted(_ provider: VoiceSelection.Provider, model: WhisperModel = .base) -> Bool {
        let candidate = VoiceSelection(provider, language: selection.language, model: model)
        let managed = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Canopy/SpeechModels/\(model.filename)")
        return !candidate.conflict(environment: environment, helper: helper, model: managed)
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
        guard helper != nil, let lease, lease.isCurrent, lease.id == selection.modelID, lease.revision == VoiceRoute.revision else { return nil }
        return lease.revision
    }

    func liveRoute(recording: UUID = UUID()) -> VoiceRoute? {
        guard let model = selection.model, !conflict, selection.available(continuous: true, appleOnDevice: false,
                                             verifiedRevision: verifiedRevision) else { return nil }
        return VoiceRoute(selection: selection.id, recording: recording, language: selection.language.whisperCode, modelID: model.id)
    }

    func choose(_ provider: VoiceSelection.Provider, language: VoiceLanguage) {
        if provider == .apple && !language.onDevice {
            status = "Apple Speech is unavailable for this language. Choose typing or Whisper first."
            return
        }
        if provider == .whisper && verifiedRevision == nil { return }
        commit(VoiceSelection(provider, language: language, revision: provider == .whisper ? verifiedRevision : nil,
                              model: selection.model ?? .base),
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
        status = switch next.provider {
        case .typing: "Typing selected."
        case .apple: "Apple Speech selected. Use the panel mic to dictate a draft."
        case .whisper: "Whisper verified. Turn on Live microphone in the leaf menu or dictate a draft with the panel mic."
        }
    }

    func inspect() async {
        guard !busy else { return }
        let token = operation
        for model in WhisperModel.allCases {
            guard !Task.isCancelled, token == operation, let store = stores[model] else { return }
            let present = await store.hasManagedCopy()
            guard token == operation else { return }
            if present { installed.insert(model) } else { installed.remove(model) }
        }
    }

    func prepare(_ model: WhisperModel = .base, download: Bool, restoring: Bool = false, importing source: URL? = nil) {
        if source != nil && (model != .base || download || restoring) { return }
        guard !busy, helper != nil, let store = stores[model] else { return }
        guard permitted(.whisper, model: model) else {
            status = "Launch speech settings conflict with \(model.title). Check CANOPY_STT and Whisper overrides."
            return
        }
        // A deleted managed file can leave its stale lease holding the directory read lock.
        if let lease, lease.id == model.id, !lease.isCurrent { self.lease = nil }
        let saved = selection
        let token = UUID()
        operation = token
        busy = true
        preparing = model
        status = source == nil ? "Checking \(model.title)…" : "Copying Whisper Base…"
        job = Task { [weak self, store] in
            defer { self?.finish(token) }
            do {
                let report: @Sendable (WhisperBaseProgress) -> Void = { [weak self] progress in
                    Task { @MainActor in self?.update(progress, token: token, selectionID: saved.id) }
                }
                let candidate: WhisperBaseLease
                if let source {
                    candidate = try await store.importBase(from: source, progress: report)
                } else {
                    candidate = try await store.prepare(allowDownload: download, progress: report)
                }
                guard let self, operation == token, !Task.isCancelled else { return }
                installed.insert(model)
                guard selection.id == saved.id else {
                    status = "\(model.title) installed. Your newer choice is unchanged."
                    return
                }
                guard candidate.id == model.id, candidate.revision == VoiceRoute.revision,
                      candidate.isCurrent else { throw WhisperBaseError.integrity }
                if restoring {
                    guard saved.model == model, saved.available(continuous: true, appleOnDevice: false, verifiedRevision: candidate.revision),
                          !saved.conflict(environment: environment, helper: helper, model: candidate.url)
                    else { throw WhisperBaseError.integrity }
                    lease = candidate
                    status = "\(model.title) is verified. Turn on Live microphone in the leaf menu or dictate a draft with the panel mic."
                } else {
                    commit(VoiceSelection(.whisper, language: saved.language, revision: candidate.revision, model: model), candidate: candidate)
                }
            } catch {
                guard let self, operation == token, selection.id == saved.id else { return }
                if error as? WhisperBaseError == .missingModel {
                    installed.remove(model)
                    status = model == .base
                        ? "Whisper Base is missing. Import a local file or choose Download and use."
                        : "\(model.title) is missing. Choose Download and use to install it."
                    return
                }
                if error as? WhisperBaseError == .alreadyInstalled { installed.insert(model) }
                status = error.localizedDescription + (saved.provider == .typing || restoring
                    ? " Voice setup is incomplete. You can keep typing." : " Your previous choice is unchanged.")
            }
        }
    }

    private func update(_ progress: WhisperBaseProgress, token: UUID, selectionID: UUID) {
        guard busy, operation == token, selection.id == selectionID else { return }
        guard let model = preparing else { return }
        switch progress {
        case let .downloading(bytes, total):
            status = "Downloading \(model.title) · \(bytes / 1_000_000) MB of \((total + 999_999) / 1_000_000) MB"
        case .verifying: status = "Verifying \(model.title)…"
        case .testingModel: status = "Testing \(model.title) offline…"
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
        preparing = nil
        job = nil
    }

    func remove(_ model: WhisperModel) async {
        guard !busy, selection.model != model, lease?.id != model.id, let store = stores[model] else { return }
        busy = true
        operation = UUID()
        defer { busy = false }
        do {
            try await store.remove()
            installed.remove(model)
            status = "\(model.title) removed."
        } catch { status = error.localizedDescription }
    }
}

struct VoiceOptions: View {
    @ObservedObject var choice: VoiceChoice
    var compact = false
    var continuous = false
    var showCatalog = false
    var keepTyping: () -> Void = {}
    @KitState private var pendingModel: WhisperModel?
    @KitState private var expanded = false

    var body: some View {
        let language = choice.selection.language
        let models = WhisperModel.allCases.filter { choice.permitted(.whisper, model: $0) }
        let selected = choice.preparing ?? pendingModel ?? choice.selection.model
        VStack(alignment: .leading, spacing: 6) {
            if choice.conflict || (models.isEmpty && !choice.permitted(.apple)) {
                Text("Speech launch overrides conflict with this choice. Voice is blocked.")
            }
            if choice.liveRoute() != nil, let model = choice.selection.model {
                Text("\(model.title) · Local · \(VoiceRoute.revision.prefix(8)) · \(language.name)")
            } else if choice.selection.provider == .apple && choice.reviewed != nil {
                Text("Apple Speech · On device · Reviewed only · \(language.name)")
            } else if choice.selection.provider == .whisper && !choice.busy {
                Text("\(choice.selection.model?.title ?? "Saved voice") unavailable. Verify it again or keep typing.")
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
                if choice.showsMicrophoneChoice {
                    Picker("Microphone", selection: Binding(
                        get: { choice.selectedMicrophoneUID },
                        set: { choice.selectMicrophone($0) }
                    )) {
                        Text("System default").tag(String?.none)
                        ForEach(choice.availableMicrophones) { device in
                            Text(device.name).tag(Optional(device.id))
                        }
                    }
                    if !choice.microphoneStatusMessage.isEmpty {
                        Text(choice.microphoneStatusMessage).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !continuous && choice.selection.provider != .apple && choice.permitted(.apple) && language.onDevice {
                    Button("Use Apple Speech for review") { choice.choose(.apple, language: language) }
                }
                if choice.helper != nil, let model = models.first(where: { $0 == selected }) ?? models.first {
                    Picker("Local model", selection: Binding(get: { model }, set: { pendingModel = $0 })) {
                        ForEach(models) { item in
                            Text("\(item.title) · \(ByteCountFormatter.string(fromByteCount: item.byteCount, countStyle: .file))").tag(item)
                        }
                    }
                    .disabled(choice.busy)
                    if choice.busy {
                        if choice.preparing != nil { Button("Cancel preparation") { choice.cancel() } }
                    } else if choice.liveRoute()?.modelID != model.id {
                        let present = choice.installed.contains(model)
                        if !present && compact {
                            Text("Download from Hugging Face. No audio is sent.").fixedSize(horizontal: false, vertical: true)
                        }
                        Button(present ? "Verify and use \(model.title)" : "Download and use \(model.title)") {
                            choice.prepare(model, download: !present)
                        }
                    }
                    if !compact {
                        Text("\(model.byteCount.formatted()) bytes · MIT · Multilingual whisper.cpp · \(model.revision.prefix(8))")
                        Text("Downloads contact Hugging Face without audio. Each model is tested locally before use.")
                        if let lease = choice.lease, lease.id == model.id, lease.isCurrent {
                            Text("Verified \(lease.verifiedAt.formatted())")
                        } else if choice.installed.contains(model) {
                            Text("Managed copy on disk")
                            if choice.selection.model != model && !choice.busy {
                                Button("Remove \(model.title)", role: .destructive) { Task { await choice.remove(model) } }
                            }
                        }
                    }
                } else if choice.helper == nil && (!compact || continuous) {
                    Text("The bundled Whisper helper or test audio is missing. You can keep typing.")
                }
                if showCatalog {
                    DisclosureGroup("Other local models · unavailable", isExpanded: $expanded) {
                        ForEach(LocalASRCatalog.candidates, id: \.id) { item in
                            Text("\(item.title) · \(item.availability)").fixedSize(horizontal: false, vertical: true)
                        }
                    }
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
        .task(id: choice.busy) { await choice.inspect() }
        .onChange(of: choice.selection.model) { _, _ in pendingModel = nil }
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
