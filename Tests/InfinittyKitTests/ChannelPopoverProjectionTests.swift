import XCTest

@testable import InfinittyKit

final class ChannelPopoverProjectionTests: XCTestCase {
    func testMemberRowsFoldRolesAndProvenWaitStateIntoOnePlace() throws {
        let codex = CollaborationParticipant(
            id: "agent:codex", displayName: "Codex", role: "coding agent",
            provider: "codex", modelID: "gpt-test")
        let claude = CollaborationParticipant(
            id: "agent:claude", displayName: "Claude", role: "coding agent",
            provider: "claude")
        let channel = CollaborationChannelState(
            id: "channel-7", name: "Channel 7", colorHex: "#FF9955",
            createdAt: Date(), revision: 32,
            endpoints: [
                CollaborationEndpoint(
                    id: "chat:codex", kind: .chat, label: "Chat 1",
                    participantID: codex.id),
                CollaborationEndpoint(
                    id: "chat:claude", kind: .chat, label: "Chat 2",
                    participantID: claude.id),
            ],
            participants: [codex, claude], responsibilities: [],
            plan: [
                CollaborationPlanItem(
                    id: "edit", title: "Edit files", status: .inProgress,
                    ownerID: codex.id),
                CollaborationPlanItem(
                    id: "review", title: "Review files", status: .blocked,
                    ownerID: claude.id, dependencyIDs: ["edit"]),
            ],
            messages: [CollaborationMessage(
                id: "m1", threadID: nil, authorID: codex.id,
                text: "Editing now\nPlease wait")])

        let projection = ChannelPopoverProjection(channel: channel)

        XCTAssertEqual(projection.summary, "2 connected panes · revision 32")
        XCTAssertEqual(projection.members[0].name, "Codex")
        XCTAssertEqual(projection.members[0].detail, "coding agent · codex · gpt-test")
        XCTAssertEqual(projection.members[0].statusText, "Working on Edit files")
        XCTAssertEqual(projection.members[1].statusText, "Waiting on Codex")
        XCTAssertEqual(projection.members[1].statusSymbolName, "clock")
        XCTAssertTrue(projection.members[1].isWaiting)
        XCTAssertEqual(projection.activity[0].author, "Codex")
        XCTAssertEqual(projection.activity[0].text, "Editing now Please wait")
    }
}
