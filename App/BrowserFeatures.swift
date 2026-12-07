import AppKit
import BrowserData
import Network
import WebKit

/// Viewing features on top of tabs: scripts every web view gets, the link context menu,
/// hibernation, zoom, find and print.
extension BrowserState {
    // MARK: - Scripts

    /// The notification shim and the context-menu reporter, once per content controller (a popup
    /// shares its opener's).
    func configure(_ controller: WKUserContentController) {
        notifications.install(in: controller)
        guard !controller.userScripts.contains(where: { $0.source == BrowserWebView.contextScript }) else { return }
        controller.addUserScript(WKUserScript(source: BrowserWebView.contextScript, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false, in: notifications.world))
        controller.add(contextReporter, contentWorld: notifications.world, name: BrowserWebView.contextHandler)
        controller.addUserScript(WKUserScript(source: PageErrorReporter.source, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false, in: notifications.world))
        controller.add(pageErrorReporter, contentWorld: notifications.world, name: PageErrorReporter.handlerName)
        sensitiveFieldReporter.browser = self
        controller.addUserScript(WKUserScript(source: SensitiveFieldReporter.source, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: notifications.world))
        controller.add(sensitiveFieldReporter, contentWorld: notifications.world, name: SensitiveFieldReporter.handlerName)
    }

    // MARK: - Link context menu

    func contextItems(for webView: BrowserWebView, element: BrowserWebView.ContextElement) -> BrowserWebView.ContextMenuItems {
        guard let (window, tabs, tab) = owner(of: webView) else { return .init() }
        var items = BrowserWebView.ContextMenuItems()
        if let link = element.link {
            items.openLink = openLinkItems(for: webView) { [weak self, weak webView] space in
                guard let webView else { return }
                self?.openLink(link, from: webView, in: space)
            }
            if ["http", "https"].contains(link.scheme?.lowercased() ?? "") {
                items.downloadLink = ActionItem("Download Linked File") { [weak self, weak webView] in
                    guard let webView else { return }
                    self?.startDownload(link, from: webView, askWhere: false)
                }
            }
        }
        if let image = element.image {
            if ["http", "https"].contains(image.scheme?.lowercased() ?? "") {
                items.openImage = ActionItem("Open Image in New Tab") { [weak self] in
                    self?.openTab(in: window, space: tabs.spaceID, url: image, select: false) { layout, id in
                        layout.insert(id, after: tab.id)
                    }
                }
            }
            items.saveImage = ActionItem("Save Image As…") { [weak self, weak webView] in
                guard let webView else { return }
                self?.startDownload(image, from: webView, askWhere: true)
            }
        }
        return items
    }

    /// "Open Link in New Tab" and "Open Link in Space ▸" (when there's another space). `open`
    /// gets the space picked, or nil for a tab next to this one.
    func openLinkItems(for webView: BrowserWebView, open: @escaping (String?) -> Void) -> [NSMenuItem] {
        guard let (_, tabs, _) = owner(of: webView) else { return [] }
        var items: [NSMenuItem] = [ActionItem("Open Link in New Tab") { open(nil) }]
        let others = spaces.filter { $0.id != tabs.spaceID }
        if !others.isEmpty {
            let sub = NSMenu()
            for space in others {
                let item = ActionItem(space.def.name) { open(space.id) }
                item.image = StripContentView.swatch(Palette.nsColor(space.def.color))
                sub.addItem(item)
            }
            let item = NSMenuItem(title: "Open Link in Space", action: nil, keyEquivalent: "")
            item.submenu = sub
            items.append(item)
        }
        return items
    }

    /// Opens a link from a page's context menu: in the background next to its tab, or in another
    /// space, which is then shown.
    func openLink(_ link: URL, from webView: WKWebView, in spaceID: String?) {
        guard let (window, tabs, tab) = owner(of: webView) else { return }
        guard let spaceID else {
            openTab(in: window, space: tabs.spaceID, url: link, select: false) { layout, id in
                layout.insert(id, after: tab.id)
            }
            return
        }
        guard let target = space(spaceID) else { return }
        openTab(in: window, space: target.id, url: link)
        select(target, in: window)
    }

