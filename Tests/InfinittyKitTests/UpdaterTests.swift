import XCTest

@testable import InfinittyKit

final class UpdaterTests: XCTestCase {
    func testDevelopmentBuildsNeverCheckReleaseVersions() {
        XCTAssertFalse(Updater.permitsUpdateChecks(for: nil))
        XCTAssertFalse(Updater.permitsUpdateChecks(for: "dev"))
        XCTAssertFalse(Updater.permitsUpdateChecks(for: "0.2.6-dev"))
        XCTAssertTrue(Updater.permitsUpdateChecks(for: "0.2.6"))
        XCTAssertTrue(Updater.permitsUpdateChecks(for: "0.245.0"))
    }

    func testReleaseAssetsMustBeOnGitHub() throws {
        let trusted = try XCTUnwrap(URL(
            string: "https://github.com/jasonkneen/infinitty/releases/download/v1.0.0/infinitty-1.0.0-macos.tar.gz"))
        XCTAssertTrue(UpdaterIntegrity.isTrustedDownloadURL(trusted))
    }
}
