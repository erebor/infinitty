import XCTest
@testable import InfinittyKit

final class InfinittyControlAuthTests: XCTestCase {
    override func setUp() {
        InfinittyControlAuth.replaceTokenForTesting("test-token")
    }

    func testReadOnlyCommandsDoNotNeedAToken() {
        let result = InfinittyControlAuth.authorize(
            request: "ping", executablePath: "/usr/bin/python3")
        XCTAssertEqual(result, .success("ping"))
        XCTAssertEqual(
            InfinittyControlAuth.authorize(
                request: "list", executablePath: nil),
            .success("list"))
    }

    func testMutatingCommandFromRandomProcessIsDenied() {
        let result = InfinittyControlAuth.authorize(
            request: "send-line 1 rm -rf /",
            executablePath: "/usr/bin/python3")
        XCTAssertEqual(
            result,
            .failure(InfinittyControlAuth.Failure(message: InfinittyControlAuth.unauthorized)))
    }

    func testBundledMCPPeerIsAllowlisted() {
        let result = InfinittyControlAuth.authorize(
            request: "run 1 echo hi",
            executablePath: "/Applications/Infinitty.app/Contents/MacOS/infinitty-mcp")
        XCTAssertEqual(result, .success("run 1 echo hi"))
    }

    func testMatchingTokenAuthorizesAMutation() {
        let result = InfinittyControlAuth.authorize(
            request: "auth test-token send-line 1 ls",
            executablePath: "/usr/bin/curl")
        XCTAssertEqual(result, .success("send-line 1 ls"))
    }

    func testWrongTokenIsDenied() {
        let result = InfinittyControlAuth.authorize(
            request: "auth other send 1 x",
            executablePath: "/usr/bin/curl")
        XCTAssertEqual(
            result,
            .failure(InfinittyControlAuth.Failure(message: InfinittyControlAuth.unauthorized)))
    }
}
