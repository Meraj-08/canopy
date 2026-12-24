import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

// MARK: - Open at login

private final class FakeLoginItemController: LoginItemControlling, @unchecked Sendable {
    var status: OpenAtLoginStatus
    var registerCalls = 0
    var unregisterCalls = 0
    var openSettingsCalls = 0
    var registerError: Error?
    var unregisterError: Error?
    var statusAfterRegister: OpenAtLoginStatus?

    init(status: OpenAtLoginStatus = .off) {
        self.status = status
    }

    func currentStatus() -> OpenAtLoginStatus { status }

    func register() throws {
        registerCalls += 1
        if let registerError { throw registerError }
        status = statusAfterRegister ?? .enabled
    }

    func unregister() throws {
        unregisterCalls += 1
        if let unregisterError { throw unregisterError }
        status = .off
    }

    func openLoginItemsSettings() {
        openSettingsCalls += 1
    }
}

private enum FakeLoginError: Error {
    case rejected
}

@MainActor
struct OpenAtLoginServiceTests {
    @Test func offByDefaultAndRefreshNeverMutatesRegistration() {
        let controller = FakeLoginItemController(status: .off)
        let service = OpenAtLoginService(controller: controller)
        #expect(service.status == .off)
        #expect(!service.status.isOn)
        service.refresh()
        #expect(controller.registerCalls == 0)
        #expect(controller.unregisterCalls == 0)
    }

    @Test func userClickEnablesAndDisablesLoginItem() {
        let controller = FakeLoginItemController(status: .off)
        let service = OpenAtLoginService(controller: controller)

        service.setEnabled(true)
        #expect(controller.registerCalls == 1)
        #expect(service.status == .enabled)
        #expect(service.status.isOn)
        #expect(service.errorMessage == nil)

        service.setEnabled(false)
        #expect(controller.unregisterCalls == 1)
        #expect(service.status == .off)
        #expect(!service.status.isOn)
        #expect(service.errorMessage == nil)
    }

    @Test func requiresApprovalStateAndSettingsAction() {
        let controller = FakeLoginItemController(status: .off)
        controller.statusAfterRegister = .requiresApproval
        let service = OpenAtLoginService(controller: controller)

        service.setEnabled(true)
        #expect(service.status == .requiresApproval)
        #expect(service.status.isOn)
        #expect(service.status.summary.contains("Login Items"))

        service.openSystemSettings()
        #expect(controller.openSettingsCalls == 1)
    }

    @Test func unavailableUnbundledAppRefusesWithoutCallingRegister() {
        let controller = FakeLoginItemController(status: .unavailable)
        let service = OpenAtLoginService(controller: controller)

        service.setEnabled(true)
        #expect(controller.registerCalls == 0)
        #expect(service.status == .unavailable)
        #expect(service.errorMessage?.contains("Nothing was changed") == true)
    }

    @Test func failedRegisterSurfacesPlainMessage() {
        let controller = FakeLoginItemController(status: .off)
        controller.registerError = FakeLoginError.rejected
        let service = OpenAtLoginService(controller: controller)

        service.setEnabled(true)
        #expect(service.status == .off)
        #expect(service.errorMessage?.contains("Nothing was changed") == true)
    }
}

// MARK: - Update check

private final class FakeUpdateTransport: UpdateCheckTransport, @unchecked Sendable {
    var requestedURLs: [URL] = []
    var result: Result<UpdateHTTPResponse, Error>

    init(result: Result<UpdateHTTPResponse, Error>) {
        self.result = result
    }

    func fetchLatestRelease(url: URL) async throws -> UpdateHTTPResponse {
        requestedURLs.append(url)
        return try result.get()
    }
}

@MainActor
struct UpdateCheckServiceTests {
    @Test func semanticVersionParsingAndOrdering() throws {
        let v01 = try #require(AppVersion("0.1"))
        let v02 = try #require(AppVersion("v0.2.0"))
        let v010 = try #require(AppVersion("0.10.0"))
        let v100Beta = try #require(AppVersion("1.0.0-beta.1"))
        let v100 = try #require(AppVersion("1.0.0"))

        #expect(v01 < v02)
        #expect(v02 < v010)
        #expect(v100Beta < v100)
        #expect(AppVersion("") == nil)
        #expect(AppVersion("not-a-version") == nil)
    }

