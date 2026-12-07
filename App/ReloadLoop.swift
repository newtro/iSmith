import Foundation
import SignInSync
import WebKit

/// Notices a page that keeps loading itself with nobody touching it: a sign-in page whose saved
/// session the provider no longer accepts reloads several times a second, for ever (Microsoft's
/// `/common/reprocess` after an account moved to another tenant), and the tab can't be used.
///
/// Counted per tab: main-frame loads of the same page (host and path; the query changes on every
/// round) with no click or key press in the page between them. `limit` of them within `window`
/// seconds is a loop. Once stopped, the same page stays stopped until the user acts or the tab
/// goes elsewhere, so the page's own retries can't start it again behind the bar.
struct ReloadLoopDetector {
    static let limit = 12
    static let window: TimeInterval = 8

    private var key: String?
    private var times: [Date] = []
    private var last: URL?
    private var stoppedAt: Date?
    /// The page the tab was on before the looping page first loaded (the link that led to the
    /// sign-in): the place to start again from.
    private(set) var entry: URL?

    static func key(_ url: URL) -> String {
        (url.host?.lowercased() ?? "") + url.path
    }

    /// Whether the page was stopped and nothing has let it go since.
    var isStopped: Bool { stoppedAt != nil }

    /// Records a main-frame load about to start; true if it's one more round of a loop and
    /// should be cancelled. `userInput` is the user's last click or key press in the page.
    /// `committed` is the page the tab is showing.
    mutating func isLoop(_ url: URL, committed: URL? = nil, userInput: Date?, now: Date = Date()) -> Bool {
        let key = Self.key(url)
        defer { last = url }
        guard key == self.key else {
            // Another page: where the tab came from is the way back in. The page on screen if
            // there is one (it's right after going back, too), else the load before this one.
            entry = [committed, last].compactMap { $0 }.first { Self.key($0) != key }
            self.key = key
            times = [now]
            stoppedAt = nil
            return false
        }
        if let userInput, let previous = stoppedAt ?? times.last, userInput > previous {
            // The user asked for this one.
            times = [now]
            stoppedAt = nil
            return false
        }
        if stoppedAt != nil { return true }
        times.append(now)
        times.removeAll { now.timeIntervalSince($0) > Self.window }
        guard times.count >= Self.limit else { return false }
        stoppedAt = now
        times = []
        return true
    }

    /// Starts counting afresh: the user (or the app) asked for the next load, or the page that
    /// was stopped is gone.
    mutating func reset() {
        key = nil
        times = []
        stoppedAt = nil
        last = nil
    }
}

extension BrowserState {
    static let reloadLoopPromptKey = "reload-loop"

    /// Whether a main-frame navigation is one more round of a reload loop. If so the caller
    /// cancels it; the tab shows a bar offering to try again, or (on a sign-in provider's page)
    /// to sign that account out first, which is what clears a session the provider keeps
    /// rejecting.
    func stopsReloadLoop(_ action: WKNavigationAction, in webView: WKWebView) -> Bool {
        guard action.targetFrame?.isMainFrame == true, let (_, tabs, tab) = owner(of: webView) else { return false }
        // Back and Forward are the user's: never a round, and they let a stopped page go.
        if action.navigationType == .backForward {
            tab.reloadLoop.reset()
            return false
        }
        guard let url = action.request.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return false }
        // Moving within the page (a new #fragment) isn't a load.
        if action.navigationType != .reload, url.fragment != nil, let current = webView.url, Self.withoutFragment(url) == Self.withoutFragment(current) {
            return false
        }
        // Already stopped (the bar is up, or was answered "Leave It"): the page's retries are
        // cancelled without asking again.
        let wasStopped = tab.reloadLoop.isStopped
        guard tab.reloadLoop.isLoop(url, committed: webView.url, userInput: (webView as? BrowserWebView)?.lastUserInput) else { return false }
        if !wasStopped {
            Diagnostics.log("reload-loop tab=\(Diagnostics.id(tab)) \(Diagnostics.page(url)) stopped after \(ReloadLoopDetector.limit) loads")
            askAboutReloadLoop(url, tab: tab, space: tabs.spaceID)
        }
        return true
    }

    private static func withoutFragment(_ url: URL) -> String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.fragment = nil
        return parts?.string ?? url.absoluteString
    }

    /// The account the space uses at the sign-in provider that owns `host`, if any.
    func signIn(for host: String?, space spaceID: String) -> (provider: ProviderDef, account: AccountDef)? {
        guard let host, let space = config.space(spaceID) else { return nil }
        return config.bound(space).first { $0.provider.owns(cookieDomain: host) }
    }

    private func askAboutReloadLoop(_ url: URL, tab: Tab, space spaceID: String) {
        let signIn = signIn(for: url.host, space: spaceID)
        let host = url.host
        var message = "This page kept reloading itself, so iSmith stopped it."
        var signOutTitle: String?
        if let signIn {
            let shared = config.spaces(using: signIn.account.id).count > 1
            message += " A saved \(signIn.provider.name) sign-in that's no longer accepted is the usual cause."
            signOutTitle = shared ? "Sign Out of \(config.label(signIn.account)) in Every Space & Try Again"
                : "Sign Out of \(signIn.provider.name) & Try Again"
        }
        ask(SitePrompt(key: Self.reloadLoopPromptKey, symbol: "arrow.triangle.2.circlepath", message: message,
                       allowTitle: "Try Again", denyTitle: "Leave It", alwaysTitle: signOutTitle) { [weak self, weak tab] answer in
            guard let self, let tab else { return }
            // Dismissed: the bar went with its page (the tab moved on, or got a new web view).
            // Nothing is stopped behind a bar that isn't there: a loop that's still going is
            // counted, stopped and asked about again.
            if answer == .dismissed { return tab.reloadLoop.reset() }
            // "Leave It": the page stays stopped until the user loads something.
            guard answer == .allow || answer == .always else { return }
            let target = tab.reloadLoop.entry ?? url
            Task { @MainActor in
                // The account of the space the tab is in now (it may have been moved).
                if answer == .always, let space = self.owner(of: tab)?.1.spaceID,
                   let signIn = self.signIn(for: host, space: space) {
                    await self.signOut(signIn, in: tab)
                }
                tab.reloadLoop.reset()
                guard self.owner(of: tab) != nil, let webView = tab.webView else { return }
                webView.load(URLRequest(url: target))
            }
        }, in: tab)
    }

    /// Signs the account out (in every space that uses it, as "Sign Out Everywhere" does), then
    /// removes what else the provider left in this tab's space: the per-sign-in cookies that
    /// aren't shared, which belong to the attempt that was looping.
    private func signOut(_ signIn: (provider: ProviderDef, account: AccountDef), in tab: Tab) async {
        await manager.signOutEverywhere(signIn.account.id)
        guard let store = tab.webView?.configuration.websiteDataStore.httpCookieStore else { return }
        for cookie in await store.allCookies() where signIn.provider.owns(cookieDomain: cookie.domain) {
            await store.deleteCookie(cookie)
        }
    }
}
