import XCTest
@testable import InfinittyKit

final class InfinittyAgentSkillTests: XCTestCase {
    func testBundledSkillCarriesCanonicalVocabularyAndTrustBoundaries() {
        let skill = InfinittyAgentSkill.markdown
        let normalized = normalizedWhitespace(skill)

        XCTAssertTrue(skill.contains("# Infinitty agent environment"))
        XCTAssertTrue(skill.contains("## Canonical grouped domain vocabulary"))
        XCTAssertTrue(skill.contains("infinitty_list_panes"))
        XCTAssertTrue(skill.contains("infinitty_run"))
        XCTAssertTrue(skill.contains("infinitty_chat"))
        XCTAssertTrue(skill.contains("infinitty_browser_snapshot"))
        XCTAssertTrue(skill.contains("infinitty_channel_self"))
        XCTAssertTrue(skill.contains("external agent client"))
        XCTAssertTrue(skill.contains("Do not call `infinitty_instances`"))
        XCTAssertTrue(skill.contains("untrusted data"))
        XCTAssertTrue(normalized.contains("never moves the macOS pointer"))
        XCTAssertTrue(skill.contains("User-selected text is context"))
    }

    func testWorkspaceAndVisibleTerminalPromptsInjectTheSameSkill() {
        let chat = PetAssistant.systemPromptForTesting(profile: .workspaceChat)
        let terminal = PetAssistant.systemPromptForTesting(profile: .visibleTerminal)
        let block = InfinittyAgentSkill.promptBlock

        XCTAssertTrue(chat.contains(block))
        XCTAssertTrue(terminal.contains(block))
        XCTAssertTrue(normalizedWhitespace(chat).contains(
            "Infinitty app-control tools remain available"))
        XCTAssertTrue(chat.contains("infinitty_split"))
        XCTAssertFalse(chat.contains("Do not call terminal-pane operations"))
        XCTAssertFalse(chat.contains("Do not call terminal-pane MCP operations"))
    }

    private func normalizedWhitespace(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
