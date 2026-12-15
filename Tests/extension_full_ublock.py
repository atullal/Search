#!/usr/bin/env python3
"""Check full uBlock Origin's HTTP request decisions in an isolated Search.

Build Search and run this with the path to an upstream `make chromium` output.
"""
import json
import os
import shutil
import sys
import tempfile
import time
from pathlib import Path
from urllib.parse import quote

import split_view as sv

sv.use("full-ublock")
BLOCKED = "/search-full-ublock-blocked.js"
ALLOWED = "/search-full-ublock-allowed.js"
REWRITTEN = "/search-full-ublock-rewrite.js"


class Fixture(sv.H):
    requests = []

    def do_GET(self):
        self.requests.append(self.path)
        if self.path in (BLOCKED, ALLOWED) or self.path.startswith(REWRITTEN):
            body = b"window.loadedScripts = (window.loadedScripts || 0) + 1;"
            if self.path.startswith(REWRITTEN):
                body = b"window.queryRewriteLoaded = true;"
            content_type = "text/javascript"
        elif self.path == "/coverage":
            body = (f'<!doctype html><title>Coverage</title>'
                    f'<iframe src="/child"></iframe><iframe src="http://localhost:{sv.srv.server_port}/cross"></iframe>'
                    f'<iframe src="/denied-frame"></iframe>'
                    f'<script src="/replaced.js" onload="window.replaced=true"></script>'
                    f'<script>fetch("/denied-fetch").then(() => window.fetched=true, () => window.fetched=false)</script>').encode()
            content_type = "text/html"
        elif self.path in ("/child", "/cross"):
            body = (f'<!doctype html><script src="{self.path}-blocked.js"></script>'
                    f'<script src="{self.path}-allowed.js"></script>').encode()
            content_type = "text/html"
        elif self.path.partition("?")[0].endswith(".js"):
            body = b"window.unexpected = true;"
            content_type = "text/javascript"
        elif self.path.startswith("/fixture-"):
            body = (f'<!doctype html><title>Full uBlock fixture</title><p class="probe-hide">Hide me</p>'
                    f'<script src="{BLOCKED}"></script><script src="{ALLOWED}"></script>'
                    f'<script src="{REWRITTEN}?search_tracking=1&keep=2"></script>').encode()
            content_type = "text/html"
        else:
            return super().do_GET()
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)


def until(check, timeout=30):
    deadline = time.monotonic() + timeout
    last_error = None
    while time.monotonic() < deadline:
        try:
            if result := check():
                return result
        except RuntimeError as error:
            last_error = error
        time.sleep(0.2)
    raise RuntimeError(f"Timed out waiting for the request probe after {timeout}s") from last_error


def fixture(name, private=False):
    Fixture.requests.clear()
    path = f"fixture-{name}"
    tab = sv.sp("private", url=f"{sv.BASE}/{path}")["activeID"] if private else sv.page(path)
    rendering = until(lambda: sv.ev(tab, """document.readyState === 'complete' && document.title === 'Full uBlock fixture' &&
        JSON.stringify({ scripts: window.loadedScripts || 0, hidden: getComputedStyle(document.querySelector('.probe-hide')).display === 'none' })"""))
    return json.loads(rendering), Fixture.requests.copy()


