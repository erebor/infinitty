import Foundation
import XCTest
@testable import InfinittyKit

final class ConversationQualityLogTests: XCTestCase {
    func testStoresMessagesAndAnalysesConfusionCapabilityAndDisputedSuccess() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ConversationQualityLog(directoryURL: directory)
        let conversation = "chat-test"

        log.recordMessage(
            conversationID: conversation, surface: "chat", role: "Assistant",
            text: "Done, I set the clipboard successfully.")
        log.recordMessage(
            conversationID: conversation, surface: "chat", role: "You",
            text: "It read my clipboard but couldn't set it despite saying it had.")
        log.recordMessage(
            conversationID: conversation, surface: "chat", role: "Assistant",
            text: "I can't move the blue cursor because there is no tool.")
        log.recordTool(
            conversationID: conversation, surface: "voice",
            tool: "clipboard_action", phase: "start", argumentKeys: ["operation", "text"])
        log.recordTool(
            conversationID: conversation, surface: "voice",
            tool: "clipboard_action", phase: "done", argumentKeys: ["operation", "text"],
            result: "{\"ok\":false,\"error\":{\"code\":\"write_failed\"}}")

        let summary = log.summary()
        XCTAssertEqual(summary.messageCount, 3)
        XCTAssertEqual(summary.toolCallCount, 1)
        XCTAssertEqual(summary.failedToolCallCount, 1)
        XCTAssertEqual(summary.signalCounts["success_claim_disputed"], 1)
        XCTAssertEqual(summary.signalCounts["capability_gap"], 2)
        XCTAssertEqual(summary.signalCounts["incorrect_capability_denial"], 1)
        XCTAssertEqual(summary.toolFailureCounts["clipboard_action"], 1)

        let file = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil)
                .first(where: { $0.pathExtension == "jsonl" }))
        let stored = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(stored.contains("couldn't set it"))
        XCTAssertTrue(stored.contains("write_failed"))
    }

    func testLegacyTextualToolErrorsAreFailuresAndHistoryIsRotatedOffMain() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ConversationQualityLog(
            directoryURL: directory,
            maximumFileBytes: 1_024,
            maximumTotalBytes: 4_096)

        log.recordTool(
            conversationID: "voice", surface: "voice", tool: "caption_cursor",
            phase: "done", argumentKeys: ["caption"],
            result: "Error: A cursor caption is required")
        for index in 0..<40 {
            log.recordMessage(
                conversationID: "chat", surface: "chat", role: "You",
                text: "message \(index) " + String(repeating: "x", count: 600))
        }

        let summary = log.summary()
        XCTAssertEqual(summary.messageCount, 40)
        XCTAssertEqual(summary.toolCallCount, 1)
        XCTAssertEqual(summary.failedToolCallCount, 1)
        XCTAssertEqual(summary.toolFailureCounts["caption_cursor"], 1)
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey])
            .filter { $0.pathExtension == "jsonl" }
        let retainedBytes = try files.reduce(0) { partial, url in
            partial + (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
        XCTAssertLessThanOrEqual(retainedBytes, 4_096)
        XCTAssertGreaterThan(files.count, 1)
    }

    @MainActor
    func testEveryChatMessageAppendFlowsIntoLocalQualityLog() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ConversationQualityLog(directoryURL: directory)
        let assistant = PetAssistant(
            config: AppConfig(), availableChoices: [.auto],
            conversationQualityLog: log)

        assistant.mergeVoiceConversation([
            VoiceTranscriptTurn(
                id: "u1", role: "user", text: "It can't draw on screen.",
                timestamp: Date(timeIntervalSince1970: 1)),
            VoiceTranscriptTurn(
                id: "a1", role: "assistant", text: "I can annotate that now.",
                timestamp: Date(timeIntervalSince1970: 2)),
        ])
        assistant.mergeVoiceConversation([
            VoiceTranscriptTurn(
                id: "u1", role: "user", text: "It can't draw on screen.",
                timestamp: Date(timeIntervalSince1970: 1)),
        ])

        let summary = log.summary()
        XCTAssertEqual(summary.messageCount, 2)
        XCTAssertEqual(summary.signalCounts["capability_gap"], 1)
    }

    @MainActor
    func testConversationQualityToolReturnsAggregateWithoutMessageContents() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ConversationQualityLog(directoryURL: directory)
        log.recordMessage(
            conversationID: "voice-test", surface: "voice", role: "user",
            text: "The private message body")
        let handler = FloatingCursorToolHandler(conversationQualityLog: log)

        let raw = try await handler.conversation_quality([:])
        let result = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        XCTAssertEqual(result["ok"] as? Bool, true)
        XCTAssertEqual(result["messages"] as? Int, 1)
        XCTAssertFalse(raw.contains("The private message body"))
        XCTAssertEqual(result["log_directory"] as? String, directory.path)
    }
}