    @Test func startsIdleAndNeverChecksAutomatically() {
        let transport = FakeUpdateTransport(result: .failure(URLError(.notConnectedToInternet)))
        var opened: [URL] = []
        let service = UpdateCheckService(
            currentVersionString: "0.1",
            transport: transport,
            openURL: { opened.append($0); return true }
        )
        #expect(service.state == .idle)
        #expect(transport.requestedURLs.isEmpty)
        #expect(opened.isEmpty)
    }

    @Test func newerReleaseIsReportedAndOpenedOnlyOnUserClick() async {
        let json = """
        {
          "tag_name": "v0.2.0",
          "name": "Canopy 0.2.0",
          "html_url": "https://github.com/Meraj-08/canopy/releases/tag/v0.2.0",
          "published_at": "2026-12-24T00:00:00Z",
          "draft": false,
          "prerelease": false
        }
        """
        let transport = FakeUpdateTransport(result: .success(UpdateHTTPResponse(statusCode: 200, body: Data(json.utf8))))
        var opened: [URL] = []
        let fixedNow = Date(timeIntervalSince1970: 1_798_000_000)
        let service = UpdateCheckService(
            currentVersionString: "0.1",
            transport: transport,
            openURL: { opened.append($0); return true },
            now: { fixedNow }
        )

        await service.checkForUpdates()
        #expect(transport.requestedURLs == [UpdateCheckService.latestReleaseAPIURL])
        #expect(opened.isEmpty)

        guard case .updateAvailable(let current, let release, let checkedAt) = service.state else {
            Issue.record("Expected updateAvailable, got \(service.state)")
            return
        }
        #expect(current.displayString == "0.1.0")
        #expect(release.version.displayString == "0.2.0")
        #expect(release.releasePageURL.absoluteString == "https://github.com/Meraj-08/canopy/releases/tag/v0.2.0")
        #expect(checkedAt == fixedNow)

        #expect(service.openReleasePage())
        #expect(opened == [release.releasePageURL])
    }

    @Test func equalOrOlderReleaseReportsUpToDate() async {
        let json = """
        {
          "tag_name": "v0.1.0",
          "name": "Canopy 0.1.0",
          "html_url": "https://github.com/Meraj-08/canopy/releases/tag/v0.1.0",
          "draft": false
        }
        """
        let transport = FakeUpdateTransport(result: .success(UpdateHTTPResponse(statusCode: 200, body: Data(json.utf8))))
        let service = UpdateCheckService(currentVersionString: "0.1", transport: transport, openURL: { _ in true })

        await service.checkForUpdates()
        guard case .upToDate(let current, _) = service.state else {
            Issue.record("Expected upToDate, got \(service.state)")
            return
        }
        #expect(current.displayString == "0.1.0")
    }

    @Test func rejectsUntrustedAndDirectDownloadReleaseURLs() async {
        for badURL in [
            "https://evil.example/download.dmg",
            "https://github.com/Meraj-08/canopy/releases/download/v0.2.0/Canopy.dmg",
            "https://github.com/Meraj-08/canopy/releases/latest/download/Canopy.dmg",
            "https://github.com/Meraj-08/canopy/releases/tag/v0.2.0/extra",
        ] {
            let json = """
            {
              "tag_name": "v9.9.9",
              "html_url": "\(badURL)",
              "draft": false
            }
            """
            let transport = FakeUpdateTransport(result: .success(UpdateHTTPResponse(statusCode: 200, body: Data(json.utf8))))
            var opened: [URL] = []
            let service = UpdateCheckService(
                currentVersionString: "0.1",
                transport: transport,
                openURL: { opened.append($0); return true }
            )

            await service.checkForUpdates()
            guard case .failed = service.state else {
                Issue.record("Expected failed state for URL \(badURL)")
                return
            }
            #expect(opened.isEmpty)
        }
    }

