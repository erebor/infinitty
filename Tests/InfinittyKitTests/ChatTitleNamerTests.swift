import XCTest
@testable import InfinittyKit

final class ChatTitleNamerTests: XCTestCase {
    func testSanitizeStripsQuotesAndTrailingPunctuation() {
        XCTAssertEqual(ChatTitleNamer.sanitize("\"Fix Composer Focus.\""), "Fix Composer Focus")
        XCTAssertEqual(ChatTitleNamer.sanitize("  shell scripts  \n"), "shell scripts")
        XCTAssertNil(ChatTitleNamer.sanitize("New chat"))
        XCTAssertNil(ChatTitleNamer.sanitize("   "))
        XCTAssertNil(ChatTitleNamer.sanitize("As an AI I cannot do that"))
    }

    func testParseAnthropicReadsTextBlocks() throws {
        let json = """
        {"content":[{"type":"text","text":"Fix Composer Focus"}]}
        """.data(using: .utf8)
        XCTAssertEqual(ChatTitleNamer.parseAnthropic(json), "Fix Composer Focus")
        XCTAssertNil(ChatTitleNamer.parseAnthropic(Data("{}".utf8)))
    }

    func testParseOpenAIReadsMessageContent() {
        let json = Data(#"{"choices":[{"message":{"content":"Shell Scripts"}}]}"#.utf8)
        XCTAssertEqual(ChatTitleNamer.parseOpenAI(json), "Shell Scripts")
    }
}

final class StubChatTitleNamer: ChatTitleNaming {
    var lastPrompt: String?
    var pending: ((String?) -> Void)?

    func name(firstPrompt: String, completion: @escaping (String?) -> Void) {
        lastPrompt = firstPrompt
        pending = completion
    }
}

final class ChatTitleAssignmentTests: XCTestCase {
    @MainActor
    func testTitleStaysGenericUntilTheNamerReturns() {
        let namer = StubChatTitleNamer()
        let assistant = PetAssistant(
            config: AppConfig(),
            availableChoices: [.auto],
            requestRunner: { _, _, _, done in done("ok", [], nil) },
            titleNamer: namer)
        let panel = assistant.makeSidebarPanelView()
        XCTAssertEqual(assistant.activeThreadTitleForTesting, "New chat")

        panel.submitForTesting("please fix the composer losing focus on bang")
        XCTAssertEqual(namer.lastPrompt, "please fix the composer losing focus on bang")
        XCTAssertEqual(assistant.activeThreadTitleForTesting, "New chat")

        namer.pending?("Fix Composer Focus")
        XCTAssertEqual(assistant.activeThreadTitleForTesting, "Fix Composer Focus")
        XCTAssertEqual(panel.threadTitlesForTesting, ["Fix Composer Focus"])
    }

    @MainActor
    func testMissingNamerFallsBackToTheFirstPromptLine() {
        let assistant = PetAssistant(
            config: AppConfig(),
            availableChoices: [.auto],
            requestRunner: { _, _, _, done in done("ok", [], nil) })
        let panel = assistant.makeSidebarPanelView()
        panel.submitForTesting("first thread question")
        XCTAssertEqual(assistant.activeThreadTitleForTesting, "first thread question")
    }

    @MainActor
    func testFailedNamerFallsBackWithoutLeavingNewChat() {
        let namer = StubChatTitleNamer()
        let assistant = PetAssistant(
            config: AppConfig(),
            availableChoices: [.auto],
            requestRunner: { _, _, _, done in done("ok", [], nil) },
            titleNamer: namer)
        assistant.makeSidebarPanelView().submitForTesting("wire the cheap title model")
        namer.pending?(nil)
        XCTAssertEqual(
            assistant.activeThreadTitleForTesting,
            "wire the cheap title model")
    }

    @MainActor
    func testLateNamerResultDoesNotRenameAFreshThread() {
        let namer = StubChatTitleNamer()
        let assistant = PetAssistant(
            config: AppConfig(),
            availableChoices: [.auto],
            requestRunner: { _, _, _, done in done("ok", [], nil) },
            titleNamer: namer)
        let panel = assistant.makeSidebarPanelView()
        panel.submitForTesting("old prompt")
        let pending = namer.pending
        panel.newChatForTesting()
        XCTAssertEqual(assistant.activeThreadTitleForTesting, "New chat")
        pending?("Should Not Apply")
        XCTAssertEqual(assistant.activeThreadTitleForTesting, "New chat")
    }
}
