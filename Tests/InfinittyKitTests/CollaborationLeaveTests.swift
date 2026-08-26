import Foundation
import XCTest

@testable import InfinittyKit

/// The connector popover's ✕ removes a pane from its room. That runs through
/// the kernel's `leave` operation, so this pins down what the button is
/// supposed to achieve without needing to click it.
final class CollaborationLeaveTests: XCTestCase {
    private var support: URL!

    override func setUpWithError() throws {
        support = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "infinitty-leave-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: support)
    }

    private func makeLinkedRoom() throws -> (
        CollaborationCoordinatorClient, CollaborationSnapshot
    ) {
        let coordinator = CollaborationCoordinatorClient(
            applicationSupportDirectory: support)
        let request = CollaborationControlRequest(
            op: .linkAndJoin,
            actor: CollaborationActor(
                id: "human:test", kind: .human, displayName: "Test"),
            idempotencyKey: "link-for-leave",
            source: CollaborationEndpoint(
                id: "visual/chat-1", kind: .chat, label: "Chat 1",
                participantID: "visual/participant-1",
                instanceID: "visual"),
            target: CollaborationEndpoint(
                id: "visual/terminal-1", kind: .terminal,
                label: "infinitty", instanceID: "visual"),
            participants: [
                CollaborationParticipant(
                    id: "visual/participant-1",
                    displayName: "Chat 1",
                    role: "coding agent",
                    provider: "claude"),
            ])
        let encoded = try XCTUnwrap(CollaborationControlCodec.encode(request))
        let snapshot = try XCTUnwrap(coordinator.execute(encoded).snapshot)
        return (coordinator, snapshot)
    }

    private func leave(
        _ coordinator: CollaborationCoordinatorClient,
        endpointID: String,
        key: String = "leave-1"
    ) -> (response: String, snapshot: CollaborationSnapshot?) {
        let request = CollaborationControlRequest(
            op: .leave,
            actor: CollaborationActor(
                id: "human:test", kind: .human, displayName: "Test"),
            idempotencyKey: key,
            endpointID: endpointID)
        guard let encoded = CollaborationControlCodec.encode(request) else {
            return ("encode failed", nil)
        }
        let result = coordinator.execute(encoded)
        return (result.response, result.snapshot)
    }

    func testLeaveRemovesTheEndpointFromTheRoom() throws {
        let (coordinator, linked) = try makeLinkedRoom()
        let channel = try XCTUnwrap(linked.channels.first)
        XCTAssertEqual(channel.endpoints.count, 2)

        let result = leave(coordinator, endpointID: "visual/terminal-1")
        let snapshot = try XCTUnwrap(
            result.snapshot, "leave was rejected: \(result.response)")
        let updated = try XCTUnwrap(snapshot.channels.first)

        XCTAssertEqual(updated.endpoints.map(\.id), ["visual/chat-1"])
        XCTAssertFalse(
            updated.endpoints.contains { $0.id == "visual/terminal-1" },
            "the pane must actually leave the room")
    }

    func testLeavingTheLastPaneOfAParticipantDropsThatParticipant() throws {
        let (coordinator, _) = try makeLinkedRoom()

        // The chat pane carries the participant identity.
        let result = leave(coordinator, endpointID: "visual/chat-1")
        let snapshot = try XCTUnwrap(
            result.snapshot, "leave was rejected: \(result.response)")
        let updated = try XCTUnwrap(snapshot.channels.first)

        XCTAssertEqual(updated.endpoints.map(\.id), ["visual/terminal-1"])
        XCTAssertFalse(
            updated.participants.contains { $0.id == "visual/participant-1" },
            "a participant with no remaining panes leaves the room too")
    }

    func testLeavingAnUnlinkedEndpointIsRejectedRatherThanSilent() throws {
        let (coordinator, _) = try makeLinkedRoom()
        let result = leave(coordinator, endpointID: "visual/not-linked")
        XCTAssertNil(
            result.snapshot,
            "an endpoint that is not in a room cannot leave one")
    }
}