    @Test func handlesNoPublishedReleases404() async {
        let transport = FakeUpdateTransport(result: .success(UpdateHTTPResponse(statusCode: 404, body: Data())))
        let service = UpdateCheckService(currentVersionString: "0.1", transport: transport, openURL: { _ in true })

        await service.checkForUpdates()
        guard case .noReleasesYet = service.state else {
            Issue.record("Expected noReleasesYet, got \(service.state)")
            return
        }
    }
}

// MARK: - About & Help

struct AboutAndHelpContentTests {
    @Test func defaultContentListsSourceUnconfirmedItemsAndNoLicenseYet() {
        let content = AboutAndHelpContent.current()
        #expect(content.appName == "Canopy")
        #expect(content.sourceURL.absoluteString == "https://github.com/Meraj-08/canopy")
        #expect(content.canopyLicenseNotice == "No license chosen yet.")
        #expect(content.fontsSummary.contains("No custom or third-party fonts"))

        let noticeIDs = Set(content.thirdPartyNotices.map(\.id))
        #expect(noticeIDs == ["freefall", "whisper-cpp", "python-packages"])

        let unconfirmedIDs = Set(content.unconfirmedItems.map(\.id))
        #expect(unconfirmedIDs.contains("whisper-cpp-build"))
        #expect(unconfirmedIDs.contains("python-runtime-licenses"))
        #expect(unconfirmedIDs.contains("hindi-gbnf"))
        #expect(unconfirmedIDs.contains("canopy-license"))
        #expect(!content.helpTopics.isEmpty)
        #expect(!content.helpLinks.isEmpty)
        let stopTopic = try? #require(content.helpTopics.first { $0.id == "stop" })
        #expect(stopTopic?.details.contains { $0.contains("slow pointer movement does not") } == true)
    }

