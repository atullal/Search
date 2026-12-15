#!/usr/bin/env python3
"""Fault injection for the request bridge in a disposable Search profile.

This fixture substitutes a controllable MV2 listener. The separate
extension_full_ublock.py runs the unmodified upstream extension.
"""
import json
import tempfile
import time
from pathlib import Path

from extension_full_ublock import Fixture, sv, until

sv.use("blocking-lifecycle")
MANIFEST = {
    "manifest_version": 2, "name": "uBlock Origin", "version": "1.0",
    "background": {"page": "background.html", "persistent": True},
    "permissions": ["tabs", "webRequest", "webRequestBlocking", "<all_urls>"],
    "web_accessible_resources": ["/web_accessible_resources/*"],
}
BACKGROUND = """
const seen = [];
let release;
chrome.runtime.onMessage.addListener((request, sender, reply) => {
    if (request === 'report') reply(seen);
    if (request === 'release') { release({cancel: true}); reply(true); }
});
chrome.webRequest.onBeforeRequest.addListener(d => {
    const path = new URL(d.url).pathname;
    seen.push({path, id: d.tabId, type: d.type, frame: d.frameId, parent: d.parentFrameId});
    if (path.startsWith('/stall')) return new Promise(() => {});
    if (path === '/late') return new Promise(resolve => { release = resolve; });
    if (path === '/escape.js') return {redirectUrl: chrome.runtime.getURL('/background.js')};
    if (path === '/forward') return {redirectUrl: d.url.replace('127.0.0.1','localhost') + '-sent'};
    if (path === '/deny') return {cancel:true};
}, {urls: ['<all_urls>']}, ['blocking']);
"""


def run(folder):
    test = sv.T()
    sv.srv.RequestHandlerClass = Fixture
    sv.setup()
    try:
        for name, data in {"manifest.json": json.dumps(MANIFEST), "background.js": BACKGROUND,
                           "background.html": '<script src="background.js"></script>', "report.html": "<title>Report</title>"}.items():
            (folder / name).write_text(data)
        sv.launch()
        sv.cmd({"do": "ext-folder", "path": str(folder), "yes": True})
        ext = until(lambda: next((e for e in sv.cmd({"do": "extensions"})["extensions"] if e["loaded"]), None))
        select = {"do": "ext-blocking", "id": ext["id"]}
        sv.cmd(dict(select, on=True))
        page = sv.cmd({"do": "ext-page", "id": ext["id"], "path": "report.html"})["id"]
        until(lambda: sv.ev(page, "document.title === 'Report'"))

        def report():
            sv.ev(page, """window.report=null; chrome.runtime.sendMessage('report', rows => window.report=rows); 1""")
            return json.loads(until(lambda: sv.ev(page, "window.report && JSON.stringify(window.report)")))

        def fetch(tab, path):
            sv.ev(tab, f"""window.result=null; fetch('/{path}').then(() => window.result='loaded',
                () => window.result='denied'); 1""")

        def result(tab):
            try:
                return until(lambda: sv.ev(tab, "window.result"), 15)
            except RuntimeError:
                print("Server requests", Fixture.requests, sv.cmd(select), sv.ev(tab, "document.URL"))
                raise

        def loaded(name):
            tab = sv.page(name)
            until(lambda: sv.ev(tab, f"document.readyState === 'complete' && location.pathname === '/{name}'"))
            return tab

        first = loaded("same")
        second = loaded("same")
        fetch(first, "first")
        fetch(second, "second")
        test.ok("both tabs can finish allowed fetches", result(first) == result(second) == "loaded")
        rows = report()
        ids = {r["id"] for r in rows if r["path"] in ("/first", "/second")}
        test.ok("two tabs showing the same URL have distinct WebKit IDs", len(ids) == 2, rows)
        test.ok("one listener invocation for each allowed request",
                sum(r["path"] in ("/first", "/second") for r in rows) == 2, rows)
        fetch(second, "deny")
        test.ok("cancellation stops the request", result(second) == "denied" and "/deny" not in Fixture.requests)
        fetch(second, "stall-timeout")
        test.ok("an unresponsive listener releases the request and reports degraded coverage",
                result(second) == "loaded" and bool(sv.cmd(select)["warning"]))
        fetch(second, "forward")
        test.ok("another origin cannot receive an in-flight request", result(second) == "loaded"
                and "/forward" in Fixture.requests and "/forward-sent" not in Fixture.requests, Fixture.requests)
        sv.ev(second, """const script = document.createElement('script'); script.src = '/escape.js';
            document.head.append(script); 1""")
        until(lambda: "/escape.js" in Fixture.requests)
        test.ok("undeclared extension resources cannot replace scripts", until(lambda: sv.ev(second, "!!window.unexpected")))
        fetch(second, "stall-off")
        until(lambda: any(r["path"] == "/stall-off" for r in report()))
        start = time.monotonic()
        sv.cmd(dict(select, on=False))
        test.ok("switching off releases a paused request before the timeout",
                result(second) == "loaded" and time.monotonic() - start < 0.8)
        fetch(second, "deny")
        test.ok("switching off restores requests on already-open tabs", result(second) == "loaded")
        sv.cmd(dict(select, on=True))
        third = loaded("again")
        fetch(third, "late")
        until(lambda: any(r["path"] == "/late" for r in report()))
        sv.cmd({"do": "ext-sites", "id": ext["id"], "mode": "some", "hosts": ["example.com"]})
        sv.ev(page, "chrome.runtime.sendMessage('release'); 1")
        test.ok("a late decision cannot cancel after permission revocation", result(third) == "loaded")
        sv.cmd({"do": "ext-sites", "id": ext["id"], "mode": "all"})
        fetch(third, "stall-remove")
        until(lambda: any(r["path"] == "/stall-remove" for r in report()))
        sv.cmd({"do": "ext-remove", "id": ext["id"]})
        test.ok("removing the extension releases the request and clears opt-in",
                result(third) == "loaded" and not sv.cmd({"do": "ext-blocking"})["selected"])
    finally:
        sv.finish()
    test.done()
    return bool(test.failed)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="search-request-blocking-") as folder:
        raise SystemExit(run(Path(folder)))
