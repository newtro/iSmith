import SignInSync
import WebKit
import XCTest
@testable import iSmith

/// A page that keeps loading itself is stopped, stays stopped, and can be tried again, with the
/// space's sign-in at that provider cleared first when the page is the provider's.
@MainActor
final class ReloadLoopTests: XCTestCase {
    private let page = URL(string: "https://login.contoso.test/common/reprocess?ctx=1")!
    private let entry = URL(string: "https://login.contoso.test/authorize?client=1")!

    // MARK: - The counting

    func testALoopIsTheSamePageLoadedOverAndOverWithNoInput() {
        var loop = ReloadLoopDetector()
        let start = Date()
        XCTAssertFalse(loop.isLoop(entry, userInput: nil, now: start))
        for round in 0..<(ReloadLoopDetector.limit - 1) {
            let url = URL(string: "https://login.contoso.test/common/reprocess?ctx=\(round)")!
            XCTAssertFalse(loop.isLoop(url, userInput: nil, now: start.addingTimeInterval(Double(round) * 0.3)), "round \(round)")
        }
        XCTAssertTrue(loop.isLoop(page, userInput: nil, now: start.addingTimeInterval(4)), "the query differs each round; the page is the same")
        XCTAssertEqual(loop.entry, entry, "the page before the loop is where to start again")
    }

    func testSlowReloadsAreNotALoop() {
        var loop = ReloadLoopDetector()
        let start = Date()
        // A dashboard refreshing itself every second: never `limit` loads inside the window.
        for round in 0..<100 {
            XCTAssertFalse(loop.isLoop(page, userInput: nil, now: start.addingTimeInterval(Double(round))))
        }
    }

    func testTheUsersOwnReloadsAreNotALoop() {
        var loop = ReloadLoopDetector()
        let start = Date()
        for round in 0..<40 {
            let now = start.addingTimeInterval(Double(round) * 0.1)
            XCTAssertFalse(loop.isLoop(page, userInput: now.addingTimeInterval(-0.01), now: now), "a click before each load")
        }
    }

    func testGoingBetweenPagesIsNotALoop() {
        var loop = ReloadLoopDetector()
        let start = Date()
        for round in 0..<40 {
            XCTAssertFalse(loop.isLoop(round % 2 == 0 ? page : entry, userInput: nil, now: start.addingTimeInterval(Double(round) * 0.1)))
        }
    }

    func testAStoppedPageStaysStoppedUntilTheUserActsOrTheTabMovesOn() {
        var loop = ReloadLoopDetector()
        let start = Date()
        for _ in 0..<(ReloadLoopDetector.limit - 1) { XCTAssertFalse(loop.isLoop(page, userInput: nil, now: start)) }
        XCTAssertTrue(loop.isLoop(page, userInput: nil, now: start))
        // The page's own retries, long after.
        XCTAssertTrue(loop.isLoop(page, userInput: nil, now: start.addingTimeInterval(60)))
        XCTAssertTrue(loop.isLoop(page, userInput: start.addingTimeInterval(-5), now: start.addingTimeInterval(61)), "input from before the stop")
        // The user clicks in the page: that load goes ahead.
        XCTAssertFalse(loop.isLoop(page, userInput: start.addingTimeInterval(62), now: start.addingTimeInterval(63)))
        // Stopped again, then the tab goes elsewhere and comes back.
        for _ in 0..<ReloadLoopDetector.limit { _ = loop.isLoop(page, userInput: nil, now: start.addingTimeInterval(64)) }
        XCTAssertTrue(loop.isLoop(page, userInput: nil, now: start.addingTimeInterval(64)))
        XCTAssertFalse(loop.isLoop(entry, userInput: nil, now: start.addingTimeInterval(65)))
        XCTAssertFalse(loop.isLoop(page, userInput: nil, now: start.addingTimeInterval(66)))
    }

