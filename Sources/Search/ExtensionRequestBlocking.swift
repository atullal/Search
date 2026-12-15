import AppKit
import WebKit

/// WebKit's inspector can pause a page's HTTP loads before they go out. Use
/// that hook for full uBlock Origin's blocking onBeforeRequest listener.
@available(macOS 15.4, *)
@MainActor
final class ExtensionRequestBlocking: NSObject, WKScriptMessageHandlerWithReply {
    static let setting = "extensions.experimentalRequestBlocking"
    private static let handler = "searchRequestDecision"
    private static let active = NSHashTable<ExtensionRequestBlocking>.weakObjects()

    private weak var tab: Tab?
    private weak var page: PageView?
    private weak var frontend: WKWebView?
    private var arming: Task<Void, Never>?
    private var ready = false

    static func supports(_ item: Installed) -> Bool {
        guard item.name.hasPrefix("uBlock Origin"), let context = Extensions.shared.contexts[item.id],
              let permissions = context.webExtension.manifest["permissions"] as? [String] else { return false }
        return permissions.contains("webRequestBlocking")
    }

    static func stop() {
        for bridge in active.allObjects { bridge.disconnect() }
    }

    private static func context(for tab: Tab) -> WKWebExtensionContext? {
        let extensions = Extensions.shared
        guard Store.settings.bool(forKey: setting), !tab.shy, tab.carriesExtensions else { return nil }
        let contexts = extensions.installed.filter { $0.enabled && supports($0) }
            .compactMap { extensions.contexts[$0.id] }
        guard contexts.count == 1 else { return nil }
        return contexts.first
    }

    static func prepare(_ tab: Tab, view: PageView, url: URL, then load: @escaping @MainActor () -> Void) {
        guard ["http", "https"].contains(url.scheme), context(for: tab) != nil else { return load() }
        if let bridge = view.requestBlocking as? ExtensionRequestBlocking, bridge.ready, bridge.frontend != nil { return load() }
        let bridge = (view.requestBlocking as? ExtensionRequestBlocking) ?? ExtensionRequestBlocking(tab: tab, page: view)
        view.requestBlocking = bridge
        if bridge.arming == nil {
            bridge.arming = Task { [weak bridge] in await bridge?.connect() }
        }
        // A WebKit process that fails to start must not delay navigation.
        var waiting = true
        let finish: @MainActor () -> Void = {
            guard waiting else { return }
            waiting = false
            load()
        }
        Task { [weak bridge] in
            await bridge?.arming?.value
            finish()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) { finish() }
    }

    private init(tab: Tab, page: PageView) {
        self.tab = tab
        self.page = page
        super.init()
        Self.active.add(self)
    }

