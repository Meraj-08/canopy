import CanopyBrainClient
import SwiftUI

@MainActor
private final class PlannerPickerPresentation: ObservableObject {
    @Published var isPresented = false
    @Published var query = ""
    @Published var billingChoice: PlannerModelSelection?
}

struct PlannerModelPicker: View {
    @ObservedObject var session: LiveSessionController
    @ObservedObject private var modelCatalog: PlannerModelCatalog
    private var providerChain: String { session.preferences.value.providerChain }
    private var subscriptionCloud: Bool { session.preferences.value.subscriptionAllowCloud }
    private var integrationMode: String { session.preferences.value.integration }
    private var localOnly: Bool { session.plannerLocalOnly }
    @StateObject private var presentation = PlannerPickerPresentation()

    init(session: LiveSessionController) {
        self.session = session
        self.modelCatalog = session.plannerCatalog
    }

    private var providers: [PlannerCatalogProvider] {
        let presets = RouteCatalog.options(for: .planning).filter { !$0.providerSpec.isEmpty }
        let localSpecs = Set(presets.filter { !$0.isRemoteDestination }.map(\.providerSpec))
        var seen = Set<PlannerModelSelection>()
        let specs = providerChain.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            + presets.map(\.providerSpec)
        let choices = specs.compactMap { spec -> PlannerCatalogModel? in
            guard !localOnly || localSpecs.contains(spec),
                  let selection = PlannerModelSelection(providerSpec: spec),
                  PlannerModelCatalog.provider(for: selection.routeID) == nil,
                  seen.insert(selection).inserted else { return nil }
            let title = presets.first { $0.providerSpec == spec }?.displayName ?? spec
            return .init(selection: selection, title: title, isSelectable: true)
        }
        let local = choices.filter { localSpecs.contains($0.selection.providerSpec) }
        let other = choices.filter { !localSpecs.contains($0.selection.providerSpec) }
        return [
            .init(id: "local", title: "Local and offline models", isLocal: true, canSignIn: false, models: local),
            .init(id: "configured", title: "API and custom models", isLocal: false, canSignIn: false, models: other),
        ] + modelCatalog.providers
    }

    var body: some View {
        if integrationMode == BrainIntegrationMode.canopyUsesPlanner.rawValue {
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    presentation.query = ""
                    presentation.isPresented.toggle()
                } label: {
                    Label(session.plannerModelTitle, systemImage: "chevron.up.chevron.down")
                        .lineLimit(1)
                }
                .accessibilityLabel("Planner model")
                .accessibilityValue(session.plannerModelTitle)
                .popover(isPresented: $presentation.isPresented, arrowEdge: .bottom) {
                    catalog
                }
                if !session.hasPlannerModel {
                    Button("Connect a model in Settings") {
                        (NSApp.delegate as? CanopyAppDelegate)?.openSettings()
                    }
                }
                if let status = session.plannerModelStatus {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.updatesFrequently)
                }
            }
        }
    }

    private var catalog: some View {
        let query = presentation.query
        let matchingProviders = providers.filter { provider in
            guard !localOnly || provider.isLocal else { return false }
            return query.isEmpty || provider.title.localizedCaseInsensitiveContains(query)
                || provider.models.contains { $0.title.localizedCaseInsensitiveContains(query) }
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("Search models", text: $presentation.query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search models")
                Button {
                    Task { await session.refreshPlannerModels() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(modelCatalog.isRefreshing || localOnly)
            }
            if modelCatalog.isRefreshing {
                ProgressView("Refreshing models…")
                    .controlSize(.small)
            }
            if let status = session.plannerCatalogStatus {
                Text(status).font(.caption).accessibilityAddTraits(.updatesFrequently)
            }
            if session.canSelectPlannerModel && (session.isRunning || session.liveEnabled || session.pausedTask != nil) {
                Text("Changing models stops this task and window sharing. Review your last request in the conversation before sending it again.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !session.canSelectPlannerModel && (session.isRunning || session.liveEnabled) {
                Text("Model selection is unavailable while the current operation is in progress.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(matchingProviders) { provider in
                        let matches = provider.models.filter {
                            query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)
                                || provider.title.localizedCaseInsensitiveContains(query)
                        }
                        if !matches.isEmpty || provider.canSignIn || provider.unavailableReason != nil {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(provider.title).font(.headline).accessibilityAddTraits(.isHeader)
                                if (provider.canSignIn || provider.unavailableReason != nil), let status = modelCatalog.status(for: provider.id) {
                                    Text(status).font(.caption).accessibilityAddTraits(.updatesFrequently)
                                }
                                if provider.canSignIn && !localOnly {
                                    Button("Sign in to \(provider.title)") {
                                        Task { await session.signInToPlannerProvider(provider) }
                                    }
                                    .disabled(modelCatalog.isRefreshing || modelCatalog.loggingIn.contains(provider.id))
                                }
                                ForEach(matches) { model in
                                    let selected = session.isSelectedPlannerModel(model.selection)
                                    Button {
                                        session.selectPlannerModel(model.selection)
                                        presentation.isPresented = false
                                    } label: {
                                        HStack {
                                            Text(model.title)
                                            Spacer()
                                            if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityAddTraits(selected ? .isSelected : [])
                                    .disabled(!model.isSelectable || !session.canSelectPlannerModel(model.selection)
                                              || (provider.canSignIn && (!subscriptionCloud || modelCatalog.isRefreshing)))
                                    if model.allowsProviderManagedBilling && subscriptionCloud && !localOnly {
                                        Button("Use provider billing for \(model.title)…") {
                                            presentation.billingChoice = model.selection
                                        }
                                        .disabled(!session.canSelectPlannerModel(model.selection) || modelCatalog.isRefreshing)
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 300)
            if !query.isEmpty && matchingProviders.isEmpty {
                Text("No matching models").foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Button("Use configured route") {
                    session.selectPlannerModel(nil)
                    presentation.isPresented = false
                }
                .disabled(session.isRunning || session.liveEnabled || !session.canSelectPlannerModel || session.claudeSDKSelected)
                Spacer()
                if !localOnly && subscriptionCloud {
                    Menu {
                        Button("None") { session.selectPlannerFallback(nil) }
                        ForEach(modelCatalog.providers.flatMap(\.models).filter(\.isSelectable)) { model in
                            Button(model.selection.providerSpec) { session.selectPlannerFallback(model.selection) }
                        }
                    } label: {
                        Text(session.plannerFallback.map { "Quota fallback: \($0.providerSpec)" } ?? "Quota fallback: None")
                    }
                    .accessibilityLabel("Fallback model for included quota exhaustion")
                    .disabled(session.isRunning || session.liveEnabled || session.claudeSDKSelected)
                }
            }
            if session.claudeSDKSelected {
                Text(LiveSessionController.claudeSDKDisconnectMessage)
                    .font(.caption).foregroundStyle(.secondary)
            } else if !localOnly && !subscriptionCloud {
                Text("Enable subscription planner access in Settings to use signed-in models.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 370)
        .confirmationDialog("Allow provider-managed billing?", isPresented: Binding(
            get: { presentation.billingChoice != nil },
            set: { if !$0 { presentation.billingChoice = nil } }
        ), titleVisibility: .visible, presenting: presentation.billingChoice) { model in
            Button("Use provider billing") {
                session.selectPlannerModel(model, allowProviderManagedBilling: true)
                presentation.isPresented = false
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(CodexDevice.disclosure)
        }
        .task {
            if subscriptionCloud && modelCatalog.reports.isEmpty { await session.refreshPlannerModels() }
        }
    }
}
