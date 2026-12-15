import AppKit
import WebKit

/// WebKit's inspector can pause a page's HTTP loads before they go out. Use
/// that hook for full uBlock Origin's blocking onBeforeRequest listener.
@available(macOS 15.4, *)
@MainActor
final class ExtensionRequestBlocking: NSObject, WKScriptMessageHandlerWithReply {
    private static let handler = "searchRequestDecision"
    private static let active = NSHashTable<ExtensionRequestBlocking>.weakObjects()
    private weak var tab: Tab?
    private weak var page: PageView?
    private weak var frontend: WKWebView?
    private weak var background: WKWebView?
    private weak var context: WKWebExtensionContext?
    private weak var adapter: ExtensionTab?
    private weak var ownedInspector: NSObject?
    private let token = UUID().uuidString
    private var tabID: Int?
    private var arming: Task<Void, Never>?
    private var ready = false
    private typealias Reply = @MainActor (Any?, String?) -> Void
    private var waiting: [UUID: Reply] = [:]

    static func supports(_ item: Installed) -> Bool {
        guard ["uBlock Origin", "uBlock Origin development build"].contains(item.name),
              let manifest = Extensions.shared.contexts[item.id]?.webExtension.manifest,
              manifest["manifest_version"] as? Int == 2,
              (manifest["background"] as? [String: Any])?["page"] as? String == "background.html",
              let permissions = manifest["permissions"] as? [String] else { return false }
        return Set(permissions).isSuperset(of: ["tabs", "webRequest", "webRequestBlocking"])
    }

    static func stop() {
        for bridge in active.allObjects { bridge.disconnect() }
    }

    private static func selected(for tab: Tab) -> WKWebExtensionContext? {
        let extensions = Extensions.shared
        guard !tab.shy, tab.carriesExtensions, let id = extensions.blockingID,
              let item = extensions.installed.first(where: { $0.id == id && $0.enabled }),
              supports(item), let context = extensions.contexts[id], context.isLoaded else { return nil }
        return context
    }

    private static func background(in context: WKWebExtensionContext) -> WKWebView? {
        let getter = NSSelectorFromString("_backgroundWebView")
        guard context.responds(to: getter),
              let view = context.perform(getter)?.takeUnretainedValue() as? WKWebView,
              view.url?.scheme == context.baseURL.scheme, view.url?.host == context.baseURL.host else { return nil }
        return view
    }

    static func prepare(_ tab: Tab, view: PageView, url: URL, then load: @escaping @MainActor () -> Void) {
        guard ["http", "https"].contains(url.scheme), let context = selected(for: tab),
              context.hasAccess(to: url, in: Extensions.shared.adapter(for: tab)) else { return load() }
        if let old = view.requestBlocking as? ExtensionRequestBlocking {
            if old.ready, old.context === context, old.adapter === Extensions.shared.adapter(for: tab), let frontend = old.frontend, inspectorPage(frontend.url),
               let background = old.background, background === Self.background(in: context) { return load() }
            old.disconnect()
        }
        let bridge = ExtensionRequestBlocking(tab: tab, page: view, context: context)
        view.requestBlocking = bridge
        var waiting = true
        let finish: @MainActor () -> Void = { [weak bridge] in
            guard waiting else { return }
            waiting = false
            if let bridge, !bridge.ready, bridge.page?.requestBlocking === bridge {
                Extensions.shared.missedRequest("Request blocking couldn’t start on a tab. Reload it to try again.")
                bridge.disconnect()
            }
            load()
        }
        bridge.arming = Task { [weak bridge] in
            await bridge?.connect()
            bridge?.arming = nil
            finish()
        }
        // Navigation must also finish if a WebKit process stops responding.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { finish() }
    }

    private init(tab: Tab, page: PageView, context: WKWebExtensionContext) {
        self.tab = tab
        self.page = page
        self.context = context
        super.init()
        Self.active.add(self)
    }

