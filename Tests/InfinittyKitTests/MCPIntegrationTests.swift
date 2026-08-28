import Foundation
import XCTest

@testable import InfinittyKit

final class MCPIntegrationTests: XCTestCase {
    func testExternalConfigMutationIsOwnershipSafeAndReversible() throws {
        let binary = "/Applications/Infinitty.app/Contents/MacOS/infinitty-mcp"
        let conflictingCodex = """
        model = "gpt-5"
        [mcp_servers.infinitty]
        command = "/usr/local/bin/user-infinitty"

        """
        XCTAssertEqual(
            MCPConfiguration.mergedCodexConfigTOML(
                existing: conflictingCodex, binaryPath: binary),
            conflictingCodex)

        let codexInstalled = MCPConfiguration.mergedCodexConfigTOML(
            existing: "model = \"gpt-5\"\n", binaryPath: binary)
        XCTAssertTrue(codexInstalled.contains("INFINITTY_MCP_MANAGED_BY"))
        let codexRemoved = MCPConfiguration.removingOwnedCodexConfigTOML(
            existing: codexInstalled, binaryPath: binary)
        XCTAssertTrue(codexRemoved.removed)
        XCTAssertTrue(codexRemoved.contents.contains("model = \"gpt-5\""))
        XCTAssertFalse(codexRemoved.contents.contains("mcp_servers.infinitty"))

        let conflictingClaude = Data(#"{"mcpServers":{"infinitty":{"command":"/usr/local/bin/user-infinitty"}}}"#.utf8)
        XCTAssertNil(MCPConfiguration.mergedClaudeMCPJSON(
            existing: conflictingClaude, binaryPath: binary))

        let existingClaude = Data(#"{"mcpServers":{"github":{"command":"gh-mcp"}},"theme":"dark"}"#.utf8)
        let claudeInstalled = try XCTUnwrap(
            MCPConfiguration.mergedClaudeMCPJSON(
                existing: existingClaude, binaryPath: binary))
        let claudeRemoved = MCPConfiguration.removingOwnedClaudeMCPJSON(
            existing: claudeInstalled, binaryPath: binary)
        XCTAssertTrue(claudeRemoved.removed)
        let claudeRoot = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: try XCTUnwrap(claudeRemoved.contents)) as? [String: Any])
        XCTAssertEqual(claudeRoot["theme"] as? String, "dark")
        let remainingServers = try XCTUnwrap(
            claudeRoot["mcpServers"] as? [String: Any])
        XCTAssertNotNil(remainingServers["github"])
        XCTAssertNil(remainingServers["infinitty"])
    }

