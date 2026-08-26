import AppKit
import InfinittyCommandCore
import XCTest
@testable import InfinittyKit

final class InfinittyCanonicalDomainTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    private func errorCode(_ result: [String: Any]) -> String? {
        (result["error"] as? [String: Any])?["code"] as? String
    }

    private func action(
        _ operation: String, _ arguments: [String: InfinittyJSONValue] = [:]
    ) -> InfinittyCommandAction {
        InfinittyCommandAction(id: "action-1", op: operation, arguments: arguments)
    }

    func testEveryCatalogOperationIsHandledOrExplicitlyUnavailable() {
        let delegate = AppDelegate()
        var unknown: [String] = []
        var unavailableWithoutReason: [String] = []
        for operation in InfinittyCommandOperationCatalog.all {
            let value = delegate.canonicalOperationClassificationForTesting(operation.name)
            let classification = value["classification"] as? String
            if classification == "unknown" { unknown.append(operation.name) }
            if classification == "unavailable",
               (value["reason"] as? String)?.isEmpty != false {
                unavailableWithoutReason.append(operation.name)
            }
        }
        XCTAssertEqual(unknown, [])
        XCTAssertEqual(unavailableWithoutReason, [])
    }

    func testAdvertisedCapabilitiesAreExactlyHandledCatalogOperations() {
        let delegate = AppDelegate()
        let result = delegate.executeCanonicalActionForTesting(
            operation: "capabilities.list", arguments: [:])
        let data = result["data"] as? [String: Any]
        let advertised = Set(data?["operations"] as? [String] ?? [])
        let expected = Set(InfinittyCommandOperationCatalog.all.compactMap { operation in
            let classification = delegate.canonicalOperationClassificationForTesting(
                operation.name)["classification"] as? String
            return classification == "handled" ? operation.name : nil
        })
        XCTAssertEqual(advertised, expected)
    }

    func testUnavailableOperationReturnsStructuredReason() {
        let delegate = AppDelegate()
        let result = delegate.executeCanonicalActionForTesting(
            operation: "event.poll", arguments: [:])
        XCTAssertEqual(errorCode(result), "OPERATION_UNAVAILABLE")
        let error = result["error"] as? [String: Any]
        XCTAssertTrue((error?["message"] as? String)?.contains("replay buffer") == true)
    }

    func testBrowserDryRunRejectsUnknownStableTarget() {
        let result = AppDelegate().validateCanonicalActionForTesting(
            operation: "browser.snapshot",
            arguments: ["browserId": "browser-does-not-exist"])
        XCTAssertEqual(errorCode(result), "BROWSER_NOT_FOUND")
        XCTAssertEqual(result["changed"] as? Bool, false)
    }

    func testSurfaceDryRunValidatesPayloadBeforeMutation() {
        let result = AppDelegate().validateCanonicalActionForTesting(
            operation: "surface.present",
            arguments: [
                "paneId": "terminal:999999",
                "kind": "markdown",
                "content": "# Report",
            ])
        XCTAssertEqual(errorCode(result), "TERMINAL_PANE_NOT_FOUND")
        XCTAssertEqual(result["changed"] as? Bool, false)
    }

    func testWorkspaceFileCreateUsesBoundedWorkspacePath() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("infinitty-canonical-domain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let delegate = AppDelegate()
        let created = delegate.executeCanonicalActionForTesting(
            operation: "workspace.file_create",
            arguments: [
                "workspace": root.path,
                "path": "Sources/New.swift",
                "content": "let answer = 42\n",
            ])
        let escaped = delegate.executeCanonicalActionForTesting(
            operation: "workspace.file_create",
            arguments: [
                "workspace": root.path,
                "path": "../escape.txt",
            ])

        XCTAssertNil(created["error"])
        XCTAssertEqual(created["changed"] as? Bool, true)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("Sources/New.swift").path))
        XCTAssertEqual(errorCode(escaped), "INVALID_FILE_PATH")
    }

    func testSensitiveSettingsRequireTrustedUserAndDenialIsNotReplayed() throws {
        let previous = ProviderPermissionPolicy.mode
        ProviderPermissionPolicy.mode = .yolo
        defer { ProviderPermissionPolicy.mode = previous }
        let delegate = AppDelegate()
        let request = InfinittyCommandRequest(
            domain: .system,
            requestId: "sensitive-settings",
            idempotencyKey: "sensitive-settings-once",
            actions: [action("system.settings_set", [
                "values": .object(["mcp_auto_register": .bool(false)]),
            ])])

        let first = try delegate.handleCanonicalRequestForTesting(request)
        let retry = try delegate.handleCanonicalRequestForTesting(request)

        XCTAssertEqual(errorCode(first), "APPROVAL_REQUIRED")
        XCTAssertEqual(first["replayed"] as? Bool, false)
        XCTAssertEqual(errorCode(retry), "APPROVAL_REQUIRED")
        XCTAssertEqual(retry["replayed"] as? Bool, false)
    }

    func testResponseDocumentsCanonicalRevisionScope() throws {
        let response = try AppDelegate().handleCanonicalRequestForTesting(
            InfinittyCommandRequest(
                domain: .inspect,
                requestId: "revision-scope",
                actions: [action("capabilities.list")]))
        let warnings = response["warnings"] as? [[String: Any]]
        XCTAssertEqual(warnings?.first?["code"] as? String,
                       "CANONICAL_REVISION_SCOPE")
    }
}
