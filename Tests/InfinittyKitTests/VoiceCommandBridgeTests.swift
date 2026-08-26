import Foundation
import InfinittyCommandCore
import XCTest
@testable import InfinittyKit

final class VoiceCommandBridgeTests: XCTestCase {
    func testGenericVoiceCommandSchemaCoversEveryCanonicalDomainAndOperation() throws {
        let tool = try XCTUnwrap(VoiceToolCatalog.definitions.first {
            $0["name"] as? String == "infinitty_command"
        })
        let parameters = try XCTUnwrap(tool["parameters"] as? [String: Any])
        let properties = try XCTUnwrap(parameters["properties"] as? [String: Any])
        let domain = try XCTUnwrap(properties["domain"] as? [String: Any])
        XCTAssertEqual(
            Set(try XCTUnwrap(domain["enum"] as? [String])),
            Set(InfinittyCommandDomain.allCases.map(\.rawValue)))

        let actions = try XCTUnwrap(properties["actions"] as? [String: Any])
        let item = try XCTUnwrap(actions["items"] as? [String: Any])
        let actionProperties = try XCTUnwrap(item["properties"] as? [String: Any])
        let operation = try XCTUnwrap(actionProperties["op"] as? [String: Any])
        XCTAssertEqual(
            Set(try XCTUnwrap(operation["enum"] as? [String])),
            Set(InfinittyCommandOperationCatalog.all.map(\.name)))
    }

    func testCanonicalBridgeAddsActionIDsAndMutationIdempotency() throws {
        let request = try VoiceCanonicalCommandBridge.request(from: [
            "domain": "layout",
            "actions": [[
                "op": "pane.focus",
                "arguments": ["paneId": "pane-1"],
            ]],
        ])

        XCTAssertEqual(request.domain, .layout)
        XCTAssertEqual(request.actions.first?.id, "voice-action-1")
        XCTAssertEqual(request.actions.first?.op, "pane.focus")
        XCTAssertTrue(request.idempotencyKey?.hasPrefix("voice-") == true)
    }