    /// The save panel for "Save Image As…", as a sheet on the page's window.
    func chooseSaveLocation(name: String, webView: WKWebView?) async -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.directoryURL = downloads.folder
        panel.canCreateDirectories = true
        let window = webView?.window ?? currentWindow?.window
        let response: NSApplication.ModalResponse
        if let window, window.attachedSheet == nil {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = panel.runModal()
        }
        return response == .OK ? panel.url : nil
    }

    // MARK: - Hibernation

    /// Unloads tabs that have been in the background for `hibernateAfter` (`idleFor`), keeping
    /// their history: never Keep alive tabs, a popup and its opener while both are open, a tab with
    /// a dialog or question waiting, or one using the camera or microphone or playing media.
    /// Beyond `maxLoadedBackgroundTabs` such tabs, the least recently shown are unloaded sooner,
    /// once they've been in the background for `loadedTabGrace`, so visiting every tab of a big
    /// session doesn't keep every page in memory for half an hour. The same goes for the largest
    /// of them while ordinary pages hold more than `pageMemoryBudget` (`trimToMemoryBudget`).
    func hibernateIdleTabs(now: Date = Date(), idleFor limit: TimeInterval = BrowserState.hibernateAfter) {
        var loaded: [Tab] = []
        var going = Set<UUID>()
        for window in windows {
            for tabs in window.spaces.values {
                for tab in tabs.ordered {
                    let visible = window.activeSpaceID == tabs.spaceID && tabs.layout.selected == tab.id
                    if visible {
                        tab.lastShown = now
                        continue
                    }
                    guard tab.webView != nil, canHibernate(tab) else { continue }
                    if now.timeIntervalSince(tab.lastShown) >= limit {
                        hibernate(tab)
                        going.insert(tab.id)
                    } else if !mayNotify(tab) {
                        // A site allowed to notify keeps its half hour, so its notifications
                        // keep coming.
                        loaded.append(tab)
                    }
                }
            }
        }
        let extra = loaded.sorted { $0.lastShown > $1.lastShown }.dropFirst(Self.maxLoadedBackgroundTabs)
        for tab in extra where now.timeIntervalSince(tab.lastShown) >= Self.loadedTabGrace {
            hibernate(tab)
            going.insert(tab.id)
        }
        // However few they are, the pages left may be heavy ones.
        trimToMemoryBudget(loaded, going: going, now: now)
    }

    /// Unloads a background tab unless it's playing media (asked of WebKit first).
    func hibernate(_ tab: Tab) {
        guard let webView = tab.webView else { return }
        webView.requestMediaPlaybackState { [weak self, weak tab, weak webView] state in
            MainActor.assumeIsolated {
                guard let self, let tab, let webView, tab.webView === webView, state != .playing,
                      self.canHibernate(tab), self.owner(of: tab) != nil, !self.isVisible(tab) else { return }
                NSLog("iSmith: hibernating \(tab.url?.host ?? "a tab")")
                self.notifications.forget(webView)
                self.passwords?.forget(webView)
                self.passwordUI.webViewChanged(webView)
                tab.unload()
                self.scheduleRefresh()
            }
        }
    }

    /// Whether the tab's site is allowed to show notifications.
    func mayNotify(_ tab: Tab) -> Bool {
        guard let url = tab.webView?.url ?? tab.url, let origin = WebNotifications.originKey(url) else { return false }
        return (try? data?.sites.decision(.notifications, origin: origin)) == .allow
    }

    /// Whether a tab is the one on screen in its window.
    func isVisible(_ tab: Tab) -> Bool {
        guard let (window, tabs) = owner(of: tab) else { return false }
        return window.activeSpaceID == tabs.spaceID && tabs.layout.selected == tab.id
    }

    /// How long a background tab stays loaded at the current memory pressure: `hibernateAfter`
    /// normally, `pressureIdle` while macOS warns of pressure, and not at all while it's critical.
    /// The minute timer uses it, so a long warning keeps unloading tabs as they go idle.
    var hibernationIdleLimit: TimeInterval {
        if pressure.contains(.critical) { return 0 }
        if pressure.contains(.warning) { return Self.pressureIdle }
        return Self.hibernateAfter
    }

    /// macOS reports a new memory pressure level (it only reports changes).
    func memoryPressureChanged(_ event: DispatchSource.MemoryPressureEvent, now: Date = Date()) {
        pressure = event
        guard event.contains(.warning) || event.contains(.critical) else { return }
        NSLog("iSmith: memory pressure; unloading background tabs idle for \(Int(hibernationIdleLimit)) s")
        hibernateIdleTabs(now: now, idleFor: hibernationIdleLimit)
    }

    func watchMemoryPressure() -> DispatchSourceMemoryPressure {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            MainActor.assumeIsolated {
                guard let self, let event = source?.data else { return }
                self.memoryPressureChanged(event)
            }
        }
        source.activate()
        return source
    }

    func canHibernate(_ tab: Tab) -> Bool {
        guard let webView = tab.webView, !tab.keepAlive, !tab.isBuilding, !isLinked(tab), !agentRecentlyUsed(tab),
              tab.pendingDialogs.isEmpty, !tab.showingDialog, tab.prompts.isEmpty, tab.passwordOffer == nil,
              // An edit since the page loaded may be unsaved (a work item, a review comment).
              (webView as? BrowserWebView)?.editedSinceLoad != true else { return false }
        return webView.cameraCaptureState == .none && webView.microphoneCaptureState == .none
    }

    // MARK: - Failed loads

    /// Loads that failed for want of a network: background and Keep alive tabs try again (each
    /// minute, and when the network comes back); a page on screen showing "can't open" tries
    /// again when the network comes back.
    func retryFailedLoads(networkReturned: Bool) {
        for tab in windows.flatMap(\.allTabs) {
            guard let webView = tab.webView else { continue }
            if tab.retryURL != nil || tab.certificateProblem != nil { tab.reloadLoop.reset() }
            if let url = tab.retryURL {
                tab.retryURL = nil
                webView.load(URLRequest(url: url))
            } else if networkReturned, let problem = tab.certificateProblem, !problem.isCertificate {
                tab.certificateProblem = nil
                webView.load(URLRequest(url: problem.url))
            }
        }
    }

    /// Watches the network so failed loads retry when it comes back.
    func watchNetwork() -> NWPathMonitor {
        let monitor = NWPathMonitor()
        var online = true
        monitor.pathUpdateHandler = { [weak self] path in
            let now = path.status == .satisfied
            DispatchQueue.main.async {
                defer { online = now }
                guard now, !online else { return }
                self?.retryFailedLoads(networkReturned: true)
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.scottsmith.ismith.network"))
        return monitor
    }

    // MARK: - Zoom

    static let zoomSteps: [CGFloat] = [0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3]

    /// ⌘+ / ⌘− / ⌘0: steps the page zoom and remembers it for the site; other open tabs on the
    /// same site follow.
    func zoom(_ tab: Tab, by direction: Int) {
        guard let webView = tab.webView, let host = webView.url?.host?.lowercased() else { return }
        let current = webView.pageZoom
        let next: CGFloat
        switch direction {
        case 0: next = 1
        case 1...: next = Self.zoomSteps.first { $0 > current + 0.001 } ?? Self.zoomSteps.last!
        default: next = Self.zoomSteps.last { $0 < current - 0.001 } ?? Self.zoomSteps.first!
        }
        try? data?.sites.setZoom(next == 1 ? nil : Double(next), host: host)
        for other in windows.flatMap(\.allTabs) where other.webView?.url?.host?.lowercased() == host {
            other.webView?.pageZoom = next
            other.zoom = next
        }
    }

    /// The site's saved zoom, applied when a page commits.
    func applyZoom(to webView: WKWebView, tab: Tab) {
        let saved = webView.url?.host.flatMap { try? data?.sites.zoom(host: $0.lowercased()) } ?? nil
        let factor = CGFloat(saved ?? 1)
        if webView.pageZoom != factor { webView.pageZoom = factor }
        tab.zoom = factor
    }

    // MARK: - Find

    /// ⌘F: shows the find bar and focuses it.
    func showFind(in window: WindowState) {
        guard let tab = window.active?.selected else { return }
        tab.findShown = true
        window.findFocusRequests.send()
    }

    /// Finds the next (or previous) match of the find bar's text.
    func find(_ tab: Tab, backwards: Bool = false) {
        guard let webView = tab.webView, !tab.findText.isEmpty else {
            tab.findResult = nil
            return
        }
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        configuration.caseSensitive = false
        configuration.wraps = true
        let text = tab.findText
        webView.find(text, configuration: configuration) { [weak tab] result in
            guard let tab, tab.findText == text else { return }
            tab.findResult = result.matchFound
        }
    }

    func hideFind(_ tab: Tab) {
        tab.findShown = false
        tab.findResult = nil
        if let webView = tab.webView {
            // Clears the highlighted match.
            webView.evaluateJavaScript("window.getSelection && window.getSelection().removeAllRanges()", in: nil, in: .defaultClient)
            webView.window?.makeFirstResponder(webView)
        }
    }

    // MARK: - Print

    /// ⌘P: the page through the standard print panel, as a sheet.
    func print(_ tab: Tab) {
        guard let webView = tab.webView, let window = webView.window else { return }
        let info = NSPrintInfo.shared.copy() as! NSPrintInfo
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        let operation = webView.printOperation(with: info)
        operation.jobTitle = tab.title
        // WebKit's print view needs a frame, or pages come out blank.
        operation.view?.frame = webView.bounds
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }
}

/// Before the app has a Notification Center poster (and in tests that don't set one).
@MainActor
final class NoNotificationPoster: WebNotificationPoster {
    func post(_ notification: WebNotification) {}
    func remove(ids: [String]) {}
    func requestAuthorization() {}
}
