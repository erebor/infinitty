import AppKit
import XCTest

import InfinittyCommandCore
@testable import InfinittyKit

final class InfinittyAppCommandTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    func testCapabilitiesResponseUsesCanonicalStructuredContract() throws {
        let delegate = AppDelegate()
        let response = try send(
            InfinittyCommandRequest(
                domain: .inspect,
                requestId: "capabilities-1",
                actions: [
                    InfinittyCommandAction(
                        id: "capabilities", op: "capabilities.list"),
                ]),
            to: delegate)

        XCTAssertTrue(response.ok)
        XCTAssertFalse(response.replayed)
        XCTAssertEqual(response.results.first?.status, .succeeded)
        guard case .object(let data)? = response.results.first?.data,
              case .string(let instanceID)? = data["instanceId"],
              case .array(let operations)? = data["operations"]
        else { return XCTFail("Missing capability payload: \(response)") }
        XCTAssertFalse(instanceID.isEmpty)
        XCTAssertTrue(operations.contains(.string("pane.create")))
        XCTAssertTrue(operations.contains(.string("presence.cursor_set")))
    }

    func testDryRunMutationIsReplayableWithoutChangingRevision() throws {
        let delegate = AppDelegate()
        let request = InfinittyCommandRequest(
            domain: .system,
            requestId: "dry-run-1",
            idempotencyKey: "dry-run-layout-1",
            execution: InfinittyCommandExecution(dryRun: true),
            actions: [
                InfinittyCommandAction(
                    id: "settings", op: "system.settings_open"),
            ])

        let first = try send(request, to: delegate)
        let replay = try send(request, to: delegate)

        XCTAssertTrue(first.ok)
        XCTAssertFalse(first.replayed)
        XCTAssertEqual(first.revision, replay.revision)
        XCTAssertTrue(replay.replayed)
        guard case .object(let data)? = first.results.first?.data else {
            return XCTFail("Missing dry-run result")
        }
        XCTAssertEqual(data["dryRun"], .bool(true))
    }

    func testIdempotencyConflictRejectsDifferentPayload() throws {
        let delegate = AppDelegate()
        let original = InfinittyCommandRequest(
            domain: .system,
            requestId: "conflict-1",
            idempotencyKey: "same-layout-key",
            execution: InfinittyCommandExecution(dryRun: true),
            actions: [
                InfinittyCommandAction(id: "settings", op: "system.settings_open"),
            ])
        var changed = original
        changed.requestId = "conflict-2"
        changed.actions = [
            InfinittyCommandAction(id: "about", op: "system.about_open"),
        ]

        XCTAssertTrue(try send(original, to: delegate).ok)
        let response = try send(changed, to: delegate)

        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, "IDEMPOTENCY_CONFLICT")
        XCTAssertEqual(response.error?.category, .conflict)
    }

    func testStaleRevisionPreconditionReturnsStructuredConflict() throws {
        let delegate = AppDelegate()
        let response = try send(
            InfinittyCommandRequest(
                domain: .inspect,
                requestId: "stale-1",
                preconditions: InfinittyCommandPreconditions(
                    stateRevision: UInt64.max),
                actions: [InfinittyCommandAction(id: "panes", op: "pane.list")]),
            to: delegate)

        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, "STALE_STATE")
        XCTAssertEqual(response.error?.category, .conflict)
        XCTAssertTrue(response.error?.retryable == true)
    }

    @MainActor
    func testExternalAgentCanParkReportProgressAndDismissThroughCanonicalPresence() throws {
        let delegate = AppDelegate()
        let store = VoiceHub.shared.agentStore
        for item in store.items { store.dismiss(item.id) }
        defer { for item in store.items { store.dismiss(item.id) } }

        let parked = try send(
            InfinittyCommandRequest(
                domain: .presence,
                requestId: "agent-park-1",
                idempotencyKey: "agent-park-operation-1",
                actions: [InfinittyCommandAction(
                    id: "park", op: "presence.agent_park",
                    arguments: [
                        "agent": .string("Claude"),
                        "task": .string("Review the patch"),
                        "_sourcePaneId": .string("terminal:42"),
                        "_sourceDisplayName": .string("Claude"),
                    ])]),
            to: delegate)

        XCTAssertTrue(parked.ok)
        let item = try XCTUnwrap(store.items.first)
        XCTAssertEqual(item.source, .infinittyTerminal)
        XCTAssertEqual(item.status, .running)

        let updated = try send(
            InfinittyCommandRequest(
                domain: .presence,
                requestId: "agent-update-1",
                idempotencyKey: "agent-update-operation-1",
                actions: [InfinittyCommandAction(
                    id: "update", op: "presence.agent_update",
                    arguments: [
                        "agentId": .string(item.id.uuidString),
                        "status": .string("done"),
                        "detail": .string("Review complete"),
                        "recentOutput": .string("No blocking findings."),
                    ])]),
            to: delegate)
        XCTAssertTrue(updated.ok)
        XCTAssertEqual(store.items.first?.status, .done)
        XCTAssertEqual(store.items.first?.recentOutput, "No blocking findings.")

        let dismissed = try send(
            InfinittyCommandRequest(
                domain: .presence,
                requestId: "agent-dismiss-1",
                idempotencyKey: "agent-dismiss-operation-1",
                actions: [InfinittyCommandAction(
                    id: "dismiss", op: "presence.agent_dismiss",
                    arguments: ["agentId": .string(item.id.uuidString)])]),
            to: delegate)
        XCTAssertTrue(dismissed.ok)
        XCTAssertTrue(store.items.isEmpty)
    }

    private func send(
        _ request: InfinittyCommandRequest,
        to delegate: AppDelegate
    ) throws -> InfinittyCommandResponse {
        let payload = try InfinittyCommandCodec.encodeRequestBase64URL(request)
        let text = delegate.handleAppRequestForTesting("app \(payload)")
        return try InfinittyCommandCodec.decodeResponse(Data(text.utf8))
    }
}