    func testAPageTheUserWentBackToIsWhereToStartAgain() {
        var loop = ReloadLoopDetector()
        let other = URL(string: "https://app.contoso.test/home")!
        _ = loop.isLoop(entry, userInput: nil)
        // Back to `other` (not counted), then into the loop from there.
        XCTAssertFalse(loop.isLoop(page, committed: other, userInput: nil))
        XCTAssertEqual(loop.entry, other)
    }

    // MARK: - In the browser

    private var server: TestHTTPServer!
    private var wired: WiredBrowser!

    /// Loads itself again at once, and keeps trying, while the "sid" cookie is there (a sign-in
    /// page whose saved session is never accepted). Counts its loads in sessionStorage.
    private static let looping = """
        <!doctype html><title>Loop</title><body><script>
        sessionStorage.loads = (+sessionStorage.loads || 0) + 1;
        function again() { if (document.cookie.includes('sid=')) location.replace('/loop.html?round=' + Math.random()); }
        again(); setInterval(again, 40);
        </script></body>
        """

    override func tearDown() async throws {
        await wired?.tearDown()
        server?.stop()
    }

    private func start(identity: String? = nil) async throws -> Tab {
        server = try TestHTTPServer(routes: [
            "/start.html": .html("<!doctype html><title>Start</title>"), "/loop.html": .html(Self.looping),
            "/reloader.html": .html("<!doctype html><title>Reloader</title><script>if (document.cookie.includes('sid=')) location.reload();</script>"),
        ])
        try await server.start()
        wired = try identity.map { try WiredBrowser(identity: $0) } ?? WiredBrowser()
        let tab = try await wired.open(server.url("/start.html"))
        // The stale session, set as a page would.
        _ = try await tab.webView?.evaluateJavaScript("document.cookie = 'sid=stale; path=/; max-age=3600'; 1")
        return tab
    }

    private func loads(_ tab: Tab) async -> Int {
        ((try? await tab.webView?.evaluateJavaScript("+sessionStorage.loads || 0")) as? Int) ?? -1
    }

    private func stopped(_ tab: Tab) async throws -> SitePrompt {
        _ = try await tab.webView?.evaluateJavaScript("location.href = '/loop.html'; 1")
        let asked = await eventually(timeout: 20) { tab.prompts.contains { $0.key == BrowserState.reloadLoopPromptKey } }
        XCTAssertTrue(asked, "the loop was stopped and the tab asks what to do")
        return try XCTUnwrap(tab.prompts.first { $0.key == BrowserState.reloadLoopPromptKey })
    }

    func testALoopingPageIsStoppedAndStaysStopped() async throws {
        let tab = try await start()
        let prompt = try await stopped(tab)
        XCTAssertNil(prompt.alwaysTitle, "not a sign-in provider's page: nothing to sign out of")
        let count = await loads(tab)
        XCTAssertLessThanOrEqual(count, ReloadLoopDetector.limit)
        try await Task.sleep(nanoseconds: 600_000_000) // the page retries every 40 ms
        let later = await loads(tab)
        XCTAssertEqual(later, count, "the page's retries are stopped too")
        XCTAssertTrue(tab.prompts.contains { $0 === prompt }, "the bar is still up")

        // "Leave It" keeps it stopped.
        wired.browser.answer(prompt, .deny, in: tab)
        try await Task.sleep(nanoseconds: 400_000_000)
        let left = await loads(tab)
        XCTAssertEqual(left, count)
        XCTAssertTrue(tab.prompts.isEmpty, "and doesn't ask again")

        // The user's own Reload isn't the page's retry: it loads, and the loop (still there) is
        // caught again.
        wired.browser.reload(tab, in: wired.tabs)
        let again = await eventually(timeout: 20) { tab.prompts.contains { $0.key == BrowserState.reloadLoopPromptKey } }
        XCTAssertTrue(again, "Reload went through, and the loop was stopped again")
        let reloaded = await loads(tab)
        XCTAssertGreaterThan(reloaded, count)
    }

