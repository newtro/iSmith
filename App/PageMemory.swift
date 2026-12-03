import AppKit
import Darwin
import WebKit

/// What a page's web content process holds in memory, as Activity Monitor counts it.
struct PageFootprint: Equatable {
    var pid: pid_t
    var bytes: UInt64
}

/// Reads the memory of the WebKit process behind a web view.
enum PageMemory {
    /// The web view's content process. WebKit has no public way to ask; nil when it has none
    /// (the page crashed or hasn't started) or a later WebKit drops the property.
    @MainActor
    static func processID(of webView: WKWebView) -> pid_t? {
        let key = "_webProcessIdentifier"
        guard webView.responds(to: NSSelectorFromString(key)),
              let pid = (webView.value(forKey: key) as? NSNumber)?.int32Value, pid > 0 else { return nil }
        return pid
    }

    /// The physical footprint of a process.
    static func footprint(of pid: pid_t) -> UInt64? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? info.ri_phys_footprint : nil
    }

    @MainActor
    static func measure(_ tab: Tab) -> PageFootprint? {
        guard let webView = tab.webView, let pid = processID(of: webView), let bytes = footprint(of: pid) else { return nil }
        return PageFootprint(pid: pid, bytes: bytes)
    }
}

extension BrowserState {
    /// The background tabs hibernation may unload can hold this much between them; past it, the
    /// largest are unloaded first. Pages it can't unload (on screen, Keep alive, in a call) don't
    /// count, or two heavy windows would cost every background tab its place.
    static let pageMemoryBudget: UInt64 = 500 << 20
    /// The background tabs shown most recently stay loaded whatever the budget says, so going
    /// back and forth between a few heavy pages doesn't reload them each time.
    static let budgetExemptTabs = 2
    /// A Keep alive page this large is loaded afresh when nobody is using it: mail and chat
    /// pages grow for as long as they stay open.
    static let keepAliveRecycleSize: UInt64 = 600 << 20
    /// It has been off screen and untouched for this long first.
    static let keepAliveRecycleIdle: TimeInterval = 10 * 60
    /// A page typed in since it loaded waits this long without a click or key instead: mail
    /// drafts save themselves, but a half-filled form may not have.
    static let keepAliveRecycleEditedIdle: TimeInterval = 2 * 60 * 60
    /// And it's left alone for this long after, however large it gets again (a page that is
    /// simply that large isn't reloaded all day).
    static let keepAliveRecycleGap: TimeInterval = 4 * 60 * 60

    // MARK: - Memory budget

    /// Unloads background tabs, the largest first, while they hold more than `pageMemoryBudget`
    /// between them. `candidates` are the background tabs hibernation may unload; `going` are
    /// tabs this pass is already unloading.
    func trimToMemoryBudget(_ candidates: [Tab], going: Set<UUID>, now: Date) {
        var total: UInt64 = 0
        var sizes: [UUID: UInt64] = [:]
        var seen = Set<pid_t>()
        for tab in candidates where !going.contains(tab.id) {
            guard let page = pageFootprint(tab) else { continue }
            sizes[tab.id] = page.bytes
            // Tabs that share a process are counted once.
            if seen.insert(page.pid).inserted { total += page.bytes }
        }
        guard total > Self.pageMemoryBudget else { return }
        let eligible = candidates.sorted { $0.lastShown > $1.lastShown }.dropFirst(Self.budgetExemptTabs)
            .filter { !going.contains($0.id) && now.timeIntervalSince($0.lastShown) >= Self.loadedTabGrace && sizes[$0.id] != nil }
            .sorted { sizes[$0.id]! > sizes[$1.id]! }
        for tab in eligible {
            guard total > Self.pageMemoryBudget, let bytes = sizes[tab.id] else { break }
            NSLog("iSmith: background pages hold \(total >> 20) MB; unloading \(tab.url?.host ?? "a tab") (\(bytes >> 20) MB)")
            hibernate(tab)
            total = total > bytes ? total - bytes : 0
        }
    }

    // MARK: - Keep alive recycling

    /// Loads afresh every Keep alive page that has grown past `keepAliveRecycleSize` while nobody
    /// is using it. The page comes back where it was, in a new process.
    func recycleLargeKeepAliveTabs(now: Date = Date()) {
        for tab in windows.flatMap(\.allTabs) where canRecycle(tab, now: now) {
            guard let page = pageFootprint(tab), page.bytes >= Self.keepAliveRecycleSize else { continue }
            recycle(tab, bytes: page.bytes, now: now)
        }
    }

    /// Whether a Keep alive tab may be loaded afresh now: nobody can see it or has touched it for
    /// a while, nothing in it is waiting for an answer, and it isn't in a call.
    func canRecycle(_ tab: Tab, now: Date) -> Bool {
        // Only the pages kept alive automatically (mail and chat): one you set to Keep alive
        // yourself may be running something that a reload would end.
        guard let webView = tab.webView, tab.keepAlive, tab.appliedKeepAlive == true, recyclesWhenLarge(webView.url ?? tab.url),
              !tab.isBuilding, !webView.isLoading,
              !tab.crashed, !isLinked(tab), !agentRecentlyUsed(tab, now: now),
              tab.pendingDialogs.isEmpty, !tab.showingDialog, tab.prompts.isEmpty, tab.passwordOffer == nil,
              webView.cameraCaptureState == .none, webView.microphoneCaptureState == .none else { return false }
        if let recycled = tab.recycledAt, now.timeIntervalSince(recycled) < Self.keepAliveRecycleGap { return false }
        if isOnScreen(tab) { return false }
        // A tab selected in a window that can't be seen (minimized, covered, another desktop) is
        // shown "now" by every pass, so only the time since its last click or key counts for it.
        if !isVisible(tab), now.timeIntervalSince(tab.lastShown) < Self.keepAliveRecycleIdle { return false }
        if let browserView = webView as? BrowserWebView {
            let idle = browserView.editedSinceLoad ? Self.keepAliveRecycleEditedIdle : Self.keepAliveRecycleIdle
            if let input = browserView.lastUserInput, now.timeIntervalSince(input) < idle { return false }
        }
        return true
    }

    /// Whether the user can see the tab's page: selected in its window, and the window is showing.
    func isOnScreen(_ tab: Tab) -> Bool {
        guard isVisible(tab), let (window, _) = owner(of: tab) else { return false }
        return window.window?.occlusionState.contains(.visible) ?? false
    }

    private func recycle(_ tab: Tab, bytes: UInt64, now: Date) {
        guard let webView = tab.webView else { return }
        webView.requestMediaPlaybackState { [weak self, weak tab, weak webView] state in
            MainActor.assumeIsolated {
                // Asked again: the answer came a moment later, and the tab may be on screen by now.
                guard let self, let tab, let webView, tab.webView === webView, state != .playing,
                      let (_, tabs) = self.owner(of: tab), self.canRecycle(tab, now: now) else { return }
                NSLog("iSmith: reloading \(tab.url?.host ?? "a Keep alive tab") in a new process (\(bytes >> 20) MB)")
                Diagnostics.log("recycle tab=\(Diagnostics.id(tab)) \(Diagnostics.page(tab.url)) mb=\(bytes >> 20)")
                tab.recycledAt = now
                self.notifications.forget(webView)
                self.passwords?.forget(webView)
                self.passwordUI.webViewChanged(webView)
                tab.unload()
                self.ensureLoaded(tab, space: tabs.spaceID)
                self.scheduleRefresh()
            }
        }
    }
}
