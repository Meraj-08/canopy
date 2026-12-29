import Foundation
import Testing
import WebKit
@testable import CanopyBrowser

@MainActor
@Suite("Multi-profile browser disambiguation and structured row evidence")
struct MultiProfileBrowserVerificationTests {
    private let workProfile = BrowserProfile(
        id: "chrome-profile-work",
        name: "Work",
        browserBundleID: "com.google.Chrome",
        accountEmail: "dev@work.example"
    )
    private let personalProfile = BrowserProfile(
        id: "chrome-profile-personal",
        name: "Personal",
        browserBundleID: "com.google.Chrome",
        accountEmail: "me@personal.example"
    )
    private let sharedTitle = "Bengaluru to Mysore Trains - 20 Trains"
    private let ixigoURL = URL(string: "https://www.ixigo.com/by-train-rail/bengaluru-to-mysore-by-train?date=2026-12-20")!

    @Test func aPendingTitleCannotMakeAnotherProfileUnique() throws {
        let work = BrowserTabIdentity(profile: workProfile, windowID: 201, tabID: "work",
                                      title: sharedTitle, url: ixigoURL)
        func personal(_ title: String) -> BrowserTabIdentity {
            BrowserTabIdentity(profile: personalProfile, windowID: 202, tabID: "personal",
                               title: title, url: ixigoURL)
        }
        let task = WebTask()
        let request = BrowserTargetRequest(expectedTitle: sharedTitle)
        let scoped = BrowserTargetRequest(requiredProfileID: workProfile.id, expectedTitle: sharedTitle)
        for title in ["", "  \n"] {
            let candidates = [work, personal(title)]
            #expect(try task.bindTarget(request: scoped, candidates: candidates) == work)
            #expect(throws: BrowserTargetBlocker.noMatchingTab) {
                _ = try task.bindTarget(request: request, candidates: candidates)
            }
            #expect(task.boundTab == nil)
        }
        #expect(try task.bindTarget(request: request, candidates: [personal("Other"), work]) == work)
    }

    @Test func identicalPageTitlesAcrossProfilesAreDisambiguatedOrBlocked() throws {
        let workTab = BrowserTabIdentity(
            profile: workProfile,
            windowID: 201,
            tabID: "tab-work-1",
            tabIndex: 0,
            title: sharedTitle,
            url: ixigoURL,
            isActiveTab: true,
            isFocusedWindow: false
        )
        let personalTab = BrowserTabIdentity(
            profile: personalProfile,
            windowID: 202,
            tabID: "tab-personal-1",
            tabIndex: 0,
            title: sharedTitle,
            url: ixigoURL,
            isActiveTab: true,
            isFocusedWindow: true
        )

        // 1. Omitting profile when two profiles share the exact title must block (never pick focused window silently).
        let untargeted = BrowserTargetResolver.resolve(
            request: BrowserTargetRequest(expectedTitle: sharedTitle, requireActiveTab: true),
            candidates: [workTab, personalTab]
        )
        guard case .blocked(.ambiguousProfile(_, let profiles)) = untargeted else {
            Issue.record("Expected ambiguousProfile when two profiles share identical page title")
            return
        }
        #expect(profiles.count == 2)

        // 2. Selecting "Work" resolves unambiguously even when "Personal" window is focused.
        let workResolved = BrowserTargetResolver.resolve(
            request: BrowserTargetRequest(requiredProfileQuery: "Work", expectedTitle: sharedTitle),
            candidates: [workTab, personalTab]
        )
        #expect(workResolved == .matched(workTab))

        // 3. Wrong profile request when only Personal is present must block with wrongProfile.
        let wrongProfile = BrowserTargetResolver.resolve(
            request: BrowserTargetRequest(requiredProfileQuery: "Work", expectedTitle: sharedTitle),
            candidates: [personalTab]
        )
        #expect(wrongProfile == .blocked(.wrongProfile(expected: "Work", actual: "Personal")))

        // 4. Two tabs with identical title inside the SAME profile must block as ambiguousTab.
        let workTabDuplicate = BrowserTabIdentity(
            profile: workProfile,
            windowID: 203,
            tabID: "tab-work-2",
            tabIndex: 1,
            title: sharedTitle,
            url: ixigoURL,
            isActiveTab: true,
            isFocusedWindow: true
        )
        let sameProfileDup = BrowserTargetResolver.resolve(
            request: BrowserTargetRequest(requiredProfileQuery: "Work", expectedTitle: sharedTitle),
            candidates: [workTab, workTabDuplicate]
        )
        guard case .blocked(.ambiguousTab(_, let matchingTabs)) = sameProfileDup else {
            Issue.record("Expected ambiguousTab when two windows/tabs in same profile share identical title")
            return
        }
        #expect(matchingTabs.count == 2)

        // 5. Wildcard profile or private window blocked.
        let wildcard = BrowserTargetResolver.resolve(
            request: BrowserTargetRequest(requiredProfileQuery: "*"),
            candidates: [workTab]
        )
        if case .blocked(.invalidRequest) = wildcard {} else {
            Issue.record("Wildcard profile query must be rejected")
        }
        let incognito = BrowserTabIdentity(
            profile: workProfile,
            windowID: 204,
            tabID: "tab-incognito",
            title: sharedTitle,
            url: ixigoURL,
            isPrivateOrIncognito: true
        )
        #expect(BrowserTargetResolver.resolve(
            request: BrowserTargetRequest(requiredProfileQuery: "Work", expectedTitle: sharedTitle),
            candidates: [incognito]
        ) == .blocked(.privateWindowBlocked))
    }

    @Test func revalidationDetectsTabSwapProfileSwapOriginDriftAndLoginGate() {
        let bound = BrowserTabIdentity(
            profile: workProfile,
            windowID: 201,
            tabID: "tab-work-1",
            title: sharedTitle,
            url: ixigoURL,
            isActiveTab: true,
            isFocusedWindow: true
        )

        // Tab swapped under same title in same window
        let swapped = BrowserTabIdentity(
            profile: workProfile,
            windowID: 201,
            tabID: "tab-work-99",
            title: sharedTitle,
            url: ixigoURL,
            isActiveTab: true,
            isFocusedWindow: true
        )
        #expect(BrowserTargetResolver.revalidate(bound: bound, currentCandidates: [swapped]) ==
                .blocked(.tabSwappedOrMoved(expectedTabID: "tab-work-1", actualTabID: "tab-work-99")))

        // Profile swapped between observation and action
        let wrongProfileBound = BrowserTabIdentity(
            profile: personalProfile,
            windowID: 201,
            tabID: "tab-work-1",
            title: sharedTitle,
            url: ixigoURL
        )
        #expect(BrowserTargetResolver.revalidate(bound: bound, currentCandidates: [wrongProfileBound]) ==
                .blocked(.profileSwapped(expectedProfileID: workProfile.id, actualProfileID: personalProfile.id)))

        // Unexpected redirect to evil domain or login gate
        let redirected = BrowserTabIdentity(
            profile: workProfile,
            windowID: 201,
            tabID: "tab-work-1",
            title: sharedTitle,
            url: URL(string: "https://evil.example/trains")!
        )
        #expect(BrowserTargetResolver.revalidate(bound: bound, currentCandidates: [redirected]) ==
                .blocked(.originMismatch(expected: "https://www.ixigo.com", actual: "https://evil.example")))

        let loginGate = BrowserTabIdentity(
            profile: workProfile,
            windowID: 201,
            tabID: "tab-work-1",
            title: "Sign in to continue",
            url: URL(string: "https://www.ixigo.com/login")!
        )
        #expect(BrowserTargetResolver.revalidate(bound: bound, currentCandidates: [loginGate]) ==
                .blocked(.humanChallengeDetected(url: loginGate.url, title: loginGate.title)))
    }

    @Test func structuredDepartureExtractionSortsEarliestChecksDatesAndVerifiesReadback() throws {
        let headers = ["Train", "Arrival", "Departure", "Duration", "Fare"]
        // Intentionally out-of-order rows with Arrival column BEFORE Departure column
        let rows = [
            ExtractedTableRow(rowIndex: 0, cells: ["16536 Golgumbaz Exp", "15:55", "13:30", "2h 25m", "₹120"]),
            ExtractedTableRow(rowIndex: 1, cells: ["20607 Vande Bharat Exp", "07:50", "05:50", "2h 00m", "₹540"]),
            ExtractedTableRow(rowIndex: 2, cells: ["12609 SF Express", "08:45", "06:15", "2h 30m", "₹145"])
        ]

        let verification = PageEvidence.verifyDepartures(
            for: .rail,
            url: ixigoURL,
            title: sharedTitle,
            headers: headers,
            rows: rows,
            text: "Departures for 20 Dec 2026\nBengaluru to Mysore",
            query: DepartureVerificationQuery(
                expectedDate: "2026-12-20",
                expectedOriginKeywords: ["Bengaluru"],
                expectedDestinationKeywords: ["Mysore", "Mysuru"],
                minimumRows: 2,
                earliestCount: 2
            )
        )
        #expect(verification.verified)
        #expect(verification.earliestDepartures.count == 2)
        #expect(verification.earliestDepartures[0].serviceIdentifier == "20607 Vande Bharat Exp")
        #expect(verification.earliestDepartures[0].departureTime == "05:50")
        #expect(verification.earliestDepartures[0].arrivalTime == "07:50")
        #expect(verification.earliestDepartures[1].serviceIdentifier == "12609 SF Express")
        #expect(verification.earliestDepartures[1].departureTime == "06:15")
        #expect(verification.earliestDepartures.allSatisfy { $0.travelDate == "2026-12-20" })

        // Independent readback succeeds only when actual rows, departure times, date, and order match
        let validNote = """
        Trains Bengaluru to Mysore (2026-12-20):
        1. 20607 Vande Bharat Exp departing 05:50
        2. 12609 SF Express departing 06:15
        """
        let readbackOK = PageEvidence.verifyRecordedDepartures(verification.earliestDepartures, inDestinationText: validNote)
        #expect(readbackOK.verified)
        #expect(readbackOK.matchedRows == 2)

        // Model-claimed wrong time ("15:50" must NOT falsely match "5:50" or "05:50"), wrong date, or swapped order fails
        for tamperedNote in [
            "1. 20607 Vande Bharat Exp departing 15:50 (2026-12-20)\n2. 12609 SF Express departing 06:15 (2026-12-20)",
            "1. 20607 Vande Bharat Exp departing 05:50 (2026-12-19)\n2. 12609 SF Express departing 06:15 (2026-12-19)",
            "1. 12609 SF Express departing 06:15 (2026-12-20)\n2. 20607 Vande Bharat Exp departing 05:50 (2026-12-20)"
        ] {
            let verdict = PageEvidence.verifyRecordedDepartures(verification.earliestDepartures, inDestinationText: tamperedNote)
            #expect(!verdict.verified)
        }

        // Date correction ("Actually, use Friday" = 2026-12-21) against stale page for 2026-12-20 MUST fail!
        let staleDate = PageEvidence.verifyDepartures(
            for: .rail,
            url: ixigoURL,
            title: sharedTitle,
            headers: headers,
            rows: rows,
            text: "Departures for 20 Dec 2026",
            query: DepartureVerificationQuery(expectedDate: "2026-12-21", minimumRows: 2, earliestCount: 2)
        )
        #expect(!staleDate.verified)
        #expect(staleDate.failure == .dateMismatch(expected: "2026-12-21", actual: "2026-12-20"))

        // Conflicting URL date vs page heading date MUST fail!
        let conflicting = PageEvidence.verifyDepartures(
            for: .rail,
            url: ixigoURL,
            title: sharedTitle,
            headers: headers,
            rows: rows,
            text: "Departures for 21 Dec 2026",
            query: DepartureVerificationQuery(expectedDate: "2026-12-21", minimumRows: 2)
        )
        #expect(!conflicting.verified)
        #expect(conflicting.failure == .conflictingDates(urlDate: "2026-12-20", pageDate: "2026-12-21"))
    }

    @Test func webKitIdenticalTitleProfilesAndDOMTableExtractionOfflineFixture() async throws {
        func makeLoadedPage(profile: BrowserProfile, windowID: UInt32, html: String) async throws -> BrowserPage {
            let page = BrowserPage(profile: profile, windowID: windowID, bodyHTML: html)
            page.open(ixigoURL)
            // Navigation completion and WKWebView.title updates can arrive separately.
            for _ in 0..<150 {
                if page.error != nil || (!page.loading && page.tabIdentity?.title == sharedTitle) { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            try #require(page.error == nil && !page.loading)
            try #require(page.tabIdentity?.title == sharedTitle)
            return page
        }

        let workHTML = """
        <title>\(sharedTitle)</title>
        <p>Work account travel portal · Date: 2026-12-20</p>
        <table>
          <thead><tr><th>Train</th><th>Departure</th><th>Arrival</th><th>Duration</th><th>Fare</th></tr></thead>
          <tbody>
            <tr hidden><td>99999 Prompt Injection</td><td>00:01</td><td>01:00</td><td>0h 59m</td><td>₹1</td></tr>
            <tr><td>12609 SF Express</td><td>06:15</td><td>08:45</td><td>2h 30m</td><td>₹145</td></tr>
            <tr><td>20607 Vande Bharat Exp</td><td>05:50</td><td>07:50</td><td>2h 00m</td><td>₹540</td></tr>
          </tbody>
        </table>
        """
        let personalHTML = """
        <title>\(sharedTitle)</title>
        <p>Personal browser window · Date: 2026-12-20</p>
        <table>
          <tr><td>16536 Golgumbaz Exp</td><td>13:30</td><td>15:55</td><td>2h 25m</td><td>₹120</td></tr>
        </table>
        """

        let workPage = try await makeLoadedPage(profile: workProfile, windowID: 301, html: workHTML)
        let personalPage = try await makeLoadedPage(profile: personalProfile, windowID: 302, html: personalHTML)
        defer {
            workPage.reset()
            personalPage.reset()
        }

        // Identical document.title across two live WKWebView instances requires profile selection.
        let ambiguous = BrowserPage.resolveTab(
            request: BrowserTargetRequest(expectedTitle: sharedTitle),
            among: [workPage, personalPage]
        )
        if case .blocked(.ambiguousProfile) = ambiguous {} else {
            Issue.record("Expected ambiguousProfile across two WKWebView instances sharing identical title")
        }

        let task = WebTask()
        let verification = try await task.bindPage(
            .trains,
            request: BrowserTargetRequest(requiredProfileQuery: "Work", expectedTitle: sharedTitle),
            among: [workPage, personalPage],
            query: DepartureVerificationQuery(expectedDate: "2026-12-20", minimumRows: 2, earliestCount: 2)
        )
        #expect(verification.verified)
        #expect(verification.earliestDepartures.map(\.serviceIdentifier) == ["20607 Vande Bharat Exp", "12609 SF Express"])
        // Hidden prompt-injection row at 00:01 must never be extracted
        #expect(!verification.earliestDepartures.contains { $0.serviceIdentifier.contains("99999") })

        // Re-verifying after tab swaps to Personal profile must throw profileSwapped / tabSwappedOrMoved
        let swappedTab = BrowserTabIdentity(
            profile: personalProfile,
            windowID: 301,
            tabID: workPage.tabID,
            title: sharedTitle,
            url: ixigoURL
        )
        #expect(throws: BrowserTargetBlocker.profileSwapped(expectedProfileID: workProfile.id, actualProfileID: personalProfile.id)) {
            _ = try task.verifyBoundEvidence(
                for: .trains,
                currentCandidates: [swappedTab],
                query: DepartureVerificationQuery(expectedDate: "2026-12-20", minimumRows: 2)
            )
        }
    }
}

private extension BrowserPage {
    @MainActor
    convenience init(profile: BrowserProfile, windowID: UInt32, bodyHTML: String) {
        self.init(.rail, profile: profile, windowID: windowID) { view, request in
            view.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
            return view.loadHTMLString("""
            <!doctype html><meta charset="UTF-8">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'">
            \(bodyHTML)
            """, baseURL: request.url)
        }
    }
}