    func testExactLegacyApplicationEntriesMigrateToSignedDevBundle() throws {
        let legacy = "/Applications/Infinitty.app/Contents/MacOS/infinitty-mcp"
        let current = "/workspace/.build/dev-app/Infinitty.app/Contents/MacOS/infinitty-mcp"
        let codex = """
        [mcp_servers.infinitty]
        command = "\(legacy)"
        """
        let migratedCodex = MCPConfiguration.mergedCodexConfigTOML(
            existing: codex, binaryPath: current)
        XCTAssertTrue(migratedCodex.contains(current))
        XCTAssertTrue(migratedCodex.contains("INFINITTY_MCP_MANAGED_BY"))

        let claude = Data(
            #"{"mcpServers":{"infinitty":{"command":"/Applications/Infinitty.app/Contents/MacOS/infinitty-mcp"}}}"#.utf8)
        let migratedClaude = try XCTUnwrap(
            MCPConfiguration.mergedClaudeMCPJSON(
                existing: claude, binaryPath: current))
        let root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: migratedClaude) as? [String: Any])
        let servers = try XCTUnwrap(root["mcpServers"] as? [String: Any])
        let server = try XCTUnwrap(servers["infinitty"] as? [String: Any])
        XCTAssertEqual(server["command"] as? String, current)
        XCTAssertEqual(server["alwaysLoad"] as? Bool, true)
        XCTAssertEqual(
            (server["env"] as? [String: String])?["INFINITTY_MCP_MANAGED_BY"],
            "com.jasonkneen.infinitty")
    }

    func testOwnedClaudeHooksCanBeRemovedWithoutTouchingUserHooks() throws {
        let userHook = "/usr/local/bin/user-hook"
        let sameNamedUserHook = "/tmp/shell-integration/infinitty-agent-context-session-start.sh"
        let existing = Data(#"{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"/tmp/shell-integration/infinitty-agent-context-session-start.sh"}]}],"UserPromptSubmit":[{"hooks":[{"type":"command","command":"/usr/local/bin/user-hook"}]}]}}"#.utf8)
        let installed = try XCTUnwrap(
            MCPConfiguration.mergedClaudeChannelHookSettings(
                existing: existing,
                commandPaths: [
                    "SessionStart": "/Applications/Infinitty.app/Contents/Resources/shell-integration/infinitty-agent-context-session-start.sh",
                    "UserPromptSubmit": "/Applications/Infinitty.app/Contents/Resources/shell-integration/infinitty-agent-context-user-prompt-submit.sh",
                ]))
        let removed = MCPConfiguration.removingOwnedClaudeChannelHooks(
            existing: installed)
        XCTAssertTrue(removed.removed)
        let root = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: try XCTUnwrap(removed.contents)) as? [String: Any])
        let hooks = try XCTUnwrap(root["hooks"] as? [String: Any])
        let promptEntries = try XCTUnwrap(
            hooks["UserPromptSubmit"] as? [[String: Any]])
        let commands = promptEntries.flatMap {
            ($0["hooks"] as? [[String: Any]])?.compactMap {
                $0["command"] as? String
            } ?? []
        }
        XCTAssertEqual(commands, [userHook])
        let startEntries = try XCTUnwrap(
            hooks["SessionStart"] as? [[String: Any]])
        let startCommands = startEntries.flatMap {
            ($0["hooks"] as? [[String: Any]])?.compactMap {
                $0["command"] as? String
            } ?? []
        }
        XCTAssertEqual(startCommands, [sameNamedUserHook])
    }

    func testConfigurationLockFailsClosedBeforeMutation() {
        var operationCount = 0
        var released: [Int32] = []

        XCTAssertFalse(MCPConfiguration.executeWithConfigurationLock(
            openDescriptor: { -1 },
            acquireLock: { _ in XCTFail("must not acquire"); return 0 },
            releaseDescriptor: { released.append($0) },
            operation: { operationCount += 1; return true }))
        XCTAssertFalse(MCPConfiguration.executeWithConfigurationLock(
            openDescriptor: { 42 },
            acquireLock: { _ in -1 },
            releaseDescriptor: { released.append($0) },
            operation: { operationCount += 1; return true }))

        XCTAssertEqual(operationCount, 0)
        XCTAssertEqual(released, [42])
    }

    func testEmbeddedDescriptorUsesACPWireShapeAndExactScopedEnvironment() throws {
        let servers = MCPConfiguration.acpMCPServers(
            binaryPath: "/bundle/infinitty-mcp",
            appSocketPath: "/tmp/infinitty-app.sock",
            profile: .workspaceChat,
            assistantScopeID: "chat-thread")
        let server = try XCTUnwrap(servers.first)
        XCTAssertEqual(server["name"] as? String, "infinitty")
        XCTAssertEqual(server["command"] as? String, "/bundle/infinitty-mcp")
        XCTAssertEqual(server["args"] as? [String], [])
        let pairs = try XCTUnwrap(server["env"] as? [[String: String]])
        let environment: [String: String] = Dictionary(
            uniqueKeysWithValues: pairs.compactMap { pair -> (String, String)? in
            guard let name = pair["name"], let value = pair["value"] else {
                return nil
            }
            return (name, value)
        })
        XCTAssertEqual(environment["INFINITTY_APP_SOCKET"], "/tmp/infinitty-app.sock")
        XCTAssertEqual(environment["INFINITTY_MCP_PROFILE"], "workspace-chat")
        XCTAssertEqual(environment["INFINITTY_ASSISTANT_SCOPE"], "chat-thread")
        XCTAssertEqual(
            environment[InfinittyControlAuth.environmentKey]?.isEmpty, false)
    }

    func testACPChatSessionReceivesBundledInfinittyDescriptor() async throws {
        let executable = try makePythonExecutable(#"""
import json
import sys

servers = []
for line in sys.stdin:
    request = json.loads(line)
    method = request.get("method")
    request_id = request.get("id")
    if method == "session/new":
        servers = request.get("params", {}).get("mcpServers", [])
        result = {"sessionId": "mcp-session"}
    elif method == "session/prompt":
        sys.stdout.write(json.dumps({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "mcp-session",
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": json.dumps(servers)},
                },
            },
        }) + "\n")
        sys.stdout.flush()
        result = {"stopReason": "end_turn"}
    else:
        result = {}
    sys.stdout.write(json.dumps({
        "jsonrpc": "2.0", "id": request_id, "result": result,
    }) + "\n")
    sys.stdout.flush()
"""#)
        defer {
            try? FileManager.default.removeItem(
                at: executable.deletingLastPathComponent())
        }
        let mcpExecutable = URL(fileURLWithPath: "/usr/bin/true")
        let bridge = ACPBridge(
            provider: .hermes,
            executableURL: executable,
            mcpExecutableURL: mcpExecutable)
        defer { bridge.stop() }

        let reply = try await bridge.turn(
            prompt: "show config",
            timeout: 2,
            conversationID: "acp-chat-thread")
        let servers = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(reply.utf8))
                as? [[String: Any]])
        let server = try XCTUnwrap(servers.first)
        XCTAssertEqual(server["name"] as? String, "infinitty")
        XCTAssertEqual(server["command"] as? String, mcpExecutable.path)
        let pairs = try XCTUnwrap(server["env"] as? [[String: String]])
        XCTAssertTrue(pairs.contains {
            $0["name"] == "INFINITTY_ASSISTANT_SCOPE"
                && $0["value"] == "acp-chat-thread"
        })
    }

    func testAmpCapabilityIsVerifiedBeforeScopedMCPInjection() async throws {
        XCTAssertTrue(AmpBridge.advertisesMCPConfig(
            in: "Options:\n  --mcp-config <value> JSON configuration"))
        XCTAssertFalse(AmpBridge.advertisesMCPConfig(
            in: "Options:\n  --settings-file <path>"))

        let executable = try makePythonExecutable("print('should not run')")
        defer {
            try? FileManager.default.removeItem(
                at: executable.deletingLastPathComponent())
        }
        let bridge = AmpBridge(
            executableURL: executable,
            mcpExecutableURL: URL(fileURLWithPath: "/usr/bin/true"),
            mcpConfigSupport: false,
            environment: ["INFINITTY_AI_YOLO": "1"])
        do {
            _ = try await bridge.turn(
                prompt: "hello", conversationID: "amp-chat", timeout: 1)
            XCTFail("Scoped Amp Chat must not claim MCP parity without CLI support")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("--mcp-config"))
        }
    }

    private func makePythonExecutable(_ source: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "infinitty-mcp-integration-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("agent.py")
        try Data(("#!/usr/bin/env python3\n" + source).utf8).write(to: url)
        XCTAssertEqual(chmod(url.path, 0o755), 0)
        return url
    }
}
