import XCTest
import InfinittyCommandCore

@testable import InfinittyKit

final class MCPGuideSchemaTests: XCTestCase {
    func testGroupedToolsListIsUniqueAndGeneratedFromOperationGuides() throws {
        let response = try runMCP([
            "jsonrpc": "2.0", "id": 1,
            "method": "tools/list", "params": [:],
        ])
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        let tools = try XCTUnwrap(result["tools"] as? [[String: Any]])
        let names = tools.compactMap { $0["name"] as? String }
        XCTAssertEqual(names.count, Set(names).count)

        for domain in InfinittyCommandDomain.allCases {
            let tool = try XCTUnwrap(tools.first {
                $0["name"] as? String == "infinitty_\(domain.rawValue)"
            })
            let description = try XCTUnwrap(tool["description"] as? String)
            let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
            let outputSchema = try XCTUnwrap(
                tool["outputSchema"] as? [String: Any])
            XCTAssertEqual(outputSchema["type"] as? String, "object")
            XCTAssertTrue(
                (outputSchema["required"] as? [String])?.contains(
                    "results") == true)

            if domain == .batch {
                let properties = try XCTUnwrap(
                    schema["properties"] as? [String: Any])
                let actions = try XCTUnwrap(
                    properties["actions"] as? [String: Any])
                let items = try XCTUnwrap(actions["items"] as? [String: Any])
                XCTAssertEqual(
                    (items["allOf"] as? [[String: Any]])?.count,
                    InfinittyCommandOperationCatalog.all.count)
                XCTAssertFalse(
                    (schema["required"] as? [String])?.contains(
                        "idempotencyKey") == true)
                continue
            }

            let operations = InfinittyCommandOperationCatalog.operations(
                in: domain)
            let conditions = try XCTUnwrap(
                schema["allOf"] as? [[String: Any]])
            XCTAssertEqual(conditions.count, operations.count)
            for operation in operations {
                let guide = try XCTUnwrap(
                    InfinittyCommandOperationGuideCatalog.guide(
                        for: operation.name))
                XCTAssertTrue(description.contains(guide.compactDescription))
                let branch = try XCTUnwrap(conditions.first {
                    let condition = $0["if"] as? [String: Any]
                    let properties = condition?["properties"]
                        as? [String: Any]
                    let operationSchema = properties?["operation"]
                        as? [String: Any]
                    return operationSchema?["const"] as? String
                        == operation.name
                })
                let then = try XCTUnwrap(branch["then"] as? [String: Any])
                let properties = try XCTUnwrap(
                    then["properties"] as? [String: Any])
                let arguments = try XCTUnwrap(
                    properties["arguments"] as? [String: Any])
                XCTAssertEqual(
                    arguments["additionalProperties"] as? Bool, false,
                    operation.name)
                XCTAssertFalse(
                    (then["required"] as? [String])?
                        .contains("idempotencyKey") == true,
                    operation.name)
            }
        }
    }

    func testGroupedMutationGeneratesIdempotencyKeyWhenCallerOmitsIt() throws {
        let socketPath = "/tmp/mcp-key-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let server = AppControlServer(
            path: socketPath, publishesCurrentLink: false)
        var capturedKey: String?
        server.handler = { request in
            guard request.hasPrefix("app ") else {
                return "error: unexpected request"
            }
            let encoded = String(request.dropFirst("app ".count))
            guard let command = try? InfinittyCommandCodec.decodeRequestBase64URL(
                encoded) else {
                return "error: invalid command"
            }
            capturedKey = command.idempotencyKey
            let response = InfinittyCommandResponse.success(
                requestId: command.requestId,
                results: command.actions.map {
                    InfinittyCommandActionResult(id: $0.id, status: .succeeded)
                })
            guard let data = try? InfinittyCommandCodec.encodeResponse(response)
            else { return "error: invalid response" }
            return String(decoding: data, as: UTF8.self)
        }
        XCTAssertTrue(server.start())
        defer { server.stop() }