    func testCompoundTwoAgentPlanDefaultsToOneSharedWorkroom() throws {
        let actions = try VoiceAgentCompoundPlanner.actionArguments(from: [
            "work": "Ship the feature",
            "agents": [
                ["agent": "codex", "work": "Implement it"],
                ["agent": "claude", "work": "Review it"],
            ],
        ])
        let requests = try actions.map(VoiceAgentStartRequest.init(arguments:))

        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.map(\.destination), [.sharedChat, .sharedChat])
        XCTAssertEqual(requests.map(\.work), ["Implement it", "Review it"])
    }

    func testExplicitSplitPlacementCreatesSeparatePanels() throws {
        let actions = try VoiceAgentCompoundPlanner.actionArguments(from: [
            "work": "Compare approaches",
            "placement": "separate_panels",
            "agents": [
                ["agent": "codex"],
                ["agent": "claude"],
            ],
        ])
        let requests = try actions.map(VoiceAgentStartRequest.init(arguments:))

        XCTAssertEqual(requests.map(\.destination), [.newChat, .newChat])
        XCTAssertEqual(requests.map(\.work), ["Compare approaches", "Compare approaches"])
    }

    func testCapabilitySelectionHandsOffOnlyDiscoveredModelAndEffort() throws {
        let catalog = AgentCapabilityCatalog(providers: [
            .init(provider: .codex, isAvailable: true, models: [
                DiscoveredModel(
                    id: "catalog-spatial", name: "Spatial Builder",
                    description: "Coding for 3D geometry, meshes, and rendering.",
                    isDefault: false, efforts: ["low", "high"],
                    defaultEffort: "low", group: nil),
            ]),
        ])
        let resolved = try VoiceAgentCapabilityHandoff.resolve(arguments: [
            "capability": "a good coding agent for 3D",
            "work": "Build the scene editor",
            "destination": "shared_chat",
        ], catalog: catalog)

        XCTAssertEqual(resolved["agent"] as? String, "catalog-spatial")
        XCTAssertEqual(resolved["selected_model"] as? String, "catalog-spatial")
        XCTAssertEqual(resolved["selected_provider"] as? String, "codex")
        XCTAssertEqual(resolved["effort"] as? String, "high")
    }

    func testCapabilitySelectionDoesNotGuessFromProviderFallbacks() {
        let catalog = AgentCapabilityCatalog(providers: [
            .init(provider: .claude, isAvailable: true, models: []),
            .init(provider: .codex, isAvailable: true, models: []),
        ])

        XCTAssertThrowsError(try VoiceAgentCapabilityHandoff.resolve(arguments: [
            "capability": "a good coding agent for 3D",
            "work": "Build the scene editor",
        ], catalog: catalog))
        XCTAssertThrowsError(try VoiceAgentCapabilityHandoff.resolve(arguments: [
            "capability": "a good coding agent for 3D",
            "provider": "codex",
            "work": "Build the scene editor",
        ], catalog: catalog))
    }

    @MainActor
    func testCanonicalDispatchUsesTypedRequestAndPreservesStructuredResult() async throws {
        let controller = VoiceController()
        var received: InfinittyCommandRequest?
        controller.canonicalCommandDispatch = { request in
            received = request
            return "{\"ok\":true,\"requestId\":\"\(request.requestId)\",\"results\":[]}"
        }

        let output = await controller.dispatchToolForTesting(
            name: "infinitty_command",
            args: [
                "domain": "inspect",
                "actions": [["op": "pane.list"]],
            ])
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])

        XCTAssertEqual(received?.domain, .inspect)
        XCTAssertEqual(received?.actions.first?.op, "pane.list")
        XCTAssertEqual(object["ok"] as? Bool, true)
    }

    @MainActor
    func testCompoundDispatchStartsTwoTrackedAgentsWithoutUsingTerminalDefault() async throws {
        let handler = FloatingCursorToolHandler()
        var requests: [VoiceAgentStartRequest] = []
        handler.onStartAgent = { request in
            requests.append(request)
            return UUID()
        }
        let controller = VoiceController()
        controller.toolHandler = handler

        let output = await controller.dispatchToolForTesting(
            name: "start_agent",
            args: [
                "work": "Finish the feature",
                "agents": [
                    ["agent": "codex", "work": "Implement"],
                    ["agent": "claude", "work": "Review"],
                ],
            ])
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])

        XCTAssertEqual(requests.map(\.destination), [.sharedChat, .sharedChat])
        XCTAssertEqual((object["agents"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual(object["ok"] as? Bool, true)
    }

    @MainActor
    func testPlainTextHandlerFailureIsNeverNormalizedAsSuccess() async throws {
        let controller = VoiceController()
        let handler = FloatingCursorToolHandler()
        controller.toolHandler = handler

        let output = await controller.dispatchToolForTesting(
            name: "caption_cursor", args: [:])
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        let error = try XCTUnwrap(object["error"] as? [String: Any])
        XCTAssertEqual(object["ok"] as? Bool, false)
        XCTAssertEqual(error["code"] as? String, "tool_rejected")
        XCTAssertEqual(error["category"] as? String, "operational")
    }

    @MainActor
    func testCompoundAgentStructuredFailureIsNotReportedAsSuccess() async throws {
        let controller = VoiceController()
        let handler = FloatingCursorToolHandler()
        controller.toolHandler = handler

        let output = await controller.dispatchToolForTesting(
            name: "start_agent",
            args: ["agent": "codex", "work": "Implement the feature"])
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        let agent = try XCTUnwrap((object["agents"] as? [[String: Any]])?.first)
        let error = try XCTUnwrap(agent["error"] as? [String: Any])

        XCTAssertEqual(object["ok"] as? Bool, false)
        XCTAssertEqual(agent["ok"] as? Bool, false)
        XCTAssertEqual(error["code"] as? String, "agent_launcher_unavailable")
    }

    @MainActor
    func testVoiceControllerRecordsOneCompletedToolThroughProductionEventPath() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ConversationQualityLog(directoryURL: directory)
        let controller = VoiceController(conversationQualityLog: log)
        let session = RealtimeVoiceSession(config: .init(
            provider: .openai,
            url: try XCTUnwrap(URL(string: "wss://example.invalid/realtime")),
            apiKey: "test", voice: "test", instructions: "test", tools: [],
            inputDeviceID: nil))
        session.toolDispatch = { _, _ in "{\"ok\":true}" }
        session.onToolEvent = { event in controller.handleToolEvent(event) }
        let delivered = expectation(description: "completed tool event delivered")
        controller.onToolEvent = { event in
            if event.phase == .done { delivered.fulfill() }
        }
        session.acceptToolCall(
            callId: "call-1", name: "clipboard_action",
            argumentsJSON: "{\"operation\":\"write\"}")
        await fulfillment(of: [delivered], timeout: 1)
        let summary = await log.summaryAsync()

        XCTAssertEqual(summary.toolCallCount, 1)
        XCTAssertEqual(summary.failedToolCallCount, 0)
    }
}
