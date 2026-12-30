import CanopyBrainClient
import SwiftUI

@MainActor
struct ModelManagement {
    let connections: ModelConnections
    var session: LiveSessionController { connections.modelManagementSession }

    func mayChange(_ name: String) -> Bool {
        guard !session.isRunning, !connections.isChecking else { return false }
        let saved = session.preferences.effective
        let protected = saved.providerChain.split(separator: ",").map(String.init)
            + [saved.preferredPlannerModel, saved.plannerFallback].compactMap { $0 }
            + session.connectedProviders
        return !OllamaLibrary.protected(name, by: protected)
    }
}

private enum ModelManagementKey: EnvironmentKey {
    static let defaultValue: ModelManagement? = nil
}

extension EnvironmentValues {
    var modelManagement: ModelManagement? {
        get { self[ModelManagementKey.self] }
        set { self[ModelManagementKey.self] = newValue }
    }
}

struct LocalModelManagerView: View {
    @Environment(\.modelManagement) private var management

    var body: some View {
        if let management {
            DisclosureGroup("Manage local models") {
                LocalLibraryView(management: management, connections: management.connections)
            }
        }
    }
}

private struct LocalLibraryView: View {
    let management: ModelManagement
    @ObservedObject var connections: ModelConnections
    private let library = OllamaLibrary()
    @KitState private var query = ""
    @KitState private var sizes: [String: Int64]?
    @KitState private var loaded: Set<String>?
    @KitState private var job: Task<Void, Never>?
    @KitState private var pulling: String?
    @KitState private var fraction: Double?
    @KitState private var requested: String?
    @KitState private var removing: String?
    @KitState private var message = ""

    private var installed: [ModelConnections.Entry] {
        connections.entries.filter {
            $0.kind == .local && $0.selection != nil && matches($0.id + " " + $0.row.name)
        }
    }

    private func matches(_ text: String) -> Bool {
        query.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedCaseInsensitiveContains(String($0)) }
    }

    var body: some View {
        CardSection("Local models", footer: "Switching tests a fixed request first. Downloads ask Ollama to contact its registry.") {
            TextField("Search by model or runtime", text: $query)
            if installed.isEmpty { Text("No matching local chat models. Check your runtime and refresh.") }
            ForEach(installed) { entry in
                if let model = entry.selection { row(entry, model) }
            }
            if let sizes {
                ForEach(OllamaLibrary.catalog.keys.sorted(), id: \.self) { name in
                    if sizes[name] == nil && matches("Ollama " + name.replacingOccurrences(of: ":", with: " ")) {
                        SettingRow(name, detail: "Ollama · About " + size(OllamaLibrary.catalog[name])) {
                            Button("Download…") { requested = name }
                                .disabled(job != nil || !management.mayChange(name))
                        }
                    }
                }
            }
            if let pulling {
                SettingRow(pulling, detail: "Downloading layer with Ollama") {
                    if let fraction {
                        ProgressView(value: fraction).frame(width: 80)
                        Text(fraction, format: .percent.precision(.fractionLength(0)))
                    } else { ProgressView().controlSize(.small) }
                    Button("Cancel") { job?.cancel() }
                }
            }
            if sizes != nil && loaded == nil {
                SettingRow("Remove unavailable", detail: "Ollama couldn’t list loaded models.") {
                    Button("Retry") { refresh() }.disabled(job != nil || connections.isChecking)
                }
            }
            if !message.isEmpty { Text(message) }
            DisclosureGroup("Manage runtime") {
                Text(sizes == nil ? "Start Ollama on this Mac, then refresh." : "Ollama is running. Quit or restart it from its menu bar app.")
                Text("LM Studio · Load a model and start the local server on port 1234. Manage downloads and removal in LM Studio.")
                Text("vLLM · Only models served on port 8000 appear. Manage the server and its weights separately.")
            }
            Button("Refresh local models") { refresh() }.disabled(job != nil || connections.isChecking)
        }
        .task { await inspect() }
        .onDisappear { job?.cancel() }
        .onChange(of: management.session.plannerLocalOnly) { if pulling != nil { job?.cancel() } }
        .alert("Download \(requested ?? "model")?", isPresented: Binding(
            get: { requested != nil }, set: { if !$0 { requested = nil } }
        ), presenting: requested) { name in
            Button("Download") { download(name) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("Allow Ollama to contact its online registry for this download only. Your model and privacy settings stay unchanged.") }
        .alert("Remove \(removing ?? "model") from Ollama?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { name in
            Button("Remove", role: .destructive) { remove(name) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("Ollama will unload this model if needed, then delete it. Other apps will lose access too.") }
    }

    private func size(_ bytes: Int64?) -> String {
        guard let bytes, bytes > 0 else { return "Size unknown" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func row(_ entry: ModelConnections.Entry, _ model: PlannerModelSelection) -> some View {
        let name = model.modelID
        let ollama = model.routeID == "ollama"
        let selected = management.session.preferredPlannerModel == model
        let detail = ollama ? "Ollama · Installed · " + size(sizes?[name])
            : model.routeID == "lmstudio" ? "LM Studio · Loaded" : "vLLM · Served"
        return SettingRow(name, detail: detail) {
            if entry.row.state == .checking {
                Button("Cancel check") { connections.stopCheck() }
            } else {
                if selected { Text("Selected") }
                Button(selected ? "Check" : "Check and switch") {
                    connections.use(entry.id, agreed: false)
                }.disabled(!entry.canUse || connections.isChecking || job != nil)
                if ollama && sizes?[name] != nil && management.mayChange(name) {
                    if loaded?.contains(name) == true {
                        Button("Unload") { unload(name) }.disabled(job != nil)
                    }
                    Button("Remove", role: .destructive) { removing = name }.disabled(job != nil || loaded == nil)
                }
            }
        }
    }

    private func inspect() async {
        sizes = try? await library.inventory()
        loaded = try? await Set(library.inventory("ps").keys)
    }

    private func unload(_ name: String) {
        guard job == nil else { return }
        job = Task {
            do {
                try await library.unload(name) { management.mayChange(name) }
                message = "Unloaded \(name) from memory."
            } catch { message = error.localizedDescription }
            await inspect()
            job = nil
        }
    }

    private func refresh() {
        connections.look()
        job = Task {
            await inspect()
            job = nil
        }
    }

    private func download(_ name: String) {
        guard job == nil else { return }
        pulling = name
        fraction = nil
        message = ""
        job = Task {
            do {
                try await library.pull(name, allowed: {
                    management.mayChange(name) && pulling == name
                }) { value in
                    Task { @MainActor in if pulling == name { fraction = value } }
                }
                message = "Downloaded \(name). Check and switch when ready."
            } catch {
                message = Task.isCancelled ? "Download cancelled. Refresh before retrying." : error.localizedDescription
            }
            pulling = nil
            job = nil
            if !Task.isCancelled { refresh() }
        }
    }

    private func remove(_ name: String) {
        guard job == nil, loaded != nil else { return }
        job = Task {
            do {
                try await library.remove(name, unloadIfNeeded: true) { management.mayChange(name) }
                message = "Removed \(name)."
            } catch { message = error.localizedDescription }
            job = nil
            if !Task.isCancelled { refresh() }
        }
    }
}