    private func connect() async {
        defer { arming = nil }
        guard let page else { return }
        // Start the page process on its initial blank document so even the
        // first real navigation can be seen by the inspector.
        Web.inspector(page.configuration.preferences)
        _ = try? await page.evaluateJavaScript("void 0")
        let getter = NSSelectorFromString("_inspector")
        let connect = NSSelectorFromString("connect")
        let frontendGetter = NSSelectorFromString("inspectorWebView")
        guard !Task.isCancelled, page.responds(to: getter),
              let inspector = page.perform(getter)?.takeUnretainedValue() as? NSObject,
              inspector.responds(to: connect), inspector.responds(to: frontendGetter) else { return }
        inspector.perform(connect)
        for _ in 0..<24 {
            guard !Task.isCancelled, self.page != nil, let tab, Self.context(for: tab) != nil else { return }
            if let view = inspector.perform(frontendGetter)?.takeUnretainedValue() as? WKWebView,
               view !== page, Self.inspectorPage(view.url) {
                if frontend !== view {
                    frontend = view
                    view.configuration.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: Self.handler)
                }
                if (try? await view.callAsyncJavaScript(Self.setup, arguments: [:], contentWorld: .page)) as? Bool == true {
                    if !Task.isCancelled { ready = true }
                    return
                }
            }
            try? await Task.sleep(for: .milliseconds(30))
        }
        disconnect()
    }

    private func disconnect() {
        arming?.cancel()
        ready = false
        guard let frontend else { return }
        self.frontend = nil
        frontend.evaluateJavaScript("window.__searchRequestBlocking?.stop()")
        frontend.configuration.userContentController.removeScriptMessageHandler(forName: Self.handler, contentWorld: .page)
    }

    private static func inspectorPage(_ address: URL?) -> Bool {
        guard let address, address.lastPathComponent == "Main.html" else { return false }
        if address.scheme == "inspector-resource" { return address.host()?.isEmpty != false && address.path == "/Main.html" }
        return address.isFileURL && address.path.hasPrefix("/System/") && address.path.contains("/WebInspectorUI.framework/")
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        guard message.webView === frontend, message.frameInfo.isMainFrame, Self.inspectorPage(message.frameInfo.request.url),
              let tab, let context = Self.context(for: tab), let tabURL = tab.address,
              let request = message.body as? [String: String], let address = request["url"],
              let url = URL(string: address), ["http", "https"].contains(url.scheme),
              let document = request["documentURL"].flatMap(URL.init(string:)),
              ["http", "https"].contains(document.scheme), context.isLoaded else { return replyHandler(false, nil) }
        let adapter = Extensions.shared.adapter(for: tab)
        let index = adapter.indexInWindow(for: context)
        let getter = NSSelectorFromString("_backgroundWebView")
        guard index != NSNotFound, context.hasAccess(to: url, in: adapter), context.hasAccess(to: document, in: adapter),
              context.responds(to: getter), let background = context.perform(getter)?.takeUnretainedValue() as? WKWebView,
              background.url?.scheme == context.baseURL.scheme, background.url?.host == context.baseURL.host else {
            return replyHandler(false, nil)
        }
        background.callAsyncJavaScript("return await globalThis.__searchRequestDecision?.(request, tabURL, index) ?? null;",
                                       arguments: ["request": request, "tabURL": tabURL.absoluteString, "index": index],
                                       in: nil, in: .page) { result in
            guard let decision = (try? result.get()) as? [String: Any] else { return replyHandler(nil, nil) }
            if decision["cancel"] as? Bool == true { return replyHandler(["cancel": true], nil) }
            // The inspector changes the in-flight request. Reusing that
            // request across origins could forward headers to a different site.
            // Leave redirects that need WebKit's normal navigation machinery
            // to a future network-process implementation.
            if let proposed = decision["redirect"] as? String, let redirect = URL(string: proposed),
               Self.queryRewrite(from: url, to: redirect, method: request["method"]) {
                return replyHandler(["redirect": redirect.absoluteString], nil)
            }
            replyHandler(nil, nil)
        }
    }

    private static func queryRewrite(from: URL, to: URL, method: String?) -> Bool {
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
    let inflight = 0;
    function dispatch(message) {
        const agent = this.target?.NetworkAgent;
        const data = message.params;
        if (mode.active && agent && data && installed.has(this.target)) {
            if (message.method === 'Network.requestWillBeSent') {
                pending.set(this.target.identifier + ':' + data.requestId,
                    {frameId: data.frameId, type: data.type, documentURL: data.documentURL});
                if (pending.size > 512) pending.delete(pending.keys().next().value);
            } else if (message.method === 'Network.requestIntercepted') {
                const key = this.target.identifier + ':' + data.requestId;
                const info = pending.get(key);
                pending.delete(key);
                const resume = () => agent.interceptContinue.invoke({requestId: data.requestId, stage:'request'}).catch(() => {});
                const mainFrame = WI.networkManager?.mainFrame?.id;
                const url = data.request?.url;
                if (url && WI.networkManager?.localResourceOverridesForURL?.(url)?.some(rule => !rule.disabled && rule.networkStage === 'request'))
                    return prior.apply(this, arguments);
                if (!info || info.frameId !== mainFrame || !info.documentURL || !url || inflight >= 64) {
                    resume();
                    return;
                }
                const type = types[info.type] ?? 'other';
                const details = {requestId: String(data.requestId), url, type,
                    documentURL: info.documentURL, method: String(data.request.httpMethod ?? data.request.method ?? 'GET')};
                try { details.initiator = new URL(info.documentURL).origin; } catch {}
                inflight++;
                let timer;
                Promise.race([window.webkit.messageHandlers.searchRequestDecision.postMessage(details),
                    new Promise(resolve => { timer = setTimeout(() => resolve(false), 150); })])
                    .catch(() => null).then(decision => {
                        clearTimeout(timer);
                        inflight--;
                        if (mode.active && decision?.cancel === true)
                            return agent.interceptRequestWithError.invoke({requestId: data.requestId, errorType: 'General'}).catch(resume);
                        if (mode.active && decision?.redirect && agent.interceptWithRequest)
                            return agent.interceptWithRequest.invoke({requestId: data.requestId, url: decision.redirect}).catch(resume);
                        return resume();
                    });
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
        if (entry?.type === WI.TargetType?.Page || entry?.type === WI.TargetType?.WebPage) install(entry);
    };
    const removed = event => installed.delete(event.data?.target);
    if (events?.TargetAdded) manager?.addEventListener(events.TargetAdded, added, mode);
    if (events?.TargetRemoved) manager?.addEventListener(events.TargetRemoved, removed, mode);
    mode.stop = () => {
        mode.active = false;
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
