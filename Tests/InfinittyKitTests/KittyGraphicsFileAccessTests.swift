import XCTest
@testable import InfinittyKit

final class KittyGraphicsFileAccessTests: XCTestCase {
    func testRejectsTraversalOutOfTemp() {
        XCTAssertFalse(
            KittyGraphicsFileAccess.isTrustedTemporaryFile(at: "/tmp/../etc/passwd"))
        XCTAssertFalse(
            KittyGraphicsFileAccess.isTrustedTemporaryFile(
                at: "/tmp/../Users/shared/secret"))
    }

    func testRejectsHomePathThatContainsTheOldSubstringBypass() {
        XCTAssertFalse(
            KittyGraphicsFileAccess.isTrustedTemporaryFile(
                at: "/Users/nobody/tty-graphics-protocol/id_ed25519"))
    }

    func testReadsAndDeletesOnlyATrustedTempFile() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("kitty-\(UUID().uuidString).bin")
        let payload = Data("kitty-pixels".utf8)
        try payload.write(to: url)
        XCTAssertTrue(KittyGraphicsFileAccess.isTrustedTemporaryFile(at: url.path))
        let read = KittyGraphicsFileAccess.readFile(
            at: url.path, deleteAfter: true, maxBytes: 1024)
        XCTAssertEqual(read, payload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testDoesNotReadAFileOutsideTemp() throws {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".infinitty-kitty-probe-\(UUID().uuidString)")
        try Data("secret".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(
            KittyGraphicsFileAccess.readFile(
                at: url.path, deleteAfter: true, maxBytes: 1024))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }
}