    @Test func readsBundledMetadataAndLicensesFromAppBundle() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("canopy-about-bundle-\(UUID().uuidString).app", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let contents = root.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        let pythonBin = resources.appendingPathComponent("python/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: pythonBin, withIntermediateDirectories: true)

        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>dev.canopy.TestCanopy</string>
            <key>CFBundleExecutable</key><string>Canopy</string>
            <key>CFBundleShortVersionString</key><string>0.4</string>
            <key>CFBundleVersion</key><string>42</string>
        </dict></plist>
        """
        try Data(plist.utf8).write(to: contents.appendingPathComponent("Info.plist"))
        let canopyBin = macOS.appendingPathComponent("Canopy")
        try Data("#!/bin/sh\n".utf8).write(to: canopyBin)
        let whisperBin = macOS.appendingPathComponent("whisper-cli")
        try Data("#!/bin/sh\n".utf8).write(to: whisperBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: canopyBin.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: whisperBin.path)

        try Data("MIT License - Freefall".utf8).write(to: resources.appendingPathComponent("Freefall-LICENSE.txt"))
        try Data("MIT License - whisper.cpp".utf8).write(to: resources.appendingPathComponent("whisper-license.txt"))

        let pyBin = pythonBin.appendingPathComponent("python3")
        try Data("#!/bin/sh\n".utf8).write(to: pyBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pyBin.path)

        let bundle = try #require(Bundle(url: root))
        let content = AboutAndHelpContent.current(bundle: bundle)

        #expect(content.versionDisplay == "0.4 (42)")
        let freefall = try #require(content.thirdPartyNotices.first { $0.id == "freefall" })
        #expect(freefall.bundledInCurrentApp)
        #expect(freefall.noticeText == "MIT License - Freefall")

        let whisper = try #require(content.thirdPartyNotices.first { $0.id == "whisper-cpp" })
        #expect(whisper.bundledInCurrentApp)
        #expect(whisper.status == .confirmed)
        #expect(whisper.noticeText == "MIT License - whisper.cpp")
        #expect(!content.unconfirmedItems.contains { $0.id == "whisper-cpp-build" })

        let python = try #require(content.thirdPartyNotices.first { $0.id == "python-packages" })
        #expect(python.bundledInCurrentApp)
        #expect(python.status == .unconfirmed)
    }
}

// MARK: - Removal & Footprint

@MainActor
struct DataRemovalServiceTests {
    private func withTempStores(
        _ body: (DataRemovalService, URL, URL, URL, InMemorySecretStore, InMemorySecretStore) throws -> Void
    ) throws {
        let root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("canopy-removal-test-\(UUID().uuidString)", isDirectory: true)
        let canopy = root.appendingPathComponent("Canopy", isDirectory: true)
        let conversations = canopy.appendingPathComponent("Conversations", isDirectory: true)
        let runHistory = canopy.appendingPathComponent("RunHistory", isDirectory: true)
        try FileManager.default.createDirectory(at: conversations, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: runHistory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("{}".utf8).write(to: conversations.appendingPathComponent("history.json"))
        try Data("{}".utf8).write(to: runHistory.appendingPathComponent("receipts.json"))

        let notesStore = InMemorySecretStore()
        try notesStore.setSecret(#"{"bundle":"com.apple.Notes","name":"Notes","notes":[]}"#, for: "app-notes-v1")

        let keysStore = InMemorySecretStore()
        try keysStore.setSecret("sk-test-openai", for: "OPENAI_API_KEY")
        try keysStore.setSecret("AIza-test-gemini", for: "GEMINI_API_KEY")

        let store = DataRemovalStore(
            anchorDirectory: root,
            conversationsDirectory: conversations,
            runHistoryDirectory: runHistory,
            notesStore: notesStore,
            apiKeysStore: keysStore
        )
        let service = DataRemovalService(store: store)
        try body(service, root, conversations, runHistory, notesStore, keysStore)
    }

    @Test func footprintListsExpectedPathsKeysAndPermissions() {
        #expect(CanopyFootprint.filesAndFolders.contains { $0.path.contains("Conversations/history.json") })
        #expect(CanopyFootprint.filesAndFolders.contains { $0.path.contains("RunHistory/receipts.json") })
        #expect(CanopyFootprint.filesAndFolders.contains { $0.path.contains("Library/Logs/Canopy/brain.log") })
        #expect(CanopyFootprint.settingsKeys.contains("canopy.localOnly"))
        #expect(CanopyFootprint.keychainItems.contains { $0.service == "com.canopy.brain.apikeys" })
        #expect(CanopyFootprint.keychainItems.contains { $0.service == "com.canopy.app-notes" })
        #expect(CanopyFootprint.macOSPermissions.contains { $0.name == "Accessibility" })
        #expect(CanopyFootprint.macOSPermissions.contains { $0.name == "Screen Recording" })
    }

    @Test func deletesHistoryNotesAndKeysSeparatelyBehindOwnConfirmations() throws {
        try withTempStores { service, _, conversations, runHistory, notesStore, keysStore in
            // Unrelated folders/files inside history directories must never be removed.
            let unrelatedDir = conversations.appendingPathComponent("KeepMe", isDirectory: true)
            let unrelatedFile = unrelatedDir.appendingPathComponent("note.txt")
            try FileManager.default.createDirectory(at: unrelatedDir, withIntermediateDirectories: true)
            try Data("keep".utf8).write(to: unrelatedFile)

            // 1. Delete history only
            let historyConfirm = service.requestDeletion(of: .history)
            #expect(historyConfirm.category == .history)
            let historyResult = try service.delete(.history, confirmation: historyConfirm)
            #expect(historyResult.removedItems == 2)
            #expect(!FileManager.default.fileExists(atPath: conversations.appendingPathComponent("history.json").path))
            #expect(!FileManager.default.fileExists(atPath: runHistory.appendingPathComponent("receipts.json").path))
            #expect(FileManager.default.fileExists(atPath: unrelatedFile.path))
            #expect(try notesStore.getSecret(for: "app-notes-v1") != nil)
            #expect(try keysStore.getSecret(for: "OPENAI_API_KEY") != nil)

            // 2. Delete notes only
            let notesConfirm = service.requestDeletion(of: .notes)
            let notesResult = try service.delete(.notes, confirmation: notesConfirm)
            #expect(notesResult.removedItems == 1)
            #expect(try notesStore.getSecret(for: "app-notes-v1") == nil)
            #expect(try keysStore.getSecret(for: "OPENAI_API_KEY") != nil)

            // 3. Delete keys only
            let keysConfirm = service.requestDeletion(of: .keys)
            let keysResult = try service.delete(.keys, confirmation: keysConfirm)
            #expect(keysResult.removedItems == 2)
            #expect(try keysStore.getSecret(for: "OPENAI_API_KEY") == nil)
            #expect(try keysStore.getSecret(for: "GEMINI_API_KEY") == nil)
        }
    }

    @Test func mismatchedCancelledReplacedOrReusedConfirmationDeletesNothing() throws {
        try withTempStores { service, _, conversations, _, notesStore, keysStore in
            let historyConfirm = service.requestDeletion(of: .history)

            #expect(throws: RemovalError.confirmationMismatch) {
                try service.delete(.notes, confirmation: historyConfirm)
            }
            #expect(try notesStore.getSecret(for: "app-notes-v1") != nil)
            #expect(FileManager.default.fileExists(atPath: conversations.appendingPathComponent("history.json").path))

            // Replacing a pending confirmation invalidates the previous token even after cancelling the replacement.
            let notesConfirm = service.requestDeletion(of: .notes)
            service.cancelPendingDeletion()
            #expect(service.pendingConfirmation == nil)
            #expect(throws: RemovalError.confirmationExpired) {
                try service.delete(.history, confirmation: historyConfirm)
            }
            #expect(throws: RemovalError.confirmationExpired) {
                try service.delete(.notes, confirmation: notesConfirm)
            }
            #expect(FileManager.default.fileExists(atPath: conversations.appendingPathComponent("history.json").path))
            #expect(try notesStore.getSecret(for: "app-notes-v1") != nil)

            // Single-use confirmation cannot be replayed
            let keysConfirm = service.requestDeletion(of: .keys)
            _ = try service.confirmPendingDeletion()
            #expect(try keysStore.getSecret(for: "OPENAI_API_KEY") == nil)
            #expect(throws: RemovalError.confirmationExpired) {
                try service.delete(.keys, confirmation: keysConfirm)
            }
        }
    }

    @Test func symlinkedOrWrongTypeHistoryDirectoryFailsWithoutDeletingFirstFolder() throws {
        // 1. Symlinked ancestor redirects nothing and leaves external files untouched.
        let root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("canopy-symlink-test-\(UUID().uuidString)", isDirectory: true)
        let outside = root.appendingPathComponent("Outside", isDirectory: true)
        let outsideFile = outside.appendingPathComponent("history.json")
        let canopyLink = root.appendingPathComponent("Canopy", isDirectory: false)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: outsideFile)
        try FileManager.default.createSymbolicLink(at: canopyLink, withDestinationURL: outside)
        defer { try? FileManager.default.removeItem(at: root) }

        let symlinkStore = DataRemovalStore(
            anchorDirectory: root,
            conversationsDirectory: canopyLink.appendingPathComponent("Conversations", isDirectory: true),
            runHistoryDirectory: canopyLink.appendingPathComponent("RunHistory", isDirectory: true),
            notesStore: InMemorySecretStore(),
            apiKeysStore: InMemorySecretStore()
        )
        let symlinkService = DataRemovalService(store: symlinkStore)
        let symlinkConfirm = symlinkService.requestDeletion(of: .history)
        #expect(throws: RemovalError.self) {
            try symlinkService.delete(.history, confirmation: symlinkConfirm)
        }
        #expect(FileManager.default.fileExists(atPath: outsideFile.path))

        // 2. Wrong-type second folder (regular file instead of directory) fails preflight before deleting first folder.
        try withTempStores { _, tempRoot, conversations, runHistory, notesStore, keysStore in
            try FileManager.default.removeItem(at: runHistory)
            try Data("not a directory".utf8).write(to: runHistory)
            let store = DataRemovalStore(
                anchorDirectory: tempRoot,
                conversationsDirectory: conversations,
                runHistoryDirectory: runHistory,
                notesStore: notesStore,
                apiKeysStore: keysStore
            )
            let badService = DataRemovalService(store: store)
            let confirm = badService.requestDeletion(of: .history)
            #expect(throws: RemovalError.self) {
                try badService.delete(.history, confirmation: confirm)
            }
            #expect(FileManager.default.fileExists(atPath: conversations.appendingPathComponent("history.json").path))
        }
    }
}