def main(folder):
    test = sv.T()
    sv.srv.RequestHandlerClass = Fixture
    try:
        sv.setup()
        sv.launch()
        before, requests = fixture("before")
        test.ok("with uBlock absent both scripts reach the server and run", before["scripts"] == 2 and BLOCKED in requests, (before, requests))
        sv.cmd({"do": "ext-folder", "path": str(folder), "yes": True})
        extension = until(lambda: next((item for item in sv.cmd({"do": "extensions"})["extensions"]
                                        if item["loaded"] and item["name"].startswith("uBlock Origin")), None))
        page = sv.cmd({"do": "ext-page", "id": extension["id"], "path": "1p-filters.html"})["id"]
        until(lambda: sv.ev(page, "document.readyState === 'complete' && !!globalThis.vAPI?.messaging"))
        filters = json.dumps("\n".join([
            f"|{sv.BASE}{BLOCKED}|$script",
            f"||127.0.0.1:{sv.srv.server_port}{REWRITTEN}$removeparam=search_tracking",
            "127.0.0.1##.probe-hide",
            "/child-blocked.js|$script", "/cross-blocked.js|$script",
            "/denied-frame|$subdocument", "/denied-fetch|$xmlhttprequest",
            "||example.com/blocked-by-search$xmlhttprequest",
            "/replaced.js|$script,redirect=noop.js", "/burst-*$xmlhttprequest",
        ]) + "\n")
        # A newly installed background page may still be initializing
        # when the dashboard opens. Only retry the read-only handshake.
        for attempt in range(3):
            sv.ev(page, """vAPI.messaging.send('dashboard', {what: 'getLists'})
                .then(lists => window.readyForFilters = !!lists?.userFiltersPath); 1""")
            try:
                until(lambda: sv.ev(page, "!!window.readyForFilters"), 30)
                break
            except RuntimeError:
                if attempt == 2:
                    raise
                print("    Waiting for the uBlock dashboard to finish starting")
                sv.ev(page, "window.reloading = true; location.reload(); 1")
                until(lambda: sv.ev(page, "!window.reloading && document.readyState === 'complete' && !!globalThis.vAPI?.messaging"))
        sv.ev(page, f"""(async () => {{
            window.stage = 'write';
            await vAPI.messaging.send('dashboard', {{what: 'writeUserFilters', content: {filters}, enabled: true}});
            window.stage = 'reload';
            await vAPI.messaging.send('dashboard', {{what: 'reloadAllFilters'}});
            window.stage = 'read';
            window.filtersApplied = (await vAPI.messaging.send('dashboard', {{what: 'readUserFilters'}}))?.content;
        }})().catch(error => window.stage = String(error)); 1""")
        try:
            until(lambda: BLOCKED in (sv.ev(page, "window.filtersApplied || ''") or ""), 60)
        except RuntimeError:
            print("Filter installation stopped at", sv.ev(page, "window.stage"))
            raise
        unselected, requests = fixture("unselected")
        test.ok("the installed extension needs an explicit opt-in", BLOCKED in requests, requests)
        select = {"do": "ext-blocking", "id": extension["id"]}
        test.ok("opt-in selects the installed copy", sv.cmd(dict(select, on=True))["selected"] == extension["id"])
        after, requests = fixture("after")
        test.ok("cosmetic filtering hides the matching element", after["hidden"], after)
        test.ok("full uBlock prevents its matching script request from reaching the server", BLOCKED not in requests, requests)
        test.ok("the allowed script loads and runs", ALLOWED in requests and after["scripts"] == 1, (after, requests))
        test.ok("uBlock removes its matching URL parameter before the request reaches the server",
                f"{REWRITTEN}?keep=2" in requests and not any("search_tracking" in path for path in requests), requests)
        Fixture.requests.clear()
        coverage = sv.page("coverage")
        until(lambda: sv.ev(coverage, "document.readyState === 'complete' && typeof window.fetched === 'boolean'"))
        requests = Fixture.requests.copy()
        for frame in ("/child", "/cross"):
            test.ok(f"filter scripts in {frame} while allowing other scripts",
                    frame + "-blocked.js" not in requests and frame + "-allowed.js" in requests, requests)
        test.ok("a subdocument filter stops the frame itself", "/denied-frame" not in requests, requests)
        test.ok("a blocked fetch fails without reaching the server",
                not sv.ev(coverage, "window.fetched") and "/denied-fetch" not in requests, requests)
        test.ok("uBlock's noop.js replaces a script locally",
                "/replaced.js" not in requests and sv.ev(coverage, "window.replaced === true && !window.unexpected"), requests)
        start = time.monotonic()
        sv.ev(coverage, """Promise.allSettled(Array.from({length: 100}, (_, i) => fetch('/burst-' + i)))
            .then(results => window.burst = results.filter(r => r.status === 'rejected').length); 1""")
        until(lambda: sv.ev(coverage, "typeof window.burst === 'number'"))
        leaked = [path for path in Fixture.requests if path.startswith("/burst-")]
        test.ok("all 100 simultaneous fetches fail before leaving WebKit", sv.ev(coverage, "window.burst") == 100 and not leaked, leaked[:5])
        print(f"    Burst finished within {time.monotonic() - start:.3f}s", sv.cmd(select))
        test.ok("no request timeouts reported", not sv.cmd(select)["warning"])
        # Use the exact script that was blocked above. The allowed first
        # URL contains only the escaped path, and must actually return a 302.
        first_hop = "/go?to=" + quote(BLOCKED, safe="")
        sv.ev(coverage, f"""const redirected = document.createElement('script');
            redirected.src = {json.dumps(first_hop)};
            redirected.onerror = () => window.redirect = 'blocked';
            redirected.onload = () => window.redirect = 'allowed';
            document.head.append(redirected); 1""")
        outcome = until(lambda: sv.ev(coverage, "window.redirect || ''"))
        test.ok("a redirect target is checked before the second hop",
                outcome == "blocked" and first_hop in Fixture.requests and BLOCKED not in Fixture.requests,
                (outcome, Fixture.requests))
        if os.environ.get("SEARCH_TEST_HTTPS"):
            secure = sv.sp("open", url="https://example.com/")["resultID"]
            until(lambda: sv.ev(secure, "location.origin === 'https://example.com' && document.readyState === 'complete'"))
            sv.ev(secure, """Promise.allSettled([fetch('/'), fetch('/blocked-by-search')])
                .then(r => window.outcomes = r.map(v => v.status).join(',')); 1""")
            result = until(lambda: sv.ev(secure, "window.outcomes || ''"))
            test.ok("a trusted HTTPS page can fetch its root while the filtered fetch fails", result == "fulfilled,rejected", result)
        private, requests = fixture("private", private=True)
        test.ok("the experimental bridge leaves private tabs alone", private["scripts"] == 2 and BLOCKED in requests, (private, requests))
        site_access = sv.cmd({"do": "ext-sites", "id": extension["id"], "mode": "some", "hosts": ["example.com"], "url": sv.BASE})
        restricted, requests = fixture("restricted")
        test.ok("the experiment respects the extension's host grants", site_access["reaches"] is False and restricted["scripts"] == 2
                and BLOCKED in requests, (site_access, restricted, requests))
        sv.cmd({"do": "ext-sites", "id": extension["id"], "mode": "all"})
        sv.quit()
        Fixture.requests.clear()
        sv.launch(link=f"{sv.BASE}/fixture-startup")
        until(lambda: ALLOWED in Fixture.requests and any(path.startswith(REWRITTEN) for path in Fixture.requests))
        test.ok("the first page opened on restart uses saved filters",
                BLOCKED not in Fixture.requests and f"{REWRITTEN}?keep=2" in Fixture.requests, (Fixture.requests, sv.cmd(select)))
        sv.cmd({"do": "ext-enable", "id": extension["id"], "on": False})
        disabled, requests = fixture("disabled")
        test.ok("disabling uBlock restores both scripts", disabled["scripts"] == 2 and BLOCKED in requests, (disabled, requests))
    finally:
        sv.finish()
    test.done()
    return bool(test.failed)


if __name__ == "__main__":
    if len(sys.argv) != 2 or not (Path(sys.argv[1]) / "manifest.json").is_file():
        sys.exit("Pass the path to a built, unpacked full uBlock Origin Chromium extension.")
    # The hidden test app has no file picker to grant it access to a
    # checkout under Documents. Give it a disposable copy of the build.
    with tempfile.TemporaryDirectory(prefix="search-ublock-test-") as directory:
        folder = Path(directory) / "uBlock"
        shutil.copytree(Path(sys.argv[1]).resolve(), folder, symlinks=True)
        sys.exit(main(folder))