        let response = try runMCP([
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": [
                "name": "infinitty_workspace",
                "arguments": [
                    "operation": "workspace.page_select",
                    "arguments": ["page": "files"],
                ],
            ],
        ], environment: ["INFINITTY_APP_SOCKET": socketPath])

        XCTAssertNil(response["error"])
        XCTAssertTrue(capturedKey?.hasPrefix("mcp:") == true)
    }

    func testAgentParkBindsToTheCallingMCPPaneWithoutModelSuppliedProvenance() throws {
        let socketPath = "/tmp/mcp-agent-source-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let server = AppControlServer(
            path: socketPath, publishesCurrentLink: false)
        var capturedArguments: [String: InfinittyJSONValue] = [:]
        server.handler = { request in
            guard request.hasPrefix("app ") else {
                return "error: unexpected request"
            }
            let encoded = String(request.dropFirst("app ".count))
            guard let command = try? InfinittyCommandCodec.decodeRequestBase64URL(
                encoded) else { return "error: invalid command" }
            capturedArguments = command.actions.first?.arguments ?? [:]
            let response = InfinittyCommandResponse.success(
                requestId: command.requestId,
                results: command.actions.map {
                    InfinittyCommandActionResult(id: $0.id, status: .succeeded)
                })
            guard let data = try? InfinittyCommandCodec.encodeResponse(response)
            else { return "error: invalid response" }
            return String(decoding: data, as: UTF8.self)
        }
        XCTAssertTrue(server.start())
        defer { server.stop() }

        let response = try runMCP([
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": [
                "name": "infinitty_presence",
                "arguments": [
                    "operation": "presence.agent_park",
                    "arguments": [
                        "agent": "Claude", "task": "Review the patch",
                    ],
                ],
            ],
        ], environment: [
            "INFINITTY_APP_SOCKET": socketPath,
            "INFINITTY_PANE_ID": "terminal:42",
            "INFINITTY_AGENT_PROVIDER": "claude",
        ])

        XCTAssertNil(response["error"])
        XCTAssertEqual(capturedArguments["_sourcePaneId"], .string("terminal:42"))
        XCTAssertEqual(capturedArguments["_sourceKind"], .string("infinitty_terminal"))
        XCTAssertEqual(capturedArguments["_sourceDisplayName"], .string("Claude"))
        guard case .some(.integer(let processID)) =
                capturedArguments["_sourceProcessId"] else {
            return XCTFail("MCP must bind the caller process without model input")
        }
        XCTAssertGreaterThan(processID, 1)
    }

    func testLegacyChatAndSurfacePayloadsKeepTextAndGainCanonicalStructuredContent() throws {
        let socketPath = "/tmp/mcp-guide-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        let server = AppControlServer(
            path: socketPath, publishesCurrentLink: false)
        server.handler = { request in
            if request.hasPrefix("chat ") {
                return #"{"ok":true,"result":{"chats":[]}}"#
            }
            if request.hasPrefix("surface ") { return "surface-legacy-1" }
            return "error: unexpected request"
        }
        XCTAssertTrue(server.start())
        defer { server.stop() }
        let environment = ["INFINITTY_APP_SOCKET": socketPath]

        let chatResponse = try runMCP([
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": [
                "name": "infinitty_chat",
                "arguments": ["action": "list"],
            ],
        ], environment: environment)
        let chatResult = try XCTUnwrap(
            chatResponse["result"] as? [String: Any])
        let chatContent = try XCTUnwrap(
            chatResult["content"] as? [[String: Any]])
        XCTAssertTrue(
            (chatContent.first?["text"] as? String)?.contains(
                #""chats":[]"#) == true)
        XCTAssertEqual(
            (chatResult["structuredContent"] as? [String: Any])?["v"]
                as? Int,
            1)

        let surfaceResponse = try runMCP([
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": [
                "name": "infinitty_surface",
                "arguments": [
                    "pane": 1, "kind": "markdown", "content": "hello",
                ],
            ],
        ], environment: environment)
        let surfaceResult = try XCTUnwrap(
            surfaceResponse["result"] as? [String: Any])
        let surfaceContent = try XCTUnwrap(
            surfaceResult["content"] as? [[String: Any]])
        XCTAssertEqual(
            surfaceContent.first?["text"] as? String,
            "surface-legacy-1")
        XCTAssertEqual(
            (surfaceResult["structuredContent"] as? [String: Any])?["v"]
                as? Int,
            1)
    }

    private func runMCP(
        _ request: [String: Any],
        environment additions: [String: String] = [:]
    ) throws -> [String: Any] {
        let executable = URL(
            fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/debug/infinitty-mcp")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw XCTSkip("infinitty-mcp executable is not built")
        }
        let process = Process()
        process.executableURL = executable
        var environment = ProcessInfo.processInfo.environment
        environment["INFINITTY_MCP_PROFILE"] = "workspace-chat"
        for (key, value) in additions { environment[key] = value }
        process.environment = environment
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        input.fileHandleForWriting.write(
            try JSONSerialization.data(withJSONObject: request) + Data([0x0A]))
        try input.fileHandleForWriting.close()
        // tools/list is intentionally self-describing and can exceed the pipe
        // buffer. Drain it before waiting or the child blocks in write(2).
        let responseData = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: responseData)
                as? [String: Any])
    }
}
