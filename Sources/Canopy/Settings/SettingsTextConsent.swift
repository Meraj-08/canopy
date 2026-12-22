import CanopyBrainClient
import Foundation

/// A projection for one render. Row IDs are exact provider specs, never
/// company names. Rebuild after a selection, consent or privacy change.
@MainActor
struct SettingsTextConsent {
    private let session: LiveSessionController
    private let revision: UUID

    init(session: LiveSessionController) {
        self.session = session
        revision = session.sharingRevision
    }

    private func active(_ content: SettingsContent) -> ModelTextChoice? {
        guard revision == session.sharingRevision, !content.localOnly,
              let choice = session.activeTextChoice, content.active?.id == choice.model.providerSpec,
              content.active?.company == choice.company else { return nil }
        return choice
    }

    func project(into content: inout SettingsContent) {
        content.shareText = []
        if let choice = active(content), choice.sendNamesAndText { content.shareText = [choice.company] }
    }

    func applyPrivacy(_ content: inout SettingsContent) {
        if let choice = active(content) {
            let enabled = content.shareText.contains(choice.company)
            if enabled != choice.sendNamesAndText {
                session.setTaskText(enabled, for: choice, revision: revision)
            }
        }
        SettingsTextConsent(session: session).project(into: &content)
    }

    /// The host supplies a distinct, approved fixed-check grant after Use.
    func use(_ request: SettingsRequest, in content: SettingsContent,
             stillSelected: () -> Bool = { true },
             approval: () -> OnlineModelCheck?) async throws -> Bool {
        guard revision == session.sharingRevision, !content.localOnly,
              case .use(let row, let enabled, let notice) = request,
              content.canChoose(row), notice == content.creditNotices[row.id],
              let model = PlannerModelSelection(providerSpec: row.id), model.providerSpec == row.id,
              let company = row.company, session.canShareText(with: model),
              let choice = ModelTextChoice(model: model, company: company, sendNamesAndText: enabled)
        else { return false }
        if !enabled, let previous = session.activeTextChoice, previous.sendNamesAndText {
            session.setTaskText(false, for: previous, revision: revision)
        }
        let current = session.sharingRevision
        guard let check = approval() else { return false }
        let id = UUID()
        let proof = try await check.check(model, id: id, for: session)
        try Task.checkCancellation()
        return stillSelected() && proof.sessionID == id && proof.model == model && session.saveTextChoice(choice, revision: current)
    }
}
