import AIElementsUI
import ShadcnUI
import XCTest
@testable import InfinittyKit

final class ShadcnToolCallGroupingTests: XCTestCase {

    func testProjectionGroupsCallsByToolKindInFirstAppearanceOrder() {
        let tools = [
            tool(id: "bash-1", name: "Bash"),
            tool(id: "grep-1", name: "Grep"),
            tool(id: "bash-2", name: "bash"),
            tool(id: "grep-2", name: "Grep"),
        ]

        let projection = ToolCallGroupProjection(tools: tools)

        XCTAssertTrue(projection.shouldSummarize)
        XCTAssertEqual(projection.summaryLabel, "4 tools")
        XCTAssertEqual(projection.groups.map(\.name), ["Terminal", "Grep"])
        XCTAssertEqual(projection.groups.map(\.label), ["2 × Terminal", "2 × Grep"])
        XCTAssertEqual(
            projection.groups.flatMap { $0.tools.map(\.id) },
            ["bash-1", "bash-2", "grep-1", "grep-2"])
    }

    func testCommandTitlesGroupByPrefixButIndividualDataStaysIntact() {
        let tools = [
            tool(id: "one", name: "terminal: ls -la", input: "{\"cmd\":\"ls -la\"}"),
            tool(id: "two", name: "terminal: pwd", output: "/tmp"),
        ]

        let projection = ToolCallGroupProjection(tools: tools)

        XCTAssertEqual(projection.groups.map(\.name), ["Terminal"])
        XCTAssertEqual(projection.groups[0].label, "2 × Terminal")
        XCTAssertEqual(projection.groups[0].tools.map(\.name), ["terminal: ls -la", "terminal: pwd"])
        XCTAssertEqual(projection.groups[0].tools[0].input, "{\"cmd\":\"ls -la\"}")
        XCTAssertEqual(projection.groups[0].tools[1].output, "/tmp")
    }

    func testProviderNamesBecomeReadableLabelsAndRetainCommandDetail() {
        XCTAssertEqual(
            ToolCallGroupProjection.displayName(
                for: "mcp__infinitty__infinitty_browser_open"),
            "Browser Open")
        XCTAssertEqual(
            ToolCallGroupProjection.displayName(for: "terminal: ls -la"),
            "Terminal · ls -la")
        XCTAssertEqual(
            ToolCallGroupProjection.icon(for: "mcp__infinitty__infinitty_browser_open"),
            ShadcnIcon.globe)
    }

    func testSmallCallSetsKeepIndividualChipsAvailable() {
        let projection = ToolCallGroupProjection(tools: [tool(id: "one", name: "Read")])

        XCTAssertFalse(projection.shouldSummarize)
        XCTAssertEqual(projection.groups.count, 1)
        XCTAssertEqual(projection.summaryLabel, "1 tool")
    }

    func testSummaryStatusSurfacesTheMostImportantLiveState() {
        let running = ToolCallGroupProjection(tools: [
            tool(id: "done", name: "Read", state: .outputAvailable),
            tool(id: "live", name: "Bash", state: .inputAvailable),
        ])
        XCTAssertEqual(running.summaryState, .inputAvailable)

        let failed = ToolCallGroupProjection(tools: [
            tool(id: "live", name: "Bash", state: .inputAvailable),
            tool(id: "failed", name: "Bash", state: .outputError),
        ])
        XCTAssertEqual(failed.summaryState, .outputError)
    }

    func testStreamTokenChangesWhenAResultArrivesWithoutLosingCallIdentity() {
        let runningTool = tool(id: "one", name: "Bash", state: .inputAvailable)
        let completedTool = tool(
            id: "one", name: "Bash", state: .outputAvailable, output: "done")

        let running = ToolCallGroupProjection(tools: [runningTool])
        let completed = ToolCallGroupProjection(tools: [completedTool])

        XCTAssertNotEqual(running.streamToken, completed.streamToken)
        XCTAssertEqual(completed.groups[0].tools[0].id, "one")
    }

    private func tool(
        id: String,
        name: String,
        state: AIToolState = .outputAvailable,
        input: String? = nil,
        output: String? = nil
    ) -> UIToolPart {
        UIToolPart(
            id: id,
            type: "tool-\(name)",
            state: state,
            input: input,
            output: output)
    }

    // MARK: Provider name normalisation

    /// The regression that put a raw `CommandExecution` chip on screen: the
    /// `command execution` alias existed, but camelCase never reached it.
    func testCodexCamelCaseItemTypesReachTheAliasTable() {
        XCTAssertEqual(
            ToolCallGroupProjection.displayName(for: "commandExecution"), "Terminal")
        XCTAssertEqual(
            ToolCallGroupProjection.displayName(for: "fileChange"), "Edit")
        XCTAssertEqual(
            ToolCallGroupProjection.displayName(for: "webSearch"), "Web Search")
        XCTAssertEqual(
            ToolCallGroupProjection.displayName(for: "todoList"), "Plan")
    }

    func testEveryProviderSpellingOfTheShellToolSharesOneGroup() {
        let names = ["commandExecution", "Bash", "BashOutput", "terminal: ls -la"]
        let keys = Set(
            names.map {
                ToolCallGroupProjection.groupKey(
                    for: ToolCallGroupProjection.groupName(for: $0))
            })
        XCTAssertEqual(keys, ["terminal"])
    }

    func testAcronymRunsAreNotShattered() {
        XCTAssertEqual(
            ToolCallGroupProjection.splitCamelCase("HTTPRequest"), "HTTP Request")
        XCTAssertEqual(
            ToolCallGroupProjection.splitCamelCase("MCPToolCall"), "MCP Tool Call")
        XCTAssertEqual(
            ToolCallGroupProjection.splitCamelCase("commandExecution"),
            "command Execution")
    }

    func testAcronymsAreUppercasedInTheDefaultBranch() {
        XCTAssertEqual(
            ToolCallGroupProjection.displayName(for: "mcpToolCall"), "MCP Tool")
        XCTAssertEqual(
            ToolCallGroupProjection.displayName(for: "api_fetch"), "API Fetch")
    }

    func testColonSuffixSurvivesNormalisation() {
        XCTAssertEqual(
            ToolCallGroupProjection.displayName(for: "terminal: ls -la"),
            "Terminal · ls -la")
    }

    func testEmptyNameStillYieldsALabel() {
        XCTAssertEqual(ToolCallGroupProjection.displayName(for: "   "), "Tool")
    }
}
