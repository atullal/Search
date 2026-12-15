import XCTest
@testable import Search

/// What an extension that runs can't do here, said in Settings and at
/// install (Extensions.cantDo): requests it can't block (#1208), and
/// WebAssembly in a Manifest V3 extension's pages on macOS 15 (#1383).
@available(macOS 15.4, *)
@MainActor
final class ExtensionLimitsTests: XCTestCase {
    private let bitwarden: [String: Any] = [
        "manifest_version": 3, "name": "Bitwarden",
        "content_security_policy": ["extension_pages": "script-src 'self' 'wasm-unsafe-eval'; object-src 'self'"],
    ]

    func testWebAssemblyIsSaidOnlyOnMacOS15ForManifestV3() {
        XCTAssertNotNil(Extensions.cantDo(bitwarden, macOS: 15)?.range(of: "WebAssembly"), "macOS 15, MV3, asks for it")
        XCTAssertNil(Extensions.cantDo(bitwarden, macOS: 26), "macOS 26 runs it")
        var noWasm = bitwarden
        noWasm["content_security_policy"] = ["extension_pages": "script-src 'self'; object-src 'self'"]
        XCTAssertNil(Extensions.cantDo(noWasm, macOS: 15), "one that doesn't ask for it")
        XCTAssertNil(Extensions.cantDo(["manifest_version": 3, "name": "Plain"], macOS: 15), "nor one with no policy")
        let v2: [String: Any] = ["manifest_version": 2, "content_security_policy": "script-src 'self' 'wasm-unsafe-eval'; object-src 'self'"]
        XCTAssertNil(Extensions.cantDo(v2, macOS: 15), "Manifest V2's pages run it on 15")
    }

    func testBlockingStillSaidAndBothTogether() {
        let ubo: [String: Any] = ["manifest_version": 2, "name": "uBlock Origin", "permissions": ["webRequest", "webRequestBlocking"]]
        XCTAssertNotNil(Extensions.cantDo(ubo, macOS: 26)?.range(of: "Can’t block requests"))
        var both = bitwarden
        both["permissions"] = ["webRequestBlocking"]
        let said = Extensions.cantDo(both, macOS: 15) ?? ""
        XCTAssertTrue(said.contains("Can’t block requests") && said.contains("WebAssembly"), said)
    }

    func testQueryRewriteKeepsRequestIdentity() throws {
        let source = try XCTUnwrap(URL(string: "https://a.test/file?first=1&second=2"))
        func allowed(_ target: String, method: String = "GET") throws -> Bool {
            ExtensionRequestBlocking.queryRewrite(from: source, to: try XCTUnwrap(URL(string: target)), method: method)
        }
        let cleaned = "https://a.test/file?second=2"
        XCTAssertTrue(try allowed(cleaned))
        XCTAssertTrue(try allowed("https://a.test/file", method: "HEAD"))
        XCTAssertFalse(try allowed(cleaned, method: "POST"))
        for target in [source.absoluteString, "http://a.test/file", "https://b.test/file",
                       "https://a.test:8443/file", "https://a.test/other", "https://a.test/file#fragment",
                       "https://user:pass@a.test/file", "https://a.test/%66ile"] {
            XCTAssertFalse(try allowed(target), target)
        }
    }

    func testOptInStillReportsOtherLimitations() {
        var both = bitwarden
        both["permissions"] = ["webRequestBlocking"]
        let limits = Extensions.cantDo(both, macOS: 15, experimentalRequestBlocking: true) ?? ""
        XCTAssertTrue(limits.contains("WebAssembly"))
        XCTAssertFalse(limits.contains("Can’t block requests"))
    }
}
