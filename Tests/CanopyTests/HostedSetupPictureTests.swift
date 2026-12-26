import CanopyBrainClient
import Testing
@testable import Canopy

@MainActor
struct HostedSetupPictureTests {
    @Test func hostedSheets() throws {
        let server = try #require(CompatibleServer(baseURL: "http://127.0.0.1:9010/v1", model: "chat",
                                                  inputPerMillion: 1, outputPerMillion: 2))
        let options = KeySheet.standardCompanies + ["DeepSeek", CompatibleServerForm.label]
        try RenderSupport.pictures("server-form", of: CompatibleServerForm { _, _ in false })
        try RenderSupport.pictures("server-picker", of: KeySheet(company: nil, options: options) { _, _ in })
        for model in [HostedModel.deepSeekFlash, .compatible(server)] {
            let route = model.selection.routeID
            let row = ModelRow(id: model.selection.providerSpec, name: ModelIdentity(model.selection).name,
                               company: model.recipient, state: .keySaved)
            let choice = OnboardingChoice(row: row, kind: .key, charge: model.disclosure)
            try RenderSupport.pictures("\(route)-key", of: KeySheet(company: model.recipient) { _, _ in })
            try RenderSupport.pictures("\(route)-intro", of: OnboardingAgreement(choice: choice) { _ in })
            try RenderSupport.pictures("\(route)-settings", of: ModelAgreement(row: row, notice: model.disclosure,
                                                                               endsLocalOnly: true) { _, _ in })
        }
    }
}
