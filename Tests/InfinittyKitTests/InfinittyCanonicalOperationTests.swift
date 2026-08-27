import AppKit
import InfinittyCommandCore
import XCTest
@testable import InfinittyKit

final class InfinittyCanonicalOperationTests: XCTestCase {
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

    func testStableWindowIdentifierDoesNotDependOnSelection() {
        let delegate = AppDelegate()
        let firstTab = NSObject()
        let secondTab = NSObject()

        let first = delegate.canonicalWindowIDForTesting([firstTab, secondTab])
        let second = delegate.canonicalWindowIDForTesting([secondTab, firstTab])

        XCTAssertEqual(first, second)
        XCTAssertTrue(first.hasPrefix("window-"))
    }

    func testInvalidGeometryIsRejectedWithoutMutation() {
        let result = AppDelegate().validateCanonicalActionForTesting(
            operation: "window.geometry_set",
            arguments: [
                "windowId": "missing",
                "frame": ["x": 0, "y": 0, "width": -1, "height": 100],
            ])
        // Target validation is deliberately first so stale handles never leak
        // whether later arguments would otherwise be acceptable.
        XCTAssertEqual(errorCode(result), "WINDOW_NOT_FOUND")
        XCTAssertEqual(result["changed"] as? Bool, false)
    }

    func testDryRunValidatesLiveTargetsInsteadOfBlindlySucceeding() throws {
        let delegate = AppDelegate()
        let request = InfinittyCommandRequest(
            domain: .inspect,
            requestId: "dry-run-target",
            execution: InfinittyCommandExecution(dryRun: true),
            actions: [action("terminal.capture", ["paneId": .string("terminal:999999")])])

        let response = try delegate.handleCanonicalRequestForTesting(request)
        let error = response["error"] as? [String: Any]

        XCTAssertEqual(response["ok"] as? Bool, false)
        XCTAssertEqual(error?["code"] as? String, "TERMINAL_PANE_NOT_FOUND")
    }

    func testApprovalRequiredActionFailsClosedInAskMode() throws {
        let previous = ProviderPermissionPolicy.mode
        ProviderPermissionPolicy.mode = .ask
        defer { ProviderPermissionPolicy.mode = previous }
        let request = InfinittyCommandRequest(
            domain: .terminal,
            requestId: "approval-boundary",
            idempotencyKey: "approval-boundary",
            actions: [action("terminal.reset", ["paneId": .string("terminal:1")])])

        let response = try AppDelegate().handleCanonicalRequestForTesting(request)
        let error = response["error"] as? [String: Any]

        XCTAssertEqual(error?["code"] as? String, "APPROVAL_REQUIRED")
        XCTAssertEqual(error?["category"] as? String, "permission")
    }

    func testSettingsValidationRejectsUnknownAndTypeInvalidKeys() {
        let delegate = AppDelegate()
        let unknown = delegate.validateCanonicalActionForTesting(
            operation: "system.settings_set",
            arguments: ["values": ["not_a_setting": true]])
        let invalid = delegate.validateCanonicalActionForTesting(
            operation: "system.settings_set",
            arguments: ["values": ["font_size": "large"]])

        XCTAssertEqual(errorCode(unknown), "UNKNOWN_SETTING")
        XCTAssertEqual(errorCode(invalid), "INVALID_SETTING")
    }

    func testPetScaleValidationIsBounded() {
        let result = AppDelegate().validateCanonicalActionForTesting(
            operation: "system.pet_scale_set", arguments: ["scale": 4.0])
        XCTAssertEqual(errorCode(result), "INVALID_PET_SCALE")
        XCTAssertEqual(result["changed"] as? Bool, false)
    }

    func testAnnotationValidationRequiresSupportedNormalizedPanePoints() {
        let result = AppDelegate().validateCanonicalActionForTesting(
            operation: "presence.annotation_add",
            arguments: [
                "paneId": "missing",
                "shape": "ellipse",
                "points": [["x": 0.2, "y": 0.2], ["x": 1.2, "y": 0.8]],
            ])
        XCTAssertEqual(errorCode(result), "PANE_NOT_FOUND")
    }

    func testCapabilitySnapshotDoesNotAdvertiseUnhandledCatalogOperations() {
        let result = AppDelegate().executeCanonicalActionForTesting(
            operation: "capabilities.list", arguments: [:])
        let data = result["data"] as? [String: Any]
        let operations = Set(data?["operations"] as? [String] ?? [])

        XCTAssertTrue(operations.contains("window.geometry_set"))
        XCTAssertTrue(operations.contains("system.settings_set"))
        XCTAssertTrue(operations.contains("system.pet_visibility_set"))
        XCTAssertTrue(operations.contains("system.accessibility_audit"))
        XCTAssertTrue(operations.contains("browser.click"))
        XCTAssertFalse(operations.contains("browser.back"))
        XCTAssertFalse(operations.contains("chat.agent_start"))
    }

    @MainActor
    func testAccessibilityAuditExecutesThroughCanonicalSystemTool() throws {
        let result = AppDelegate().executeCanonicalActionForTesting(
            operation: "system.accessibility_audit", arguments: [:])
        let data = try XCTUnwrap(result["data"] as? [String: Any])

        XCTAssertEqual(result["changed"] as? Bool, false)
        XCTAssertNotNil(data["complete"] as? Bool)
        XCTAssertEqual(data["scope"] as? String, "visible_native_controls")
        XCTAssertNotNil(data["interactiveCount"] as? Int)
        XCTAssertNotNil(data["namedCount"] as? Int)
        XCTAssertNotNil(data["identifiedCount"] as? Int)
        XCTAssertEqual(data["issues"] as? [[String: String]], [])
    }

    func testConcurrentSameKeyExecutesAtMostOnce() {
        let delegate = AppDelegate()
        let request = InfinittyCommandRequest(
            domain: .inspect,
            requestId: "same-key-request",
            idempotencyKey: "same-key",
            actions: [action("capabilities.list")])
        let lock = NSLock()
        var responses: [[String: Any]] = []

        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            let response = try! delegate.handleCanonicalRequestForTesting(request)
            lock.lock()
            responses.append(response)
            lock.unlock()
        }

        let originalCount = responses.filter {
            $0["ok"] as? Bool == true && $0["replayed"] as? Bool == false
        }.count
        let accepted = responses.filter { $0["ok"] as? Bool == true }.count
        let inFlight = responses.filter {
            ($0["error"] as? [String: Any])?["code"] as? String
                == "IDEMPOTENCY_IN_FLIGHT"
        }.count
        XCTAssertEqual(originalCount, 1)
        XCTAssertEqual(accepted + inFlight, responses.count)
    }
}