    private func connect() async {
        guard let page, let context, let tab else { return }
        Web.inspector(page.configuration.preferences)
        _ = try? await page.evaluateJavaScript("void 0")
        let getter = NSSelectorFromString("_inspector")
        let connect = NSSelectorFromString("connect")
        let frontendGetter = NSSelectorFromString("inspectorWebView")
        guard !Task.isCancelled, page.responds(to: getter),
              let inspector = page.perform(getter)?.takeUnretainedValue() as? NSObject,
              inspector.responds(to: connect), inspector.responds(to: frontendGetter) else { return }
        if Self.flag("isConnected", on: inspector) == false { ownedInspector = inspector }
        inspector.perform(connect)
        // Resolve WebKit's numeric tab ID once per view and context. Reuse
        // the devtools matcher, which rejects ambiguous overlapping windows.
        for _ in 0..<60 {
            guard !Task.isCancelled, page.requestBlocking === self, Self.selected(for: tab) === context else { return }
            if tabID == nil, let view = Self.background(in: context),
               context.openTabs.contains(Extensions.shared.adapter(for: tab)),
               let places = try? await view.callAsyncJavaScript(
                  "if (!globalThis.__searchBlockingReady) return []; " + ExtensionDevtools.probeScript,
                  arguments: [:], contentWorld: .page) as? [[String: Any]] {
                let matches = places.filter { ExtensionShims.located($0, context: context, owner: .shared) === tab }
                if matches.count == 1 {
                    adapter = Extensions.shared.adapter(for: tab)
                    tabID = matches.first?["id"] as? Int
                    background = view
                }
            }
            guard !Task.isCancelled else { return }
            if tabID != nil, let view = inspector.perform(frontendGetter)?.takeUnretainedValue() as? WKWebView,
               view !== page, Self.inspectorPage(view.url) {
                if frontend !== view {
                    removeHandler()
                    frontend = view
                    view.configuration.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: Self.handler)
                }
                if (try? await view.callAsyncJavaScript(Self.setup, arguments: [:], contentWorld: .page)) as? Bool == true {
                    guard !Task.isCancelled, let tabID, let background else { return }
                    let registered = try? await background.callAsyncJavaScript(
                        "return globalThis.__searchBlockingTab?.(id, token, true);",
                        arguments: ["id": tabID, "token": token], contentWorld: .page)
                    ready = !Task.isCancelled && registered as? Bool == true
                    return
                }
            }
            try? await Task.sleep(for: .milliseconds(30))
        }
    }

    private static func flag(_ name: String, on inspector: NSObject) -> Bool? {
        let selector = NSSelectorFromString(name)
        guard inspector.responds(to: selector) else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(inspector.method(for: selector), to: Getter.self)(inspector, selector)
    }

    private func removeHandler() {
        guard let frontend else { return }
        self.frontend = nil
        frontend.evaluateJavaScript("window.__searchRequestBlocking?.stop()")
        frontend.configuration.userContentController.removeScriptMessageHandler(forName: Self.handler, contentWorld: .page)
    }

    func disconnect() {
        arming?.cancel()
        ready = false
        let outstanding = waiting
        waiting.removeAll()
        for reply in outstanding.values { reply(nil, nil) }
        if let tabID, let background {
            background.callAsyncJavaScript("globalThis.__searchBlockingTab?.(id, token, false);",
                                           arguments: ["id": tabID, "token": token], in: nil, in: .page, completionHandler: nil)
        }
        tabID = nil
        removeHandler()
        // A visible inspector belongs to the user, as does one that was
        // connected before this tab opted in.
        if let inspector = ownedInspector, Self.flag("isVisible", on: inspector) == false {
            let close = NSSelectorFromString("close")
            if inspector.responds(to: close) { inspector.perform(close) }
        }
        ownedInspector = nil
        if page?.requestBlocking === self { page?.requestBlocking = nil }
        Self.active.remove(self)
    }

    private static func inspectorPage(_ address: URL?) -> Bool {
        guard let address, address.lastPathComponent == "Main.html" else { return false }
        if address.scheme == "inspector-resource" { return address.host()?.isEmpty != false && address.path == "/Main.html" }
        return address.isFileURL && address.path.hasPrefix("/System/") && address.path.contains("/WebInspectorUI.framework/")
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        guard message.webView === frontend, message.frameInfo.isMainFrame, Self.inspectorPage(message.frameInfo.request.url),
              let tab, let context, let tabID, let page, page === tab.built, page.requestBlocking === self,
              let request = message.body as? [String: String] else { return replyHandler(nil, nil) }
        if request["missed"] != nil {
            Extensions.shared.missedRequest("Some requests passed through without a decision from uBlock Origin.")
            return replyHandler(nil, nil)
        }
        guard let address = request["url"], let url = URL(string: address),
              let document = request["documentURL"].flatMap(URL.init(string:)), let top = tab.address else {
            return replyHandler(nil, nil)
        }
        guard granted(url, document: document, top: top) else { return replyHandler(nil, nil) }
        guard let background, Self.background(in: context) === background else {
            Extensions.shared.missedRequest("uBlock Origin’s background page stopped. Reload the tab to reconnect.")
            disconnect()
            return replyHandler(nil, nil)
        }
        // Hidden inspector timers can be suspended. Own the deadline here,
        // independently of the frontend's fallback. Only one path can take
        // the reply, even after a late decision or extension teardown.
        let key = UUID()
        waiting[key] = replyHandler
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let reply = self?.waiting.removeValue(forKey: key) else { return }
            Extensions.shared.missedRequest("uBlock Origin timed out. Some requests passed through.")
            reply(nil, nil)
        }
        background.callAsyncJavaScript("return await globalThis.__searchRequestDecision?.(request, tabID);",
                                       arguments: ["request": request, "tabID": tabID], in: nil, in: .page) { [weak self, weak background] result in
            guard let self, let replyHandler = self.waiting.removeValue(forKey: key) else { return }
            guard let context = self.context, let background, Self.background(in: context) === background,
                  self.granted(url, document: document, top: top) else { return replyHandler(nil, nil) }
            guard let decision = (try? result.get()) as? [String: Any], decision["unavailable"] == nil else {
                Extensions.shared.missedRequest("uBlock Origin didn’t answer a request. Reload the tab to reconnect.")
                return replyHandler(nil, nil)
            }
            if decision["cancel"] as? Bool == true { return replyHandler(["cancel": true], nil) }
            guard let proposed = decision["redirect"] as? String else { return replyHandler(nil, nil) }
            // Never replay a request at another origin or forward its credentials.
            if let redirect = URL(string: proposed) {
                if Self.queryRewrite(from: url, to: redirect, method: request["method"]) {
                    return replyHandler(["redirect": redirect.absoluteString], nil)
                }
                if request["method"] == "GET", let resource = Self.resource(redirect, type: request["type"],
                                                                            document: document, context: context) {
                    return replyHandler(resource, nil)
                }
            }
            Extensions.shared.missedRequest("WebKit couldn’t apply a redirect requested by uBlock Origin.")
            replyHandler(nil, nil)
        }
    }

    private func granted(_ url: URL, document: URL, top: URL) -> Bool {
        guard let tab, let page, page.requestBlocking === self, page === tab.built, !tab.shy,
              let context, context.isLoaded, let adapter, adapter === Extensions.shared.adapter(for: tab),
              adapter.indexInWindow(for: context) != NSNotFound else { return false }
        let access = Extensions.shared.siteAccess(context.uniqueIdentifier)
        let click = Extensions.shared.clickGrants[context.uniqueIdentifier]?[tab.id]?.host
        return [url, document, top].allSatisfy { address in
            guard let host = SiteAccess.site(of: address), address.user == nil, address.password == nil else { return false }
            return (access.covers(host) || host == click) && context.hasAccess(to: address, in: adapter)
        }
    }

    private static func resource(_ target: URL, type: String?, document: URL, context: WKWebExtensionContext) -> [String: String]? {
        guard let id = target.host, id == context.baseURL.host, target.scheme == context.baseURL.scheme,
              ExtensionRedirectPolicy.allows(target: target, sourceOrigin: document, manifest: context.webExtension.manifest, fromRule: true),
              let path = ExtensionDevtools.normalized(target.path), path.hasPrefix("web_accessible_resources/"),
              path.split(separator: "/").count == 2 else { return nil }
        let mime: String
        switch (type, target.pathExtension) {
        case ("script", "js"): mime = "text/javascript"
        case ("stylesheet", "css"): mime = "text/css"
        case ("image", "gif"): mime = "image/gif"
        case ("image", "png"): mime = "image/png"
        case ("media", "mp3"): mime = "audio/mpeg"
        case ("media", "mp4"): mime = "video/mp4"
        default: return nil
        }
        guard let file = ExtensionPageScript.file(path, in: Extensions.folder(for: id)),
              let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, let size = info.fileSize, size <= 256 * 1024,
              let bytes = try? Data(contentsOf: file), bytes.count == size else { return nil }
        return ["content": bytes.base64EncodedString(), "mimeType": mime]
    }

    static func queryRewrite(from: URL, to: URL, method: String?) -> Bool {
        guard method == "GET" || method == "HEAD", var original = URLComponents(url: from, resolvingAgainstBaseURL: false),
              let replacement = URLComponents(url: to, resolvingAgainstBaseURL: false),
              replacement.user == nil, replacement.password == nil,
              original.percentEncodedQuery != replacement.percentEncodedQuery else { return false }
        original.percentEncodedQuery = replacement.percentEncodedQuery
        return original == replacement
    }

    private static let setup = #"""
    if (globalThis.__searchRequestBlocking?.active) return true;
    const hook = globalThis.InspectorBackend?.Connection?.prototype;
    const targets = () => [WI.pageTarget, WI.mainTarget, WI.backendTarget];
    const target = globalThis.WI && targets().find(t => t?.hasCommand?.('Network.addInterception'));
    if (!hook?._dispatchEvent || !target || !window.webkit?.messageHandlers?.searchRequestDecision) return false;
    const prior = hook._dispatchEvent;
    const rule = {url: '^https?://[^/]', stage: 'request', isRegex: true, caseSensitive: true};
    const types = {Document: 'main_frame', Stylesheet: 'stylesheet', Image: 'image', Font: 'font',
                   Script: 'script', XHR: 'xmlhttprequest', Fetch: 'xmlhttprequest', Media: 'media', Ping: 'ping'};
    const mode = {active: true};
    const pending = new Map();
    const installed = new Set();
    const manager = WI.targetManager;
    const events = WI.TargetManager?.Event;
    const paused = new Map();
    const frameIDs = new Map();
    let nextFrame = 1;
    let reported = false;
    const send = details => window.webkit.messageHandlers.searchRequestDecision.postMessage(details);
    function missed() {
        if (reported || !mode.active) return;
        reported = true;
        try { send({missed: 'true'}).catch(() => {}); } catch {}
    }
    function frameID(id) {
        if (id === WI.networkManager.mainFrame?.id) return 0;
        if (!frameIDs.has(id)) frameIDs.set(id, nextFrame++);
        return frameIDs.get(id);
    }
    function dispatch(message) {
        const agent = this.target?.NetworkAgent;
        const data = message.params;
        if (mode.active && agent && data && installed.has(this.target)) {
            const key = this.target.identifier + ':' + data.requestId;
            if (message.method === 'Network.requestWillBeSent') {
                pending.set(key, {frameId: data.frameId, type: data.type, documentURL: data.documentURL,
                    redirected: !!data.redirectResponse && /^https?:/.test(data.request?.url)});
                if (pending.size > 2048) pending.delete(pending.keys().next().value);
            } else if (message.method === 'Network.loadingFinished' || message.method === 'Network.loadingFailed') {
                // Some redirects finish inside the network process without
                // another request interception. Never count them as filtered.
                if (pending.get(key)?.redirected && message.method === 'Network.loadingFinished') missed();
                pending.delete(key);
            } else if (message.method === 'Page.frameDetached') {
                frameIDs.delete(data.frameId);
            } else if (message.method === 'Network.requestIntercepted') {
                const info = pending.get(key);
                pending.delete(key);
                const requestId = data.requestId;
                const resume = () => agent.interceptContinue.invoke({requestId, stage: 'request'}).catch(() => {});
                const url = data.request?.url;
                // A developer's own local override takes precedence.
                if (url && WI.networkManager?.localResourceOverridesForURL?.(url)?.some(rule => !rule.disabled && rule.networkStage === 'request'))
                    return prior.apply(this, arguments);
                if (!info?.frameId || !url || !WI.networkManager?.mainFrame || paused.size >= 1024 || paused.has(key)) {
                    missed();
                    resume();
                    return;
                }
                let timer;
                const finish = decision => {
                    if (paused.get(key) !== finish) return;
                    paused.delete(key);
                    clearTimeout(timer);
                    const fallback = () => { missed(); return resume(); };
                    try {
                        if (mode.active && decision?.cancel === true)
                            return agent.interceptRequestWithError.invoke({requestId, errorType: 'General'}).catch(fallback);
                        if (mode.active && decision?.redirect)
                            return agent.interceptWithRequest.invoke({requestId, url: decision.redirect}).catch(fallback);
                        if (mode.active && decision?.mimeType)
                            return agent.interceptRequestWithResponse.invoke({requestId, content: decision.content,
                                base64Encoded: true, mimeType: decision.mimeType, status: 200, statusText: 'OK',
                                headers: {'Content-Type': decision.mimeType, 'Cache-Control': 'no-store'}}).catch(fallback);
                        return resume();
                    } catch { return fallback(); }
                };
                paused.set(key, finish);
                const failed = () => { if (paused.get(key) === finish) { missed(); finish(); } };
                timer = setTimeout(failed, 1500);
                try {
                    const frame = WI.networkManager.frameForIdentifier?.(info.frameId);
                    const id = frameID(info.frameId);
                    const parent = id === 0 ? null : frame?.parentFrame ?? WI.networkManager.mainFrame;
                    const type = info.type === 'Document' && id !== 0 ? 'sub_frame' : types[info.type] ?? 'other';
                    const documentURL = (type === 'sub_frame' ? parent?.mainResource?.url : info.documentURL) || info.documentURL || url;
                    const details = {requestId: String(requestId), url, type, documentURL,
                        frameId: String(id), parentFrameId: String(parent ? frameID(parent.id) : -1),
                        method: String(data.request.httpMethod ?? data.request.method ?? 'GET')};
                    if (type !== 'main_frame') details.initiator = new URL(documentURL).origin;
                    send(details).then(finish, failed);
                } catch { failed(); }
                return;
            }
        }
        return prior.apply(this, arguments);
    }
    hook._dispatchEvent = dispatch;
    async function install(entry) {
        if (!mode.active || !entry?.hasCommand?.('Network.addInterception') || installed.has(entry)) return false;
        installed.add(entry);
        try {
            await entry.NetworkAgent.setInterceptionEnabled.invoke({enabled: true}).catch(error => {
                if (!/already enabled/i.test(String(error))) throw error;
            });
            if (!mode.active || !installed.has(entry)) return false;
            await entry.NetworkAgent.addInterception.invoke(rule);
            if (!mode.active) await entry.NetworkAgent.removeInterception.invoke(rule).catch(() => {});
            return mode.active;
        } catch {
            installed.delete(entry);
            return false;
        }
    }
    const added = event => {
        const entry = event.data?.target;
        if (entry?.type === WI.TargetType?.Page || entry?.type === WI.TargetType?.WebPage) install(entry).then(ok => { if (!ok) missed(); });
    };
    const removed = event => {
        const entry = event.data?.target;
        if (!installed.delete(entry)) return;
        const prefix = entry.identifier + ':';
        for (const [key, release] of paused) if (key.startsWith(prefix)) release();
        for (const key of pending.keys()) if (key.startsWith(prefix)) pending.delete(key);
    };
    if (events?.TargetAdded) manager?.addEventListener(events.TargetAdded, added, mode);
    if (events?.TargetRemoved) manager?.addEventListener(events.TargetRemoved, removed, mode);
    mode.stop = () => {
        mode.active = false;
        for (const release of paused.values()) release();
        frameIDs.clear();
        if (hook._dispatchEvent === dispatch) hook._dispatchEvent = prior;
        if (events?.TargetAdded) manager?.removeEventListener(events.TargetAdded, added, mode);
        if (events?.TargetRemoved) manager?.removeEventListener(events.TargetRemoved, removed, mode);
        for (const entry of installed) {
            entry.NetworkAgent.removeInterception.invoke(rule).catch(() => {});
        }
        installed.clear();
        pending.clear();
    };
    globalThis.__searchRequestBlocking = mode;
    if (await install(target)) return true;
    mode.stop();
    return false;
    """#
}
