import CanopySpeech
import Testing
@testable import Canopy

@MainActor
struct WhisperSettingsTests {
    @Test func setupAnnouncesNetworkOrOfflineActionWithModelAndSize() {
        for model in WhisperModel.allCases {
            for download in [true, false] {
                let label = WhisperSetupLabel(model: model, size: "1.6 GB", download: download)
                let expected = download ? "Download and use" : "Verify and use"
                #expect(label.action == expected)
                #expect(label.accessibility == expected + " " + model.title + " (1.6 GB)")
            }
        }
    }

    @Test func importOnlyOfferedForMissingPermittedBaseWithHelper() {
        var state = SettingsContent(version: "", shortcuts: [], language: .india, whisperSize: "", keyCompanies: [])
        #expect(!state.canImportWhisperBase)
        state.permittedWhisper = [.base]
        #expect(state.canImportWhisperBase)
        state.whisperCopies = [.base]
        #expect(!state.canImportWhisperBase)
        state.whisperCopies = []
        state.whisperBusy = true
        #expect(!state.canImportWhisperBase)
        state.whisperBusy = false
        state.canDownloadWhisper = false
        #expect(!state.canImportWhisperBase)
    }

    @Test func explicitDownloadOnlyForTheChosenMissingModel() {
        var state = SettingsContent(version: "", shortcuts: [], language: .india, whisperSize: "", keyCompanies: [])
        state.permittedWhisper = [.base, .small]
        state.whisperCopies = [.base]
        guard case .prepareWhisper(.small, download: true)? = state.setupRequest(for: .small),
              case .prepareWhisper(.base, download: false)? = state.setupRequest(for: .base)
        else { Issue.record("Wrong model or download permission"); return }
        #expect(state.setupRequest(for: .turbo) == nil)
        state.activeWhisper = .base
        #expect(state.setupRequest(for: .base) == nil)
        state.whisperBusy = true
        #expect(state.setupRequest(for: .small) == nil)
        state.whisperBusy = false
        state.canDownloadWhisper = false
        #expect(state.setupRequest(for: .small) == nil)
    }
}
