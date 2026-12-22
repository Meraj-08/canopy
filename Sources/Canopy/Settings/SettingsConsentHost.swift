import CanopyBrainClient
import SwiftUI

/// The window owner supplies the rest of Settings and the independent
/// fixed-check approval. Rebuild the projection on selection/privacy changes.
@MainActor
final class SettingsConsentHost {
    private let session: LiveSessionController
    private(set) var pending: Task<Void, Never>?

    init(session: LiveSessionController) { self.session = session }

    deinit { pending?.cancel() }

    func dismiss() {
        pending?.cancel()
        pending = nil
    }

    func screen(content: Binding<SettingsContent>, send: @escaping (SettingsRequest) -> Void,
                saveKey: @escaping (String, String) -> Void,
                approval: @escaping (ModelRow) -> OnlineModelCheck?,
                completed: @escaping (Bool) -> Void) -> SettingsScreen {
        let projection = SettingsTextConsent(session: session)
        let revision = session.sharingRevision
        let selected = content.wrappedValue.active
        let binding = Binding<SettingsContent>(get: {
            var value = content.wrappedValue
            projection.project(into: &value)
            return value
        }, set: { [weak self] value in
            guard let self, revision == session.sharingRevision,
                  selected == content.wrappedValue.active, value.active == selected else { return }
            var updated = value
            var current = content.wrappedValue
            projection.project(into: &current)
            if current.shareText != updated.shareText { projection.applyPrivacy(&updated) }
            content.wrappedValue = updated
        })
        return SettingsScreen(content: binding, send: { [weak self] request in
            guard let self, revision == session.sharingRevision, selected == content.wrappedValue.active else { return }
            switch request {
            case .use, .localOnly, .removeKey, .clearKeys, .removePlan, .stopPlan, .alternative:
                dismiss()
            default: break
            }
            guard case .use(let row, _, let notice) = request, row.company != nil else {
                send(request)
                return
            }
            pending = Task { [weak self] in
                guard self != nil, !Task.isCancelled, selected == content.wrappedValue.active else { return }
                let accepted = try? await projection.use(request, in: content.wrappedValue, stillSelected: {
                    let current = content.wrappedValue
                    return current.active == selected && !current.localOnly && current.canChoose(row)
                        && current.creditNotices[row.id] == notice
                }, approval: { approval(row) })
                guard !Task.isCancelled else { return }
                completed(accepted == true)
            }
        }, saveKey: saveKey)
    }
}
