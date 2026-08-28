import XCTest
@testable import InfinittyKit

final class UpdaterIntegrityTests: XCTestCase {
    func testTrustedGitHubAssetURLs() throws {
        let ok = try XCTUnwrap(URL(
            string: "https://github.com/jasonkneen/infinitty/releases/download/v0.2.7/infinitty-0.2.7-macos.tar.gz"))
        XCTAssertTrue(UpdaterIntegrity.isTrustedDownloadURL(ok))
        let otherRepo = try XCTUnwrap(URL(
            string: "https://github.com/evil/infinitty/releases/download/v1/x.tar.gz"))
        XCTAssertFalse(UpdaterIntegrity.isTrustedDownloadURL(otherRepo))
        let http = try XCTUnwrap(URL(string: "http://github.com/jasonkneen/infinitty/a"))
        XCTAssertFalse(UpdaterIntegrity.isTrustedDownloadURL(http))
    }

    func testParsesPublishedDigestFiles() {
        XCTAssertEqual(
            UpdaterIntegrity.parseSHA256File(
                "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef  infinitty.tar.gz\n"),
            "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")
        XCTAssertNil(UpdaterIntegrity.parseSHA256File("not-a-digest"))
    }

    func testSHA256MatchesKnownVector() {
        XCTAssertEqual(
            UpdaterIntegrity.sha256Hex(of: Data("abc".utf8)),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
}
