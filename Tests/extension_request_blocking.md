# Full uBlock Origin in Search

The opt-in in Settings › Extensions uses the installed Manifest V2 extension.
Load an unpacked Chromium build from a source you trust. Search recognizes
the shape of its manifest, which does not authenticate its publisher. The
switch belongs to one installed copy and is cleared when that copy is
removed. Reload existing tabs after enabling it or reloading the extension.

## Reproduce the checks

On macOS, in a checkout of [uBlock Origin](https://github.com/gorhill/uBlock),
run `make chromium`. The integration fixture was developed against
`7985217429bf342630c118c41bd30d40f79b67e9`. From the Search checkout, run

```sh
SEARCH_SIGN_IDENTITY=- ./build.sh debug
python3 Tests/extension_full_ublock.py ../uBlock/dist/build/uBlock0.chromium
python3 Tests/extension_blocking_lifecycle.py
python3 Tests/extension_load_failure.py
swift test -j 3 --filter Extension
```

Set `SEARCH_TEST_HTTPS=1` for the first Python test to add two same-origin
requests on https://example.com/. This requires internet access. The local
HTTP tests use the server's request log as well as JavaScript results. Each
suite starts a disposable Search profile. Only the lifecycle suite substitutes
a controllable listener so it can delay replies and force errors.

The 302 test is a release gate. The test fails if the server receives
the same script through a redirect that uBlock blocked when requested
directly. Keep that failure visible until WebKit checks every hop.

## Failure behavior

Search resolves the numeric tab ID through the extension's own tabs API
and matches it to a window and tab position. Ambiguous matches are refused.
Search checks the requesting document, top-level page and resource against
site access before dispatch and again before applying the result. Private
tabs are excluded. The listener receives no cookies, headers or request body.

A page can wait up to two seconds for inspector setup after extension
startup. A pending decision has a one-second native deadline and a separate
frontend fallback. A timeout allows the original request. Settings reports
the first detected failure for the selected copy in the session. The warning
cannot detect traffic that WebKit never reports.

Query changes must preserve the rest of a GET or HEAD URL. Only specific
types of public files within the installed extension's web_accessible_resources
folder may replace a GET locally. No second network fetch is made. Arbitrary
redirects and response edits are unsupported.

## Release checks still needed

- Verify the private Web Inspector interfaces on every supported macOS and
  WebKit version and both architectures. Repeat on each WebKit update.
- Test window moves, overlapping windows, process replacement, extension
  updates, page crashes, and simultaneous use of the inspector and its
  local overrides. Check that every paused request resumes exactly once.
- Compare startup latency, CPU and memory for 1, 10 and 50 tabs against the
  same Search build with the switch off. Include a long session with
  repeated navigation, redirects, closing and reopening tabs.
- Validate the missing network paths against a reference browser running
  the same extension and lists. These include worker traffic, WebSocket
  handshakes, response headers, and redirect chains.