    func testABarThatGoesWithItsPageLeavesNothingStopped() async throws {
        let tab = try await start()
        let prompt = try await stopped(tab)
        // The tab gets a new web view (hibernated and shown again, moved, reloaded for memory).
        wired.browser.reloadInNewProcess(tab)
        XCTAssertFalse(tab.prompts.contains { $0 === prompt })
        XCTAssertFalse(tab.reloadLoop.isStopped, "no page is held stopped without a bar saying so")
        let again = await eventually(timeout: 20) { tab.prompts.contains { $0.key == BrowserState.reloadLoopPromptKey } }
        XCTAssertTrue(again, "the loop goes on in the new web view and is stopped again")
    }

    func testAReloadLoopOnAnAddressWithAFragmentIsStopped() async throws {
        let tab = try await start()
        _ = try await tab.webView?.evaluateJavaScript("location.href = '/reloader.html#/login'; 1")
        let asked = await eventually(timeout: 20) { tab.prompts.contains { $0.key == BrowserState.reloadLoopPromptKey } }
        XCTAssertTrue(asked)
    }

    func testTryAgainStartsFromThePageBeforeTheLoop() async throws {
        let tab = try await start()
        let prompt = try await stopped(tab)
        // The cause went away (here: the cookie), so the retry gets through.
        _ = try await tab.webView?.evaluateJavaScript("document.cookie = 'sid=; path=/; max-age=0'; 1")
        wired.browser.answer(prompt, .allow, in: tab)
        try await wired.waitForLoad(tab, path: "/start.html")
        _ = try await tab.webView?.evaluateJavaScript("location.href = '/loop.html'; 1")
        try await wired.waitForLoad(tab, path: "/loop.html")
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(tab.prompts.isEmpty, "no loop this time")
    }

    func testSigningOutClearsTheProvidersCookiesAndTriesAgain() async throws {
        let identity = #"""
            "providers":[{"id":"idp","name":"Contoso ID","domains":["127.0.0.1"],"names":["sid"],"sessionNames":["sid"],"builtIn":false}],
            "accounts":[{"id":"idp-work","providerID":"idp","name":"Work"}],"shared":{"idp":"idp-work"}
            """#
        let tab = try await start(identity: identity)
        // A cookie of the provider's that isn't part of the shared sign-in.
        _ = try await tab.webView?.evaluateJavaScript("document.cookie = 'ctx=1; path=/; max-age=3600'; 1")
        let saved = await eventually { self.wired.browser.vault.records(for: "idp-work")?.contains { $0.name == "sid" } == true }
        XCTAssertTrue(saved, "the session is the saved sign-in")
        let prompt = try await stopped(tab)
        XCTAssertEqual(prompt.alwaysTitle, "Sign Out of Contoso ID & Try Again")
        wired.browser.answer(prompt, .always, in: tab)
        try await wired.waitForLoad(tab, path: "/start.html")
        let cookies = try await XCTUnwrap(tab.webView).configuration.websiteDataStore.httpCookieStore.allCookies()
        XCTAssertEqual(cookies.filter { $0.domain == "127.0.0.1" }.map(\.name), [], "the session and the attempt's own cookies are gone")
        XCTAssertEqual(wired.browser.vault.records(for: "idp-work")?.count ?? 0, 0, "and the saved sign-in with them")
        _ = try await tab.webView?.evaluateJavaScript("location.href = '/loop.html'; 1")
        try await wired.waitForLoad(tab, path: "/loop.html")
        try await Task.sleep(nanoseconds: 1_500_000_000) // past the sync's next scan
        XCTAssertTrue(tab.prompts.isEmpty, "signed out: the page no longer loops")
        XCTAssertEqual(wired.browser.vault.records(for: "idp-work")?.count ?? 0, 0, "and nothing brought the sign-in back")
    }
}
