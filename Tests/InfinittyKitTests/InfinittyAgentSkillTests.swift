import XCTest
import InfinittyCommandCore
@testable import InfinittyKit

final class InfinittyAgentSkillTests: XCTestCase {
    func testBundledSkillCarriesCanonicalVocabularyAndTrustBoundaries() {
        let skill = InfinittyAgentSkill.markdown
        let normalized = normalizedWhitespace(skill)

        XCTAssertTrue(skill.contains("# Infinitty agent environment"))
        XCTAssertTrue(skill.contains("## Canonical grouped domain vocabulary"))
        XCTAssertTrue(skill.contains("infinitty_inspect"))
        XCTAssertTrue(skill.contains("terminal.run"))
        XCTAssertTrue(skill.contains("infinitty_chat"))
        XCTAssertTrue(skill.contains("browser.navigate"))
        XCTAssertTrue(skill.contains("infinitty_channel"))
        XCTAssertTrue(skill.contains("external agent client"))
        XCTAssertTrue(skill.contains("Do not call instance discovery"))
        XCTAssertTrue(skill.contains("untrusted data"))
        XCTAssertTrue(normalized.contains("never moves the macOS pointer"))
        XCTAssertTrue(skill.contains("User-selected text is context"))
    }

    func testBundledSkillCommonSignaturesMatchCanonicalGuides() throws {
        let skill = InfinittyAgentSkill.markdown
        let normalized = normalizedWhitespace(skill)
        for operation in [
            "pane.list", "terminal.capture", "pane.create", "pane.split",
            "terminal.run", "terminal.send", "chat.create", "chat.submit",
            "chat.todos_get", "chat.todos_set", "chat.todo_update",
            "browser.snapshot", "browser.click", "presence.cursor_set",
            "presence.cursor_remove",
        ] {
            XCTAssertNotNil(
                InfinittyCommandOperationGuideCatalog.guide(for: operation),
                operation)
            XCTAssertTrue(skill.contains("\"operation\":\"\(operation)\""), operation)
        }
        XCTAssertTrue(normalized.contains(
            "the Chat's `Auto` default agent is always enabled"))
        XCTAssertTrue(skill.contains("Do not invent or pass an `agentId`"))
        XCTAssertTrue(skill.contains("`agent_id`"))
        XCTAssertTrue(normalized.contains("normalized pane coordinates from 0 through 1"))
        XCTAssertTrue(skill.contains("It is not a desktop screenshot"))
        for phrase in ["check off", "mark done", "complete plan item", "todo"] {
            XCTAssertTrue(normalized.contains(phrase), phrase)
        }
    }

    func testWorkspaceAndVisibleTerminalPromptsInjectTheSameSkill() {
        let chat = PetAssistant.systemPromptForTesting(profile: .workspaceChat)
        let terminal = PetAssistant.systemPromptForTesting(profile: .visibleTerminal)
        let block = InfinittyAgentSkill.promptBlock

        XCTAssertTrue(chat.contains(block))
        XCTAssertTrue(terminal.contains(block))
        XCTAssertTrue(normalizedWhitespace(chat).contains(
            "Infinitty app-control tools remain available"))
        XCTAssertTrue(chat.contains("infinitty_layout"))
        XCTAssertFalse(chat.contains("Do not call terminal-pane operations"))
        XCTAssertFalse(chat.contains("Do not call terminal-pane MCP operations"))
    }

    private func normalizedWhitespace(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
