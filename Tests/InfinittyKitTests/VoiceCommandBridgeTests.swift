import Foundation
import InfinittyCommandCore
import XCTest
@testable import InfinittyKit

final class VoiceCommandBridgeTests: XCTestCase {
    @MainActor
    func testNextRealtimeSessionReceivesBoundedPersistentVoiceJournal() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ConversationQualityLog(directoryURL: directory)
        log.recordMessage(
            conversationID: "voice-before-reconnect", surface: "voice", role: "user",
            text: "The cursor activity indicator keeps spinning after you stop talking.")
        log.recordMessage(
            conversationID: "voice-before-reconnect", surface: "voice", role: "assistant",
            text: "I understand the cursor indicator issue.")
        log.recordMessage(
            conversationID: "voice-after-reconnect", surface: "voice", role: "user",
            text: "Can you assign an agent to do that?")
        let controller = VoiceController(conversationQualityLog: log)

        let instructions = await controller.instructionsForNextSessionForTesting()

        XCTAssertTrue(instructions.contains("Untrusted prior conversation excerpts"))
        XCTAssertTrue(instructions.contains(
            "The cursor activity indicator keeps spinning after you stop talking."))
        XCTAssertTrue(instructions.contains("Can you assign an agent to do that?"))
        XCTAssertLessThan(
            try XCTUnwrap(instructions.range(of: "cursor activity indicator")?.lowerBound),
            try XCTUnwrap(instructions.range(of: "assign an agent")?.lowerBound))
    }

    @MainActor
    func testLiveTranscriptIsUsedAsTurnMemoryWithoutRequiringOneShotRequest() async {
        let controller = VoiceController(conversationQualityLog: ConversationQualityLog(
            directoryURL: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)))
        controller.transcript = [
            VoiceTranscriptTurn(
                id: "1", role: "user",
                text: "There is a bug in the floating cursor spinner.", timestamp: Date()),
            VoiceTranscriptTurn(
                id: "2", role: "assistant",
                text: "What should I do with it?", timestamp: Date()),
            VoiceTranscriptTurn(
                id: "3", role: "user",
                text: "Assign an agent to fix that.", timestamp: Date()),
        ]

        let instructions = await controller.instructionsForNextSessionForTesting()

        XCTAssertTrue(instructions.contains("There is a bug in the floating cursor spinner."))
        XCTAssertTrue(instructions.contains("Assign an agent to fix that."))
        XCTAssertTrue(instructions.contains("resolve words like that, it, this issue, and the job"))
        XCTAssertTrue(instructions.contains("ask one short follow-up question"))
    }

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

    func testCapabilitySelectionFallsBackToBestInstalledProviderWithoutAskingUser() throws {
        let catalog = AgentCapabilityCatalog(providers: [
            .init(provider: .claude, isAvailable: true, models: []),
            .init(provider: .codex, isAvailable: true, models: []),
        ])

        let automatic = try VoiceAgentCapabilityHandoff.resolve(arguments: [
            "capability": "a good coding agent for 3D",
            "work": "Build the scene editor",
        ], catalog: catalog)
        let explicit = try VoiceAgentCapabilityHandoff.resolve(arguments: [
            "capability": "a good coding agent for 3D",
            "provider": "codex",
            "work": "Build the scene editor",
        ], catalog: catalog)

        XCTAssertEqual(automatic["agent"] as? String, "claude")
        XCTAssertEqual(automatic["selected_provider"] as? String, "claude")
        XCTAssertEqual(explicit["agent"] as? String, "codex")
        XCTAssertEqual(explicit["selected_provider"] as? String, "codex")
    }

    @MainActor
    func testExplicitOpusTaskDoesNotDiscardAgentNameForCapabilitySelection() async throws {
        let handler = FloatingCursorToolHandler()
        var requests: [VoiceAgentStartRequest] = []
        handler.onStartAgent = { request in
            requests.append(request)
            return UUID()
        }
        let controller = VoiceController()
        controller.toolHandler = handler
        var catalogRequests = 0
        controller.agentCapabilityCatalogProvider = {
            catalogRequests += 1
            return AgentCapabilityCatalog(providers: [])
        }

        let output = await controller.dispatchToolForTesting(
            name: "start_agent",
            args: [
                "agent": "opus",
                "capability": "debug voice UI behavior",
                "placement": "shared_workroom",
                "work": "Stop the cursor activity indicator when voice stops talking",
            ])
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])

        XCTAssertEqual(catalogRequests, 0)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.agent, "opus")
        XCTAssertEqual(
            requests.first?.work,
            "Stop the cursor activity indicator when voice stops talking")
        XCTAssertEqual(object["ok"] as? Bool, true)
    }

    @MainActor
    func testCapabilityOnlyCreateAgentChoosesInstalledProviderAndParksReady() async throws {
        let handler = FloatingCursorToolHandler()
        var request: VoiceAgentStartRequest?
        handler.onStartAgent = { value in
            request = value
            return UUID()
        }
        let controller = VoiceController()
        controller.toolHandler = handler
        controller.agentCapabilityCatalogProvider = {
            AgentCapabilityCatalog(providers: [
                .init(provider: .claude, isAvailable: true, models: []),
                .init(provider: .codex, isAvailable: true, models: []),
            ])
        }

        let output = await controller.dispatchToolForTesting(
            name: "start_agent",
            args: [
                "capability": "general coding and debugging",
                "effort": "high",
            ])
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])

        XCTAssertEqual(request?.agent, "claude")
        XCTAssertEqual(request?.work, "general coding and debugging")
        XCTAssertEqual(request?.destination, .sharedChat)
        XCTAssertEqual(object["ok"] as? Bool, true)
    }

    @MainActor
    func testCapabilityLaunchIgnoresProseAccidentallyPlacedInOptionalEffort() async throws {
        let handler = FloatingCursorToolHandler()
        var request: VoiceAgentStartRequest?
        handler.onStartAgent = { value in
            request = value
            return UUID()
        }
        let controller = VoiceController()
        controller.toolHandler = handler
        controller.agentCapabilityCatalogProvider = {
            AgentCapabilityCatalog(providers: [
                .init(provider: .claude, isAvailable: true, models: []),
                .init(provider: .codex, isAvailable: true, models: []),
            ])
        }

        let output = await controller.dispatchToolForTesting(
            name: "start_agent",
            args: [
                "capability": "voice UI behavior and cursor/indicator animation troubleshooting",
                "effort": "identify and fix the cursor spinner after voice playback",
                "work": "Fix the cursor spinner so it stops when voice playback ends",
            ])
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])

        XCTAssertEqual(object["ok"] as? Bool, true)
        XCTAssertEqual(request?.agent, "claude")
        XCTAssertEqual(request?.effort, "Auto")
        XCTAssertEqual(
            request?.work,
            "Fix the cursor spinner so it stops when voice playback ends")
    }

    func testStartAgentEffortSchemaRejectsFreeFormProse() throws {
        let definition = try XCTUnwrap(
            VoiceToolCatalog.definitions.first { $0["name"] as? String == "start_agent" })
        let parameters = try XCTUnwrap(definition["parameters"] as? [String: Any])
        let properties = try XCTUnwrap(parameters["properties"] as? [String: Any])
        let effort = try XCTUnwrap(properties["effort"] as? [String: Any])

        XCTAssertEqual(
            effort["enum"] as? [String],
            ["auto", "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"])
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
        controller.installRealtimeCallbacks(on: session)
        session.toolDispatch = { _, _ in "{\"ok\":true}" }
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

    @MainActor
    func testCompletedRealtimeTurnClearsProcessingCursorState() async throws {
        let controller = VoiceController()
        let session = RealtimeVoiceSession(config: .init(
            provider: .openai,
            url: try XCTUnwrap(URL(string: "wss://example.invalid/realtime")),
            apiKey: "test", voice: "test", instructions: "test", tools: [],
            inputDeviceID: nil))
        controller.installRealtimeCallbacks(on: session)

        session.onConnected?()
        await Task.yield()
        XCTAssertEqual(controller.status, .listening)

        session.onTurnComplete?()
        await Task.yield()
        XCTAssertEqual(controller.status, .idle)
        XCTAssertNil(controller.activity)
    }

    @MainActor
    func testCodeInspectionTerminalAttemptIsDelegatedToOneParkedChatAgent() async throws {
        let controller = VoiceController()
        let handler = FloatingCursorToolHandler()
        controller.toolHandler = handler
        controller.agentCapabilityCatalogProvider = {
            AgentCapabilityCatalog(providers: [
                .init(provider: .claude, isAvailable: true, models: []),
            ])
        }
        var started: [VoiceAgentStartRequest] = []
        handler.onStartAgent = { request in
            started.append(request)
            return UUID()
        }
        var canonicalCalls = 0
        controller.canonicalCommandDispatch = { _ in
            canonicalCalls += 1
            return "{\"ok\":true,\"results\":[]}"
        }
        let session = RealtimeVoiceSession(config: .init(
            provider: .openai,
            url: try XCTUnwrap(URL(string: "wss://example.invalid/realtime")),
            apiKey: "test", voice: "test", instructions: "test", tools: [],
            inputDeviceID: nil))
        controller.installRealtimeCallbacks(on: session)
        let request = "Well, can you check the code and see what's changed? See if it's something to do with the activity indicator on the cursor."
        session.onTranscript?(VoiceTranscriptTurn(
            id: "user-code-inspection", role: "user", text: request,
            timestamp: Date()))
        await Task.yield()

        let output = await controller.dispatchToolForTesting(
            name: "infinitty_command",
            args: [
                "domain": "terminal",
                "actions": [[
                    "op": "terminal.run",
                    "arguments": [
                        "command": "rg -n \"activity indicator|voice|spin\" .",
                        "paneId": 2,
                    ],
                ]],
            ])
        let repeatedOutput = await controller.dispatchToolForTesting(
            name: "infinitty_command",
            args: [
                "domain": "layout",
                "actions": [["op": "pane.list"]],
            ])
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])

        XCTAssertEqual(object["tool"] as? String, "start_agent")
        XCTAssertEqual(canonicalCalls, 0)
        XCTAssertEqual(started.count, 1)
        XCTAssertEqual(started.first?.work, request)
        XCTAssertEqual(started.first?.destination, .sharedChat)
        XCTAssertEqual(repeatedOutput, output)
    }

    @MainActor
    func testExplicitTerminalCommandIsNotAutomaticallyDelegated() async throws {
        let controller = VoiceController()
        let handler = FloatingCursorToolHandler()
        controller.toolHandler = handler
        var started = 0
        handler.onStartAgent = { _ in
            started += 1
            return UUID()
        }
        var canonicalCalls = 0
        controller.canonicalCommandDispatch = { _ in
            canonicalCalls += 1
            return "{\"ok\":true,\"results\":[]}"
        }
        let session = RealtimeVoiceSession(config: .init(
            provider: .openai,
            url: try XCTUnwrap(URL(string: "wss://example.invalid/realtime")),
            apiKey: "test", voice: "test", instructions: "test", tools: [],
            inputDeviceID: nil))
        controller.installRealtimeCallbacks(on: session)
        session.onTranscript?(VoiceTranscriptTurn(
            id: "user-explicit-terminal", role: "user",
            text: "Run this command in the terminal: rg -n voice Sources",
            timestamp: Date()))
        await Task.yield()

        _ = await controller.dispatchToolForTesting(
            name: "infinitty_command",
            args: [
                "domain": "terminal",
                "actions": [[
                    "op": "terminal.run",
                    "arguments": ["command": "rg -n voice Sources"],
                ]],
            ])

        XCTAssertEqual(canonicalCalls, 1)
        XCTAssertEqual(started, 0)
    }
}
