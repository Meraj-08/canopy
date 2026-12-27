import CanopyBrainClient
import CanopyEngine
import Darwin
import Foundation
import os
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
    var beforeResponse: (@MainActor @Sendable () -> Void)?

    init(result: Result<UpdateHTTPResponse, Error>) {
        self.result = result
    }

    func fetchLatestRelease(url: URL) async throws -> UpdateHTTPResponse {
        requestedURLs.append(url)
        await beforeResponse?()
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

    private func feed(tag: String = "v1.10.0", prerelease: Bool = false, draft: Bool = false,
                      page: String? = nil, files: [String] = ["SHA256SUMS", "Canopy-1.10.0-universal.dmg"]) -> FakeUpdateTransport {
        let assets = files.map { name in
            """
            {"name":"\(name)","browser_download_url":"https://github.com/Meraj-08/canopy/releases/download/\(tag)/\(name)"}
            """
        }.joined(separator: ",")
        let json = """
        {"tag_name":"\(tag)","draft":\(draft),"prerelease":\(prerelease),
         "html_url":"https://github.com/Meraj-08/canopy/releases/tag/\(page ?? tag)","assets":[\(assets)]}
        """
        return FakeUpdateTransport(result: .success(UpdateHTTPResponse(statusCode: 200, body: Data(json.utf8))))
    }

    @Test func onlyAuthenticatedInstallerBytesArePassedToTheShell() throws {
        let helper = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: helper) }
        let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        try Data("abc".utf8).write(to: helper)
        #expect(try UpdateInstaller.verifiedScript(at: helper, digest: digest) == "abc")
        try Data("changed".utf8).write(to: helper)
        #expect(throws: CocoaError.self) { try UpdateInstaller.verifiedScript(at: helper, digest: digest) }
    }

    @Test func optedInChecksThrottleAcrossLaunchesAndInstallOnceOnQuit() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let transport = feed()
        var launches = [String]()
        var date = Date()
        var online = true
        func service(_ version: String = "1.9.0") -> UpdateCheckService {
            UpdateCheckService(currentVersionString: version, transport: transport, now: { date },
                               defaults: defaults, installer: UpdateInstaller { launches.append($0) },
                               networkAllowed: { online })
        }
        let first = service()
        await first.checkAutomaticallyIfDue()
        #expect(transport.requestedURLs.isEmpty)
        await first.checkForUpdates()
        first.installOnQuit()
        #expect(launches.isEmpty)
        first.setAutomaticUpdates(true)
        let app = service()
        #expect(app.automaticUpdates)
        online = false
        await app.checkAutomaticallyIfDue()
        #expect(transport.requestedURLs.count == 1)
        online = true
        await app.checkAutomaticallyIfDue()
        await app.checkAutomaticallyIfDue()
        await service().checkAutomaticallyIfDue()
        #expect(transport.requestedURLs.count == 2)
        online = false
        app.installOnQuit()
        online = true
        date.addTimeInterval(86_400)
        app.installOnQuit()
        #expect(launches.isEmpty)
        await app.checkAutomaticallyIfDue()
        #expect(transport.requestedURLs.count == 3)
        app.installOnQuit()
        app.installOnQuit()
        #expect(launches == ["v1.10.0"])
        #expect(service("1.10.0").state == .idle)
        app.setAutomaticUpdates(false)
        #expect(!service().automaticUpdates)
    }

    @Test func rejectsUnstableMismatchedAndReplayedUpdates() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for transport in [feed(tag: "v2.0.0-rc.1"), feed(prerelease: true), feed(draft: true),
                          feed(tag: "v1.10"), feed(page: "v1.11.0"), feed(tag: "v1.9.0+new"), feed(tag: "v1.8.0")] {
            let app = UpdateCheckService(currentVersionString: "1.9.0", transport: transport, defaults: defaults,
                                         installer: UpdateInstaller { _ in Issue.record("Unexpected handoff") })
            app.setAutomaticUpdates(true)
            await app.checkForUpdates()
            app.installOnQuit()
            if case .updateAvailable = app.state { Issue.record("Unexpected release") }
        }
    }

    @Test func missingOrAmbiguousAssetsRemainManualOnly() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dmg = "Canopy-1.10.0-universal.dmg"
        for files in [[], [dmg], ["SHA256SUMS", dmg, dmg], ["SHA256SUMS", "Canopy-1.10.0-arm64-adhoc.dmg"]] {
            let app = UpdateCheckService(currentVersionString: "1.0.0", transport: feed(files: files), defaults: defaults,
                                         installer: UpdateInstaller { _ in Issue.record("Unexpected handoff") })
            app.setAutomaticUpdates(true)
            await app.checkForUpdates()
            guard case .updateAvailable(_, let release, _) = app.state else {
                Issue.record("Missing manual release page")
                return
            }
            #expect(!release.hasInstallerAssets)
            app.installOnQuit()
        }
    }

    @Test func lateResponseCannotRequeueAfterOptOut() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let transport = feed()
        let app = UpdateCheckService(currentVersionString: "1.0.0", transport: transport, defaults: defaults,
                                     installer: UpdateInstaller { _ in Issue.record("Unexpected handoff") })
        app.setAutomaticUpdates(true)
        transport.beforeResponse = { [weak app] in app?.setAutomaticUpdates(false) }
        await app.checkAutomaticallyIfDue()
        #expect(!app.automaticUpdates)
        #expect(app.state == .idle)
        app.installOnQuit()
    }

    @Test func optOutCancelsQueuedWorkAndFailedHandoffIsVisibleOnRelaunch() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var attempts = 0
        let app = UpdateCheckService(currentVersionString: "1.0.0", transport: feed(), defaults: defaults,
                                     installer: UpdateInstaller { _ in attempts += 1; throw CocoaError(.fileNoSuchFile) })
        app.setAutomaticUpdates(true)
        await app.checkForUpdates()
        app.setAutomaticUpdates(false)
        app.installOnQuit()
        #expect(attempts == 0)
        app.setAutomaticUpdates(true)
        await app.checkForUpdates()
        app.installOnQuit()
        #expect(attempts == 1)
        guard case .failed = app.state else { Issue.record("Missing launch error"); return }
        let relaunched = UpdateCheckService(currentVersionString: "1.0.0", transport: feed(), defaults: defaults)
        #expect(!relaunched.canInstall)
        #expect(relaunched.installNotice != nil)
    }

    @Test func recoverySurvivesDueAutomaticLookupUntilDismissedOrInstalled() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let transport = feed()
        var date = Date()
        func service(_ version: String = "1.9.0") -> UpdateCheckService {
            UpdateCheckService(currentVersionString: version, transport: transport, now: { date },
                               defaults: defaults, installer: UpdateInstaller { _ in })
        }

        let app = service()
        app.setAutomaticUpdates(true)
        await app.checkAutomaticallyIfDue()
        app.installOnQuit()
        date.addTimeInterval(86_401)
        let relaunched = service()
        let notice = try #require(relaunched.installNotice)
        #expect(relaunched.automaticUpdates)
        await relaunched.checkAutomaticallyIfDue()
        #expect(transport.requestedURLs.count == 2)
        #expect(relaunched.releaseForQuit?.tagName == "v1.10.0")
        #expect(relaunched.installNotice == notice)
        #expect(service().installNotice == notice)
        relaunched.dismissInstallNotice()
        #expect(relaunched.installNotice == nil)
        #expect(service().installNotice == nil)

        relaunched.installOnQuit()
        #expect(service().installNotice != nil)
        #expect(service("1.10.0").installNotice == nil)
        #expect(service().installNotice == nil)
    }

    @Test func expiredReleaseRequiresRecheckInSettingsAndAtQuit() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var date = Date()
        var launches = [String]()
        let app = UpdateCheckService(currentVersionString: "1.9.0", transport: feed(), now: { date },
                                     defaults: defaults, installer: UpdateInstaller { launches.append($0) })
        app.setAutomaticUpdates(true)
        await app.checkForUpdates()
        date.addTimeInterval(86_399)
        #expect(app.freshRelease?.tagName == "v1.10.0")
        #expect(app.releaseForQuit?.tagName == "v1.10.0")
        date.addTimeInterval(1)
        #expect(app.freshRelease == nil)
        #expect(app.releaseForQuit == nil)
        app.installOnQuit()
        #expect(launches.isEmpty)
        await app.checkForUpdates()
        #expect(app.freshRelease?.tagName == "v1.10.0")
        #expect(app.releaseForQuit?.tagName == "v1.10.0")
        app.installOnQuit()
        #expect(launches == ["v1.10.0"])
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
    private func repositoryNotice() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Resources/ThirdPartyNotices.txt"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @Test func defaultContentListsSourceUnconfirmedItemsAndNoLicenseYet() throws {
        let content = AboutAndHelpContent.current()
        #expect(content.appName == "Canopy")
        #expect(content.sourceURL.absoluteString == "https://github.com/Meraj-08/canopy")
        #expect(content.canopyLicenseNotice == "No license chosen yet.")
        #expect(content.fontsSummary.contains("No custom or third-party fonts"))

        let noticeIDs = content.thirdPartyNotices.map(\.id)
        #expect(noticeIDs == ["freefall", "whisper-cpp", "python-packages"])
        let freefall = try #require(content.thirdPartyNotices.first)
        #expect(!freefall.bundledInCurrentApp)
        let notice = try repositoryNotice()
        #expect(freefall.noticeText == notice)
        #expect(notice.components(separatedBy: "Copyright (c) 2026 Freefall contributors").count == 2)
        #expect(notice.contains("Permission is hereby granted, free of charge"))
        #expect(notice.contains("The above copyright notice and this permission notice shall be included"))
        #expect(notice.contains("THE SOFTWARE IS PROVIDED \"AS IS\", WITHOUT WARRANTY OF ANY KIND"))
        #expect(notice.hasSuffix("USE OR OTHER DEALINGS IN THE\nSOFTWARE."))

        let unconfirmedIDs = Set(content.unconfirmedItems.map(\.id))
        #expect(unconfirmedIDs.contains("whisper-cpp-build"))
        #expect(unconfirmedIDs.contains("python-runtime-licenses"))
        #expect(unconfirmedIDs.contains("hindi-gbnf"))
        #expect(unconfirmedIDs.contains("canopy-license"))
        #expect(!content.helpTopics.isEmpty)
        #expect(!content.helpLinks.isEmpty)
        #expect(content.helpTopics.first { $0.id == "stop" }?.details.contains {
            $0.contains("You can keep working in other apps")
        } == true)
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

        let notice = try repositoryNotice()
        let noticesURL = resources.appendingPathComponent("ThirdPartyNotices.txt")
        try Data(notice.utf8).write(to: noticesURL)
        try Data("MIT License - whisper.cpp".utf8).write(to: resources.appendingPathComponent("whisper-license.txt"))

        let pyBin = pythonBin.appendingPathComponent("python3")
        try Data("#!/bin/sh\n".utf8).write(to: pyBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pyBin.path)

        let bundle = try #require(Bundle(url: root))
        let content = AboutAndHelpContent.current(bundle: bundle)

        #expect(content.versionDisplay == "0.4 (42)")
        let freefall = try #require(content.thirdPartyNotices.first { $0.id == "freefall" })
        #expect(freefall.bundledInCurrentApp)
        #expect(freefall.noticeText == notice)
        #expect(content.thirdPartyNotices.filter { $0.id == "freefall" }.count == 1)
        #expect(freefall.sourceURL?.lastPathComponent == "8fc22dd")

        try Data("  \n".utf8).write(to: noticesURL)
        let fallback = try #require(AboutAndHelpContent.current(bundle: bundle).thirdPartyNotices.first)
        #expect(!fallback.bundledInCurrentApp)
        #expect(fallback.noticeText == notice)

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
    @Test func failedBrainHistoryClearDoesNotReportSuccess() throws {
        try withTempStores { service, _, conversations, _, _, _, _ in
            let journal = conversations.deletingLastPathComponent().appendingPathComponent("journal.sqlite")
            try Data("broken".utf8).write(to: journal)
            service.requestDeletion(of: .history)
            #expect(throws: RemovalError.self) { try service.confirmPendingDeletion() }
            #expect(exists(conversations.appendingPathComponent("history.json")))
        }
    }

    private func withTempStores(
        _ body: (DataRemovalService, URL, URL, URL, ReceiptArchive, InMemorySecretStore, InMemorySecretStore) throws -> Void
    ) throws {
        let root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("canopy-removal-test-\(UUID().uuidString)", isDirectory: true)
        let canopy = root.appendingPathComponent("Canopy", isDirectory: true)
        let conversations = canopy.appendingPathComponent("Conversations", isDirectory: true)
        let runHistory = canopy.appendingPathComponent("RunHistory", isDirectory: true)
        try FileManager.default.createDirectory(at: conversations, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: runHistory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: canopy.path)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("{}".utf8).write(to: conversations.appendingPathComponent("history.json"))

        let archive = ReceiptArchive(directory: runHistory)
        let receipt = RunReceipt(
            id: UUID(),
            phase: .complete,
            actions: 1,
            observations: 1,
            timeline: [
                RunReceipt.Mark(index: 1, phase: .complete, milliseconds: 120)
            ],
            dispatchCertainty: .observedEffect
        )
        try archive.append(receipt)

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
        try body(service, root, conversations, runHistory, archive, notesStore, keysStore)
    }

    /// A made-up Canopy folder with every plan signed in, next to a personal folder that must survive.
    private func withPlanFolders(_ body: (_ root: URL, _ personal: URL) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("canopy-plans-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent("Canopy"), personal = home.appendingPathComponent(".codex")
        for path in ["Canopy/Codex/home/.codex", "Canopy/Grok/home/.grok", "Canopy/Antigravity/gemini/config",
                     "Canopy/Antigravity/app-data", "Canopy/Conversations", ".codex"] {
            let folder = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: folder.appendingPathComponent("auth.json"))
        }
        try body(root, personal)
    }
    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test(arguments: [ModelAccountCheck.codex, .grok, .antigravity])
    func signOutRemovesOnlyThatPlansFolder(plan: ModelAccountCheck) throws {
        try withPlanFolders { root, personal in
            let folder = root.appendingPathComponent(plan.folderName)
            try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("linked"), withDestinationURL: personal)
            #expect(try DataRemovalService.removePlanFolder(plan, root: root) > 3)
            #expect(!exists(folder))
            for other in ModelAccountCheck.all where other != plan { #expect(exists(root.appendingPathComponent(other.folderName))) }
            #expect(exists(personal.appendingPathComponent("auth.json")))
            #expect(exists(root.appendingPathComponent("Conversations/auth.json")))
            #expect(try DataRemovalService.removePlanFolder(plan, root: root) == 0)
        }
    }

    @Test func disconnectKeepsSignInsAndClearsAntigravitySettings() throws {
        #expect(ModelAccountCheck.codex.disconnectedItems.isEmpty && ModelAccountCheck.grok.disconnectedItems.isEmpty)
        try withPlanFolders { root, _ in
            let folder = root.appendingPathComponent("Antigravity")
            let removed = try DataRemovalService.removePlanFolder(
                .antigravity, items: ModelAccountCheck.antigravity.disconnectedItems, root: root)
            let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(removed == 5 && left == [".lock"])
            #expect(throws: RemovalError.self) {
                try DataRemovalService.removePlanFolder(.antigravity, items: ["../Codex"], root: root)
            }
            #expect(exists(root.appendingPathComponent("Codex/home/.codex/auth.json")))
        }
    }

    @Test func theFirstLockCanBeTakenByManyAtOnce() throws {
        // macOS can fail one of several opens that create the same file together.
        try withPlanFolders { root, _ in
            let lock = root.appendingPathComponent("Codex/.lock")
            for _ in 0..<20 {
                try? FileManager.default.removeItem(at: lock)
                let start = DispatchSemaphore(value: 0), done = DispatchGroup()
                let finished = OSAllocatedUnfairLock(initialState: 0)
                for _ in 0..<4 {
                    done.enter()
                    Thread.detachNewThread {
                        start.wait()
                        if (try? DataRemovalService.removePlanFolder(.codex, items: ["none"], root: root)) == 0 {
                            finished.withLock { $0 += 1 }
                        }
                        done.leave()
                    }
                }
                for _ in 0..<4 { start.signal() }
                #expect(done.wait(timeout: .now() + 20) == .success)
                #expect(finished.withLock { $0 } == 4)
            }
        }
    }

    @Test func aBusyOrLinkedPlanFolderIsLeftAlone() throws {
        try withPlanFolders { root, personal in
            let codex = root.appendingPathComponent("Codex")
            let lock = Darwin.open(codex.appendingPathComponent(".lock").path, O_CREAT | O_RDWR, 0o600)
            try #require(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0)
            let error = #expect(throws: RemovalError.self) {
                try DataRemovalService.removePlanFolder(.codex, root: root, timeout: .milliseconds(50))
            }
            #expect(error?.errorDescription?.contains("still busy") == true)
            #expect(exists(codex.appendingPathComponent("home/.codex/auth.json")))
            Darwin.close(lock)

            let grok = root.appendingPathComponent("Grok")
            try FileManager.default.removeItem(at: grok)
            try FileManager.default.createSymbolicLink(at: grok, withDestinationURL: personal)
            #expect(throws: RemovalError.self) { try DataRemovalService.removePlanFolder(.grok, root: root) }
            #expect(exists(personal.appendingPathComponent("auth.json")))
        }
    }

    @Test func anotherOwnerPreventsSettingsDeletionAndArchiveWrites() throws {
        try withTempStores { service, _, conversations, runHistory, archive, _, _ in
            let owner = Darwin.open(runHistory.appendingPathComponent(".owner").path, O_RDWR | O_NOFOLLOW)
            try #require(owner >= 0)
            defer { Darwin.close(owner) }
            try #require(flock(owner, LOCK_EX | LOCK_NB) == 0)
            let before = try archive.list()
            let confirmation = service.requestDeletion(of: .history)
            #expect(throws: RemovalError.self) { try service.delete(.history, confirmation: confirmation) }
            #expect(service.lastError?.contains("Another copy of Canopy") == true)
            #expect(throws: ReceiptArchive.Failure.busy) { try archive.append(before[0]) }
            #expect(FileManager.default.fileExists(atPath: conversations.appendingPathComponent("history.json").path))
            #expect(try archive.list() == before)
        }
    }

    @Test func failedRecoveryCleanupStillSignalsLiveClear() throws {
        try withTempStores { _, root, conversations, run, archive, notes, keys in
            try FileManager.default.removeItem(at: conversations.appendingPathComponent("history.json"))
            try Data().write(to: run.appendingPathComponent("Previous History"))
            let center = NotificationCenter()
            var notifications = 0
            let token = center.addObserver(forName: .runHistoryCleared, object: nil, queue: nil) { _ in
                MainActor.assumeIsolated { notifications += 1 }
            }
            defer { center.removeObserver(token) }
            let store = DataRemovalStore(anchorDirectory: root, conversationsDirectory: conversations,
                                         runHistoryDirectory: run, notesStore: notes, apiKeysStore: keys)
            let service = DataRemovalService(store: store, notificationCenter: center)
            let recorder = ActivityRecorder(archive: archive, center: center)
            let receipt = try #require(try archive.list().first)
            let lock = Darwin.open(run.appendingPathComponent(".lock").path, O_RDWR | O_NOFOLLOW)
            try #require(lock >= 0)
            do {
                defer { Darwin.close(lock) }
                try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
                #expect(recorder.submit(receipt) == .pending)
            }
            let confirmation = service.requestDeletion(of: .history)
            #expect(throws: RemovalError.self) { try service.delete(.history, confirmation: confirmation) }
            #expect(try archive.list().isEmpty)
            #expect(notifications == 1 && service.lastError?.contains("recovery copies") == true)
            // A stale queued ID would still be a duplicate.
            #expect(recorder.submit(receipt) == .saved)
        }
    }

    @Test func countsRecoveryOnlyDeletion() throws {
        try withTempStores { service, _, _, _, archive, _, _ in
            _ = try service.delete(.history, confirmation: service.requestDeletion(of: .history))
            try archive.preserveUnsavedResults(Data("[]".utf8))
            let result = try service.delete(.history, confirmation: service.requestDeletion(of: .history))
            #expect(result.removedItems == 1 && result.message.contains("1 recovery copy"))
        }
    }

    @Test func deletesRecoveryCopiesWithoutReplacingOwner() throws {
        try withTempStores { service, _, _, runHistory, _, _, _ in
            let owner = runHistory.appendingPathComponent(".owner")
            let inode = try FileManager.default.attributesOfItem(atPath: owner.path)[.systemFileNumber] as? NSNumber
            let previous = runHistory.appendingPathComponent("Previous History")
            try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            for suffix in ["history.json", "receipts.json", "original.json", "clear.marker", "unsaved.json"] {
                try Data("old".utf8).write(to: previous.appendingPathComponent("\(UUID().uuidString)-\(suffix)"))
            }
            let original = runHistory.appendingPathComponent(".clear-original")
            try Data("old".utf8).write(to: original)
            _ = try service.delete(.history, confirmation: service.requestDeletion(of: .history))
            #expect(!FileManager.default.fileExists(atPath: previous.path))
            #expect(!FileManager.default.fileExists(atPath: original.path))
            let after = try FileManager.default.attributesOfItem(atPath: owner.path)[.systemFileNumber] as? NSNumber
            #expect(inode != nil && inode == after)
        }
    }

    @Test func footprintListsExpectedPathsKeysAndPermissions() {
        for item in ["Previous History/", ".owner", ".lock", ".clear-original"] {
            #expect(CanopyFootprint.filesAndFolders.contains { $0.path.hasSuffix("RunHistory/" + item) })
        }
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
        try withTempStores { _, root, conversations, runHistory, archive, notesStore, keysStore in
            let center = NotificationCenter()
            var clearedNotifications = 0
            let observer = center.addObserver(forName: .runHistoryCleared, object: nil, queue: nil) { _ in
                MainActor.assumeIsolated { clearedNotifications += 1 }
            }
            defer { center.removeObserver(observer) }

            let store = DataRemovalStore(
                anchorDirectory: root,
                conversationsDirectory: conversations,
                runHistoryDirectory: runHistory,
                notesStore: notesStore,
                apiKeysStore: keysStore
            )
            let service = DataRemovalService(store: store, notificationCenter: center)

            // Unrelated folders and files (.pending-notes, .lock, KeepMe/note.txt) must survive.
            let unrelatedDir = conversations.appendingPathComponent("KeepMe", isDirectory: true)
            let unrelatedFile = unrelatedDir.appendingPathComponent("note.txt")
            let unrelatedPendingNotes = conversations.appendingPathComponent(".pending-notes")
            let unrelatedConvLock = conversations.appendingPathComponent(".lock")
            let unrelatedRunPendingNotes = runHistory.appendingPathComponent(".pending-notes")
            try FileManager.default.createDirectory(at: unrelatedDir, withIntermediateDirectories: true)
            try Data("keep".utf8).write(to: unrelatedFile)
            try Data("keep".utf8).write(to: unrelatedPendingNotes)
            try Data("keep".utf8).write(to: unrelatedConvLock)
            try Data("keep".utf8).write(to: unrelatedRunPendingNotes)

            // 1. Delete history only
            let historyConfirm = service.requestDeletion(of: .history)
            #expect(historyConfirm.category == .history)
            let historyResult = try service.delete(.history, confirmation: historyConfirm)
            #expect(historyResult.removedItems == 2)
            #expect(historyResult.skippedItems == 0)
            #expect(!historyResult.isPartial)
            #expect(historyResult.preservedUnresolvedCount == 0)
            #expect(historyResult.message == "Deleted saved history (1 conversation file, 1 run record).")
            #expect(clearedNotifications == 1)
            #expect(!FileManager.default.fileExists(atPath: conversations.appendingPathComponent("history.json").path))
            #expect(try archive.list().isEmpty)
            #expect(FileManager.default.fileExists(atPath: unrelatedFile.path))
            #expect(FileManager.default.fileExists(atPath: unrelatedPendingNotes.path))
            #expect(FileManager.default.fileExists(atPath: unrelatedConvLock.path))
            #expect(FileManager.default.fileExists(atPath: unrelatedRunPendingNotes.path))
            #expect(FileManager.default.fileExists(atPath: runHistory.appendingPathComponent(".lock").path))
            #expect(try notesStore.getSecret(for: "app-notes-v1") != nil)
            #expect(try keysStore.getSecret(for: "OPENAI_API_KEY") != nil)

            // Re-running on empty stores still posts .runHistoryCleared to drop any pre-clear queued receipts.
            let emptyConfirm = service.requestDeletion(of: .history)
            let emptyResult = try service.delete(.history, confirmation: emptyConfirm)
            #expect(emptyResult.removedItems == 0)
            #expect(emptyResult.message == "No saved history files were found.")
            #expect(clearedNotifications == 2)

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
        try withTempStores { service, _, conversations, _, _, notesStore, keysStore in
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

    @Test func unresolvedRunHistorySurvivesInitialDeleteAndRemovesOnlyExactShownRecord() throws {
        try withTempStores { _, root, conversations, runHistory, archive, notesStore, keysStore in
            let effect1 = UnresolvedEffectRecord(
                id: "rec-shared",
                effectID: "eff-1",
                attemptID: "att-1",
                certainty: .possiblySent,
                reason: "uncertain"
            )
            try archive.recordUnresolved(effect1)

            let center = NotificationCenter()
            var clearedNotifications = 0
            let observer = center.addObserver(forName: .runHistoryCleared, object: nil, queue: nil) { _ in
                MainActor.assumeIsolated { clearedNotifications += 1 }
            }
            defer { center.removeObserver(observer) }

            let store = DataRemovalStore(
                anchorDirectory: root,
                conversationsDirectory: conversations,
                runHistoryDirectory: runHistory,
                notesStore: notesStore,
                apiKeysStore: keysStore
            )
            let service = DataRemovalService(store: store, notificationCenter: center)

            let confirm = service.requestDeletion(of: .history)
            let result = try service.delete(.history, confirmation: confirm)
            #expect(result.removedItems == 2)
            #expect(result.preservedUnresolvedCount == 1)
            #expect(result.needsUnresolvedConfirmation)
            #expect(result.message == "Deleted saved history (1 conversation file, 1 run record). Kept 1 record of a step that may have changed something.")
            #expect(try archive.unresolvedEffects().count == 1)
            #expect(clearedNotifications == 1)

            // New conversation, new receipt, and a new open record sharing the SAME id but different
            // effectID/attemptID added while the prompt is open must all survive.
            try Data(#"{"conversations":[]}"#.utf8).write(to: conversations.appendingPathComponent("history.json"))
            let newReceipt = RunReceipt(
                id: UUID(),
                phase: .complete,
                actions: 1,
                observations: 1,
                timeline: [RunReceipt.Mark(index: 1, phase: .complete, milliseconds: 90)],
                dispatchCertainty: .observedEffect
            )
            try archive.append(newReceipt)
            let effectSameID = UnresolvedEffectRecord(
                id: "rec-shared",
                effectID: "eff-2",
                attemptID: "att-2",
                certainty: .possiblySent,
                reason: "uncertain"
            )
            try archive.recordUnresolved(effectSameID)

            // Cannot re-use the initial confirmation.
            #expect(throws: RemovalError.confirmationExpired) {
                try service.delete(.history, confirmation: confirm)
            }
            let secondConfirm = try #require(service.pendingUnresolvedHistoryConfirmation)
            #expect(secondConfirm.expectedEffects.map(\.effectID) == ["eff-1"])
            #expect(secondConfirm.preservedCount == 1)

            let secondResult = try service.confirmPendingUnresolvedHistoryDeletion()
            #expect(secondResult.removedItems == 1)
            #expect(secondResult.preservedUnresolvedCount == 0)
            #expect(secondResult.message == "Removed 1 unresolved history record.")
            // Second confirmation never posts .runHistoryCleared.
            #expect(clearedNotifications == 1)

            // Only eff-1 was removed; new conversation, newReceipt, and same-id eff-2 all survive.
            #expect(FileManager.default.fileExists(atPath: conversations.appendingPathComponent("history.json").path))
            let remainingReceipts = try archive.list()
            #expect(remainingReceipts.map(\.id) == [newReceipt.id])
            let remainingEffects = try archive.unresolvedEffects()
            #expect(remainingEffects.map(\.effectID) == ["eff-2"])

            #expect(throws: RemovalError.confirmationExpired) {
                try service.deleteUnresolvedHistory(confirmation: secondConfirm)
            }
        }
    }

    @Test func clearCapturesPreservedEffectsUnderLockAndExcludesLaterArrivals() throws {
        try withTempStores { _, _, _, _, archive, _, _ in
            let effect1 = UnresolvedEffectRecord(
                id: "rec-1",
                effectID: "eff-1",
                attemptID: "att-1",
                certainty: .possiblySent,
                reason: "uncertain"
            )
            try archive.recordUnresolved(effect1)

            let report = try archive.clear(acknowledgeUnresolved: false)
            #expect(report.removedReceipts == 1)
            #expect(report.preservedUnresolved == 1)
            #expect(report.preservedEffects.map(\.effectID) == ["eff-1"])

            let effect2 = UnresolvedEffectRecord(
                id: "rec-2",
                effectID: "eff-2",
                attemptID: "att-2",
                certainty: .possiblySent,
                reason: "uncertain"
            )
            try archive.recordUnresolved(effect2)

            let removed = try archive.removeUnresolved(matching: report.preservedEffects)
            #expect(removed == 1)
            #expect(try archive.unresolvedEffects().map(\.effectID) == ["eff-2"])
        }
    }

    @Test func waitingReceiptsFollowClearVsSecondConfirmationNotificationRules() async throws {
        // 1. A receipt waiting before a clear of an empty archive is dropped and does not reappear.
        let root1 = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("canopy-wait-empty-\(UUID().uuidString)", isDirectory: true)
        let canopy1 = root1.appendingPathComponent("Canopy", isDirectory: true)
        let conv1 = canopy1.appendingPathComponent("Conversations", isDirectory: true)
        let run1 = canopy1.appendingPathComponent("RunHistory", isDirectory: true)
        try FileManager.default.createDirectory(at: conv1, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: run1, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: canopy1.path)
        defer { try? FileManager.default.removeItem(at: root1) }

        let center1 = NotificationCenter()
        let archive1 = ReceiptArchive(directory: run1)
        let recorder1 = ActivityRecorder(archive: archive1, retryDelays: [.milliseconds(40)], center: center1)

        let lockPath1 = run1.appendingPathComponent(".lock").path
        let lockFD1 = Darwin.open(lockPath1, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        #expect(lockFD1 >= 0)
        #expect(flock(lockFD1, LOCK_EX | LOCK_NB) == 0)

        let preClearReceipt = RunReceipt(
            id: UUID(),
            phase: .complete,
            actions: 1,
            observations: 1,
            timeline: [RunReceipt.Mark(index: 1, phase: .complete, milliseconds: 50)],
            dispatchCertainty: .observedEffect
        )
        #expect(recorder1.submit(preClearReceipt) == .pending)
        Darwin.close(lockFD1)

        let service1 = DataRemovalService(
            store: DataRemovalStore(
                anchorDirectory: root1,
                conversationsDirectory: conv1,
                runHistoryDirectory: run1,
                notesStore: InMemorySecretStore(),
                apiKeysStore: InMemorySecretStore()
            ),
            notificationCenter: center1
        )
        let confirm1 = service1.requestDeletion(of: .history)
        let res1 = try service1.delete(.history, confirmation: confirm1)
        #expect(res1.removedItems == 0)
        #expect(try archive1.list().isEmpty)
        // A queued ID would be rejected as a duplicate if the clear failed to drop it.
        #expect(recorder1.submit(preClearReceipt) == .saved)

        // 2. A receipt waiting during the second confirmation is NOT dropped and still gets saved.
        let root2 = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("canopy-wait-second-\(UUID().uuidString)", isDirectory: true)
        let canopy2 = root2.appendingPathComponent("Canopy", isDirectory: true)
        let conv2 = canopy2.appendingPathComponent("Conversations", isDirectory: true)
        let run2 = canopy2.appendingPathComponent("RunHistory", isDirectory: true)
        try FileManager.default.createDirectory(at: conv2, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: run2, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: canopy2.path)
        defer { try? FileManager.default.removeItem(at: root2) }

        let archive2 = ReceiptArchive(directory: run2)
        let effect = UnresolvedEffectRecord(
            id: "rec-1",
            effectID: "eff-1",
            attemptID: "att-1",
            certainty: .possiblySent,
            reason: "uncertain"
        )
        try archive2.recordUnresolved(effect)

        let center2 = NotificationCenter()
        let recorder2 = ActivityRecorder(archive: archive2, retryDelays: [.milliseconds(40)], center: center2)
        let service2 = DataRemovalService(
            store: DataRemovalStore(
                anchorDirectory: root2,
                conversationsDirectory: conv2,
                runHistoryDirectory: run2,
                notesStore: InMemorySecretStore(),
                apiKeysStore: InMemorySecretStore()
            ),
            notificationCenter: center2
        )

        let c1 = service2.requestDeletion(of: .history)
        _ = try service2.delete(.history, confirmation: c1)

        let lockFD2 = Darwin.open(run2.appendingPathComponent(".lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        #expect(lockFD2 >= 0)
        #expect(flock(lockFD2, LOCK_EX | LOCK_NB) == 0)
        let postClearReceipt = RunReceipt(
            id: UUID(),
            phase: .complete,
            actions: 1,
            observations: 1,
            timeline: [RunReceipt.Mark(index: 1, phase: .complete, milliseconds: 80)],
            dispatchCertainty: .observedEffect
        )
        var completed = false
        recorder2.onChange = { completed = true }
        #expect(recorder2.submit(postClearReceipt) == .pending)
        Darwin.close(lockFD2)

        let res2 = try service2.confirmPendingUnresolvedHistoryDeletion()
        #expect(res2.removedItems == 1)
        let deadline = ContinuousClock.now + .seconds(5)
        while !completed && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(completed && recorder2.saveProblem == nil)
        let saved = try archive2.list()
        #expect(saved.map(\.id) == [postClearReceipt.id])
        #expect(try archive2.unresolvedEffects().isEmpty)
    }

    @Test func failureAfterConversationsRemovedReportsTruthfully() throws {
        try withTempStores { service, _, conversations, runHistory, _, _, _ in
            let lockFD = Darwin.open(runHistory.appendingPathComponent(".lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            #expect(lockFD >= 0)
            #expect(flock(lockFD, LOCK_EX | LOCK_NB) == 0)
            defer { Darwin.close(lockFD) }

            let confirm = service.requestDeletion(of: .history)
            #expect(throws: RemovalError.deleteFailed("Deleted 1 conversation file, but couldn’t clear run history. Check folder permissions and try again.")) {
                try service.delete(.history, confirmation: confirm)
            }
            #expect(!FileManager.default.fileExists(atPath: conversations.appendingPathComponent("history.json").path))
        }
    }

    @Test func reportsCountMismatchWhenUnresolvedEffectAlreadySettledBeforeSecondConfirm() throws {
        try withTempStores { _, root, conversations, runHistory, archive, notesStore, keysStore in
            let effect1 = UnresolvedEffectRecord(
                id: "eff-1",
                effectID: "eff-1",
                attemptID: "att-1",
                certainty: .possiblySent,
                reason: "uncertain"
            )
            try archive.recordUnresolved(effect1)

            let center = NotificationCenter()
            var clearedNotifications = 0
            let observer = center.addObserver(forName: .runHistoryCleared, object: nil, queue: nil) { _ in
                MainActor.assumeIsolated { clearedNotifications += 1 }
            }
            defer { center.removeObserver(observer) }

            let store = DataRemovalStore(
                anchorDirectory: root,
                conversationsDirectory: conversations,
                runHistoryDirectory: runHistory,
                notesStore: notesStore,
                apiKeysStore: keysStore
            )
            let service = DataRemovalService(store: store, notificationCenter: center)

            let confirm = service.requestDeletion(of: .history)
            _ = try service.delete(.history, confirmation: confirm)
            #expect(clearedNotifications == 1)

            // Reconcile eff-1 before user confirms the second dialog.
            try archive.reconcile(effectID: "eff-1", certainty: .observedEffect, reason: "reconciled")

            let secondResult = try service.confirmPendingUnresolvedHistoryDeletion()
            #expect(secondResult.removedItems == 0)
            #expect(secondResult.message == "None of the 1 unresolved history record remained to remove.")
            // No real removal occurred on the second step, so no second notification is posted.
            #expect(clearedNotifications == 1)
        }
    }

    @Test func quarantineFileIsPreservedAndReportedInPlainWords() throws {
        try withTempStores { service, _, _, runHistory, archive, _, _ in
            try Data("corrupt-line\n".utf8).write(to: runHistory.appendingPathComponent("receipts.quarantine"))
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: runHistory.appendingPathComponent("receipts.quarantine").path)

            let confirm = service.requestDeletion(of: .history)
            let result = try service.delete(.history, confirmation: confirm)
            #expect(result.hasQuarantinedRecords)
            #expect(result.message.contains("RunHistory"))
            #expect(result.message.contains("Unreadable old records"))
            #expect(FileManager.default.fileExists(atPath: runHistory.appendingPathComponent("receipts.quarantine").path))
            #expect(try archive.list().isEmpty)
        }
    }

    @Test func readdirErrorThrowsNothingChangedBeforeDeletingAnything() throws {
        try withTempStores { _, root, conversations, runHistory, archive, notesStore, keysStore in
            let store = DataRemovalStore(
                anchorDirectory: root,
                conversationsDirectory: conversations,
                runHistoryDirectory: runHistory,
                notesStore: notesStore,
                apiKeysStore: keysStore
            )
            let service = DataRemovalService(
                store: store,
                readDirectoryEntry: { _ in
                    Darwin.errno = EIO
                    return nil
                }
            )
            let confirm = service.requestDeletion(of: .history)
            #expect(throws: RemovalError.deleteFailed("Couldn’t read Canopy’s history folder. Nothing was changed.")) {
                try service.delete(.history, confirmation: confirm)
            }
            #expect(FileManager.default.fileExists(atPath: conversations.appendingPathComponent("history.json").path))
            let listCount = try archive.list().count
            #expect(listCount == 1)
        }
    }

    @Test func symlinkedAncestorFailsAndFolderOrSymlinkInPlaceOfHistoryJsonGivesPartialResult() throws {
        // 1. Symlinked ancestor redirects nothing when outside/Conversations/history.json exists.
        let root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("canopy-symlink-test-\(UUID().uuidString)", isDirectory: true)
        let outside = root.appendingPathComponent("Outside", isDirectory: true)
        let outsideConversations = outside.appendingPathComponent("Conversations", isDirectory: true)
        let outsideFile = outsideConversations.appendingPathComponent("history.json")
        let canopyLink = root.appendingPathComponent("Canopy", isDirectory: false)
        try FileManager.default.createDirectory(at: outsideConversations, withIntermediateDirectories: true)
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

        // 2. Folder in place of history.json is not deleted and produces a partial result.
        try withTempStores { service, _, conversations, _, archive, _, _ in
            let historyURL = conversations.appendingPathComponent("history.json")
            try FileManager.default.removeItem(at: historyURL)
            try FileManager.default.createDirectory(at: historyURL, withIntermediateDirectories: true)

            let confirm = service.requestDeletion(of: .history)
            let result = try service.delete(.history, confirmation: confirm)
            #expect(result.isPartial)
            #expect(result.skippedItems == 1)
            #expect(result.removedItems == 1)
            #expect(result.message.contains("Partly deleted"))
            #expect(result.message.contains("not deleted"))
            #expect(FileManager.default.fileExists(atPath: historyURL.path))
            #expect(try archive.list().isEmpty)
        }

        // 3. Symlink in place of history.json does not delete target and produces a partial result.
        try withTempStores { service, tempRoot, conversations, _, _, _, _ in
            let linkedSecret = tempRoot.appendingPathComponent("external-secret.json")
            try Data("keep".utf8).write(to: linkedSecret)
            let historyURL = conversations.appendingPathComponent("history.json")
            try FileManager.default.removeItem(at: historyURL)
            try FileManager.default.createSymbolicLink(at: historyURL, withDestinationURL: linkedSecret)

            let confirm = service.requestDeletion(of: .history)
            let result = try service.delete(.history, confirmation: confirm)
            #expect(result.isPartial)
            #expect(result.skippedItems == 1)
            #expect(result.message.contains("Partly deleted"))
            #expect(FileManager.default.fileExists(atPath: linkedSecret.path))
            #expect(FileManager.default.fileExists(atPath: historyURL.path))
        }

        // 4. Wrong-type second folder (regular file instead of RunHistory directory) fails preflight before deleting first folder.
        try withTempStores { _, tempRoot, conversations, runHistory, _, notesStore, keysStore in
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
