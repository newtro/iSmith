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
    /// pages grow for as long as they stay open. (Outlook settles near 500 MB within minutes of
    /// loading, so anything lower reloads it for nothing.)
    static let keepAliveRecycleSize: UInt64 = 1024 << 20
    /// No page should need this much. In the background it's unloaded at once; on screen, a bar
    /// offers to reload it.
    static let runawayPageSize: UInt64 = 1536 << 20
    /// "Not Now" on that bar holds for this long.
    static let runawayAskGap: TimeInterval = 30 * 60
    static let runawayPromptKey = "memory"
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

    // MARK: - Runaway pages

    /// Deals with any page holding more than `runawayPageSize`: a background tab that can be
    /// unloaded is, whatever the budget would have spared; the tab on screen gets a bar offering
    /// to reload it (a reload you didn't ask for could lose your place or your work).
    func checkRunawayPages(now: Date = Date()) {
        for tab in windows.flatMap(\.allTabs) where tab.webView != nil && !tab.isBuilding {
            let bar = tab.prompts.first { $0.key == Self.runawayPromptKey }
            // The bar is for the page on screen; in the background it would only keep the tab
            // loaded (a tab with a question waiting isn't unloaded).
            if let bar, !isVisible(tab) { answer(bar, .dismissed, in: tab) }
            guard let page = pageFootprint(tab), page.bytes >= Self.runawayPageSize else { continue }
            guard isVisible(tab) else {
                if canHibernate(tab) {
                    NSLog("iSmith: \(tab.url?.host ?? "a tab") holds \(page.bytes >> 20) MB; unloading it")
                    hibernate(tab)
                }
                continue
            }
            if bar != nil { continue }
            if let asked = tab.memoryAskedAt, now.timeIntervalSince(asked) < Self.runawayAskGap { continue }
            tab.memoryAskedAt = now
            Diagnostics.log("memory tab=\(Diagnostics.id(tab)) \(Diagnostics.page(tab.url)) mb=\(page.bytes >> 20)")
            let size = String(format: "%.1f GB", Double(page.bytes) / Double(1 << 30))
            ask(SitePrompt(key: Self.runawayPromptKey, symbol: "memorychip",
                           message: "This page is using \(size) of memory. Reloading it frees that.",
                           allowTitle: "Reload", denyTitle: "Not Now") { [weak self, weak tab] answer in
                guard let self, let tab, answer != .dismissed else { return }
                // "Not Now" holds from the click, however long the bar was up.
                tab.memoryAskedAt = Date()
                if answer != .deny { self.reloadInNewProcess(tab) }
            }, in: tab)
        }
    }

    /// Loads the tab's page again in a new web view, so the old process and all it held go.
    func reloadInNewProcess(_ tab: Tab) {
        guard let webView = tab.webView, let (_, tabs) = owner(of: tab), !tab.isBuilding else { return }
        notifications.forget(webView)
        passwords?.forget(webView)
        passwordUI.webViewChanged(webView)
        tab.unload()
        ensureLoaded(tab, space: tabs.spaceID)
        scheduleRefresh()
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
              tab.pendingDialogs.isEmpty, !tab.showingDialog, tab.passwordOffer == nil,
              // The memory bar itself (on a page selected in a window nobody can see) doesn't count.
              tab.prompts.allSatisfy({ $0.key == Self.runawayPromptKey }),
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
                      self.owner(of: tab) != nil, self.canRecycle(tab, now: now) else { return }
                NSLog("iSmith: reloading \(tab.url?.host ?? "a Keep alive tab") in a new process (\(bytes >> 20) MB)")
                Diagnostics.log("recycle tab=\(Diagnostics.id(tab)) \(Diagnostics.page(tab.url)) mb=\(bytes >> 20)")
                tab.recycledAt = now
                self.reloadInNewProcess(tab)
            }
        }
    }
}
