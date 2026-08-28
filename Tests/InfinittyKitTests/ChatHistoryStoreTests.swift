import XCTest
@testable import InfinittyKit

final class ChatHistoryStoreTests: XCTestCase {
    func testRoundTripPreservesActiveThreadAndMessages() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = ChatHistoryStore(directoryURL: directory)
        let threadID = UUID()
        let snapshot = ChatHistorySnapshot(
            activeThreadID: threadID,
            threads: [
                ChatHistorySnapshot.Thread(
                    id: threadID,
                    title: "Fix the empty chat pane",
                    updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
                    messages: [
                        ChatHistorySnapshot.Message(
                            role: "You",
                            text: "show the history",
                            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                            author: nil,
                            respondingToAuthor: nil),
                        ChatHistorySnapshot.Message(
                            role: "Assistant",
                            text: "here it is",
                            createdAt: Date(timeIntervalSince1970: 1_700_000_010),
                            author: "Claude",
                            respondingToAuthor: nil),
                    ]),
            ])

        try store.save(snapshot, workspace: "/tmp/project")
        let loaded = try XCTUnwrap(store.load(workspace: "/tmp/project"))
        XCTAssertEqual(loaded.activeThreadID, threadID)
        XCTAssertEqual(loaded.threads.first?.title, "Fix the empty chat pane")
        XCTAssertEqual(loaded.threads.first?.messages.map(\.text), [
            "show the history", "here it is",
        ])
        XCTAssertNil(store.load(workspace: "/tmp/other-project"))
    }

    @MainActor
    func testAssistantShowsRestoredTranscript() {
        let assistant = PetAssistant(
            config: AppConfig(),
            availableChoices: [.auto])
        let threadID = UUID()
        assistant.importChatHistoryForTesting(ChatHistorySnapshot(
            activeThreadID: threadID,
            threads: [
                ChatHistorySnapshot.Thread(
                    id: threadID,
                    title: "Yesterday's work",
                    updatedAt: Date(),
                    messages: [
                        ChatHistorySnapshot.Message(
                            role: "You",
                            text: "what broke",
                            createdAt: Date(),
                            author: nil,
                            respondingToAuthor: nil),
                        ChatHistorySnapshot.Message(
                            role: "Assistant",
                            text: "the transcript was memory-only",
                            createdAt: Date(),
                            author: "Auto",
                            respondingToAuthor: nil),
                    ]),
            ]))

        let state = assistant.controlState()
        XCTAssertEqual(state.threads.count, 1)
        XCTAssertEqual(state.threads.first?.title, "Yesterday's work")
        XCTAssertEqual(state.threads.first?.messages.map(\.text), [
            "what broke", "the transcript was memory-only",
        ])
        XCTAssertTrue(
            assistant.makeSidebarPanelView().transcriptForTesting
                .contains("what broke"))
        XCTAssertEqual(assistant.activeThreadTitleForTesting, "Yesterday's work")
    }
}
