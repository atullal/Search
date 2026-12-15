#!/usr/bin/env python3
"""Check full uBlock Origin's HTTP request decisions in an isolated Search.

Build Search and run this with the path to an upstream `make chromium` output.
"""
import json
import sys
import time
from pathlib import Path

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
    while time.monotonic() < deadline:
        try:
            if result := check():
                return result
        except RuntimeError:
            pass
        time.sleep(0.2)
    raise RuntimeError("Timed out waiting for the full uBlock Origin probe")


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
        sv.setup(**{"extensions.experimentalRequestBlocking": True})
        sv.launch()
        before, requests = fixture("before")
        test.ok("with uBlock absent both scripts reach the server and run", before["scripts"] == 2 and BLOCKED in requests, (before, requests))
        sv.cmd({"do": "ext-folder", "path": str(folder), "yes": True})
        extension = until(lambda: next((item for item in sv.cmd({"do": "extensions"})["extensions"]
                                        if item["loaded"] and item["name"].startswith("uBlock Origin")), None))
        page = sv.cmd({"do": "ext-page", "id": extension["id"], "path": "1p-filters.html"})["id"]
        until(lambda: sv.ev(page, "typeof vAPI !== 'undefined' && !!vAPI.messaging"))
        filters = json.dumps(f"|{sv.BASE}{BLOCKED}|$script\n||127.0.0.1:{sv.srv.server_port}{REWRITTEN}$removeparam=search_tracking\n127.0.0.1##.probe-hide\n")
        sv.ev(page, f"""(async () => {{
            await vAPI.messaging.send('dashboard', {{what: 'getLists'}});
            await vAPI.messaging.send('dashboard', {{what: 'writeUserFilters', content: {filters}, enabled: true}});
            await vAPI.messaging.send('dashboard', {{what: 'reloadAllFilters'}});
            window.filtersApplied = (await vAPI.messaging.send('dashboard', {{what: 'readUserFilters'}}))?.content;
        }})(); 1""")
        until(lambda: BLOCKED in (sv.ev(page, "window.filtersApplied || ''") or ""), 60)
        after, requests = fixture("after")
        test.ok("full uBlock prevents its matching script request from reaching the server", BLOCKED not in requests, requests)
        test.ok("the allowed script loads and runs", ALLOWED in requests and after["scripts"] == 1, (after, requests))
        test.ok("uBlock removes its matching URL parameter before the request reaches the server",
                f"{REWRITTEN}?keep=2" in requests and not any("search_tracking" in path for path in requests), requests)
        private, requests = fixture("private", private=True)
        test.ok("the experimental bridge leaves private tabs alone", private["scripts"] == 2 and BLOCKED in requests, (private, requests))
        site_access = sv.cmd({"do": "ext-sites", "id": extension["id"], "mode": "some", "hosts": ["example.com"], "url": sv.BASE})
        restricted, requests = fixture("restricted")
        test.ok("the experiment respects the extension's host grants", site_access["reaches"] is False and restricted["scripts"] == 2
                and BLOCKED in requests, (site_access, restricted, requests))
        sv.cmd({"do": "ext-sites", "id": extension["id"], "mode": "all"})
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
    sys.exit(main(Path(sys.argv[1]).resolve()))
