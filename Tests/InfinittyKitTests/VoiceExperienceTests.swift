import AppKit
import XCTest
@testable import InfinittyKit

final class VoiceExperienceTests: XCTestCase {
    func testRealtimeResponseGateGivesPushToTalkExclusiveForegroundOwnership() {
        var gate = RealtimeResponseGate()
        gate.startInitialInput()
        XCTAssertFalse(gate.requestResponse())
        XCTAssertTrue(gate.pendingResponseCreate)

        XCTAssertTrue(gate.finishInput())
        gate.responseCreated()
        XCTAssertFalse(gate.suppressAssistantOutput)

        XCTAssertTrue(gate.beginInput())
        XCTAssertTrue(gate.suppressAssistantOutput)
        XCTAssertFalse(gate.requestResponse())

        let completionWhileListening = gate.responseDone()
        XCTAssertTrue(completionWhileListening.superseded)
        XCTAssertFalse(completionWhileListening.createPending)
        XCTAssertTrue(gate.isCapturingInput)

        XCTAssertTrue(gate.finishInput())
        XCTAssertTrue(gate.responseCreateIsOutstanding)
    }

    func testRealtimeResponseGateWaitsForCancelledResponseBeforeReplacement() {
        var gate = RealtimeResponseGate()
        gate.startInitialInput()
        XCTAssertTrue(gate.finishInput())
        gate.responseCreated()

        XCTAssertTrue(gate.beginInput())
        XCTAssertFalse(gate.finishInput())
        XCTAssertTrue(gate.pendingResponseCreate)

        let completion = gate.responseDone()
        XCTAssertTrue(completion.superseded)
        XCTAssertTrue(completion.createPending)
        XCTAssertTrue(gate.responseCreateIsOutstanding)
    }

    func testRealtimeResponseGateRetriesAReplacementRejectedDuringServerCleanup() {
        var gate = RealtimeResponseGate()
        gate.startInitialInput()
        XCTAssertTrue(gate.finishInput())

        XCTAssertEqual(gate.responseCreateRejectedBecauseAnotherResponseIsActive(), .retry)

        XCTAssertFalse(gate.responseCreateIsOutstanding)
        XCTAssertTrue(gate.pendingResponseCreate)
        XCTAssertTrue(gate.requestResponse())
        XCTAssertTrue(gate.responseCreateIsOutstanding)
        XCTAssertFalse(gate.pendingResponseCreate)
    }

    func testRealtimeResponseGateNeverRetriesAnActiveResponseCollisionForever() {
        var gate = RealtimeResponseGate()
        gate.startInitialInput()
        XCTAssertTrue(gate.finishInput())

        XCTAssertEqual(gate.responseCreateRejectedBecauseAnotherResponseIsActive(), .retry)
        XCTAssertTrue(gate.requestResponse())
        XCTAssertEqual(gate.responseCreateRejectedBecauseAnotherResponseIsActive(), .fail)

        XCTAssertFalse(
            gate.pendingResponseCreate,
            "a second collision in one turn must stop instead of creating an unbounded retry loop")
        XCTAssertFalse(gate.responseCreateIsOutstanding)
    }

    func testRealtimeResponseGateIgnoresAnOldCollisionWhileUserIsSpeaking() {
        var gate = RealtimeResponseGate()
        gate.startInitialInput()
        XCTAssertTrue(gate.finishInput())
        gate.responseCreated()
        XCTAssertTrue(gate.beginInput())

        XCTAssertEqual(
            gate.responseCreateRejectedBecauseAnotherResponseIsActive(),
            .ignore,
            "a stale server rejection must not tear down the new microphone turn")
        XCTAssertTrue(gate.isCapturingInput)
        XCTAssertFalse(gate.pendingResponseCreate)
    }

    func testVoiceDelegationUsesTheParkedWorkerToolPath() {
        XCTAssertTrue(VoiceAutomaticAgentDelegation.shouldDelegate(
            userText: "fix the voice screenshot bug", attemptedTool: "execute_command"))
        XCTAssertTrue(VoiceAutomaticAgentDelegation.shouldDelegate(
            userText: "delegate this to an agent", attemptedTool: "execute_command"))
        XCTAssertFalse(VoiceAutomaticAgentDelegation.shouldDelegate(
            userText: "delegate this to an agent", attemptedTool: "point_at"))
    }

    func testVoiceRepairsMalformedScreenshotCommandsFromRealtimeModel() throws {
        let repaired = try XCTUnwrap(VoiceToolIntentRepair.screenshotArguments(
            tool: "infinitty_command",
            arguments: [
                "domain": "inspect",
                "actions": [[
                    "op": "app.snapshot",
                    "arguments": [:],
                ]],
            ],
            userText: "Take a screenshot of my entire screen and open it"))
        XCTAssertEqual(repaired["operation"] as? String, "capture_and_open")
        XCTAssertEqual(repaired["scope"] as? String, "current_display")

        let reveal = try XCTUnwrap(VoiceToolIntentRepair.screenshotArguments(
            tool: "infinitty_command",
            arguments: [
                "actions": [[
                    "op": "system.screen_snapshot",
                    "arguments": ["operation": "capture_and_open"],
                ]],
            ],
            userText: "Open the folder in Finder where the screenshot is"))
        XCTAssertEqual(reveal["operation"] as? String, "reveal")
        XCTAssertEqual(reveal["scope"] as? String, "current_display")
    }

    func testVoiceRepairsModelInventedScreenAnnotationCoordinates() throws {
        let centered = try XCTUnwrap(VoiceToolIntentRepair.annotationArguments(
            tool: "annotate_screen",
            arguments: [
                "shape": "rectangle", "x": 16, "y": 16,
                "width": 30, "height": 30,
            ],
            userText: "Draw a square in the middle of the screen"))
        XCTAssertEqual(centered["shape"] as? String, "rectangle")
        XCTAssertEqual(centered["target"] as? String, "middle of the current display")
        XCTAssertNil(centered["x"])
        XCTAssertNil(centered["y"])
        XCTAssertNil(centered["width"])
        XCTAssertNil(centered["height"])

        let semantic = try XCTUnwrap(VoiceToolIntentRepair.annotationArguments(
            tool: "annotate_screen",
            arguments: [
                "shape": "rectangle", "target": "green Code button",
                "x": 16, "y": 16, "width": 30, "height": 30,
            ],
            userText: "Draw a rectangle around the green Code button"))
        XCTAssertEqual(semantic["target"] as? String, "green Code button")
        XCTAssertNil(semantic["x"])

        XCTAssertNil(VoiceToolIntentRepair.annotationArguments(
            tool: "annotate_screen",
            arguments: ["shape": "rectangle", "x": 10, "y": 20,
                        "width": 30, "height": 40],
            userText: "Draw at x 10 y 20 with width 30 and height 40"))
    }

    func testVoiceRepairsOpenInfinityFolderMistakeToSelfActivation() {
        XCTAssertTrue(VoiceToolIntentRepair.shouldActivateSelf(
            tool: "open_folder", arguments: ["path": "infinitty"],
            userText: "OpenInfinity.", applicationName: "Infinitty"))
        XCTAssertFalse(VoiceToolIntentRepair.shouldActivateSelf(
            tool: "open_folder", arguments: ["path": "Downloads"],
            userText: "Open Downloads", applicationName: "Infinitty"))
    }

    @MainActor
    func testFloatingCursorDefaultsOnAndHonorsOptOut() throws {
        let suite = "VoiceExperienceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = VoiceSettingsStore(defaults: defaults)

        XCTAssertTrue(settings.cursorEnabled)
        settings.cursorEnabled = false
        XCTAssertFalse(settings.cursorEnabled)
    }

    func testVoiceCatalogCoversScreenComputerFilesBrowserAndAgents() {
        let definitionNames = VoiceToolCatalog.definitions.compactMap { $0["name"] as? String }
        XCTAssertEqual(definitionNames, VoiceToolCatalog.names)
        XCTAssertEqual(
            Set(VoiceToolCatalog.names),
            Set([
                "infinitty_command",
                "permission_status", "permission_request", "permission_settings", "cursor_action",
                "caption_cursor", "screen_snapshot", "screen_context", "point_at", "annotate_screen",
                "clear_annotations", "menu_action", "clipboard_action",
                "conversation_quality",
                "click_element", "click_at", "type_text", "press_key", "scroll",
                "open_app", "open_url", "browser_action", "open_folder", "create_file",
                "list_panes", "get_context", "start_agent", "list_agents",
                "agent_status", "message_agent", "stop_agent", "execute_command",
            ]))
    }

    func testVoiceCatalogRoutesInfinittySurfacesBeforeVisualFallbacks() throws {
        let names = VoiceToolCatalog.definitions.compactMap { $0["name"] as? String }
        let startAgent = try XCTUnwrap(names.firstIndex(of: "start_agent"))
        let screenContext = try XCTUnwrap(names.firstIndex(of: "screen_context"))
        let screenSnapshot = try XCTUnwrap(names.firstIndex(of: "screen_snapshot"))
        let clickElement = try XCTUnwrap(names.firstIndex(of: "click_element"))
        let openURL = try XCTUnwrap(names.firstIndex(of: "open_url"))
        let openApp = try XCTUnwrap(names.firstIndex(of: "open_app"))
        let captionCursor = try XCTUnwrap(names.firstIndex(of: "caption_cursor"))
        let annotateScreen = try XCTUnwrap(names.firstIndex(of: "annotate_screen"))
        let menuAction = try XCTUnwrap(names.firstIndex(of: "menu_action"))
        let clipboardAction = try XCTUnwrap(names.firstIndex(of: "clipboard_action"))
        let conversationQuality = try XCTUnwrap(names.firstIndex(of: "conversation_quality"))
        XCTAssertLessThan(startAgent, screenContext)
        XCTAssertLessThan(startAgent, clickElement)
        XCTAssertLessThan(openURL, openApp)
        XCTAssertLessThan(captionCursor, screenContext)
        XCTAssertLessThan(screenSnapshot, screenContext)
        XCTAssertLessThan(annotateScreen, screenContext)
        XCTAssertLessThan(menuAction, screenContext)
        XCTAssertLessThan(clipboardAction, screenContext)
        XCTAssertLessThan(conversationQuality, screenContext)

        let instructions = VoiceToolCatalog.systemInstructions
        XCTAssertTrue(instructions.contains("infinitty-first routing"))
        XCTAssertTrue(instructions.contains("do not inspect the screen for an add-model button"))
        XCTAssertTrue(instructions.contains("chat.model_set"))
        XCTAssertTrue(instructions.contains("assume the Infinitty action first"))
        XCTAssertTrue(instructions.contains("means caption_cursor"))
        XCTAssertTrue(instructions.contains("means annotate_screen"))
        XCTAssertTrue(instructions.contains("means point_at"))
        XCTAssertTrue(instructions.contains("means screen_snapshot"))
        XCTAssertTrue(instructions.contains("must reuse the persisted latest capture"))
        XCTAssertTrue(instructions.contains("are not Infinitty surfaces"))
        XCTAssertTrue(instructions.contains("means clipboard_action"))
        XCTAssertTrue(instructions.contains("conversation_quality reports"))
        XCTAssertTrue(instructions.contains("never ask the user to name a provider"))
        XCTAssertTrue(instructions.contains("do not call list_agents before start_agent"))
        XCTAssertTrue(instructions.contains("an empty parked list is the reason to create one"))
        XCTAssertTrue(instructions.contains("voice remains the orchestrator"))
        XCTAssertTrue(instructions.contains("dedicated hidden workroom"))
        XCTAssertTrue(instructions.contains("never adopt or focus an unrelated visible Chat"))
    }

    func testAgentLaunchResolverAcceptsOnlyInstalledNamedProviders() throws {
        let available: [ProviderAvailability] = [
            ProviderAvailability(
                provider: .codex, isAvailable: true, statusLabel: "Detected",
                detail: "test", executableURL: URL(fileURLWithPath: "/opt/bin/codex")),
            ProviderAvailability(
                provider: .claude, isAvailable: false, statusLabel: "Missing",
                detail: "test", executableURL: nil),
        ]

        let codex = try VoiceAgentLaunchResolver.resolve("openai", availability: available)
        XCTAssertEqual(codex.provider, .codex)
        XCTAssertEqual(codex.executableURL.path, "/opt/bin/codex")
        XCTAssertThrowsError(
            try VoiceAgentLaunchResolver.resolve("claude", availability: available))
        XCTAssertThrowsError(
            try VoiceAgentLaunchResolver.resolve("codex; touch /tmp/no", availability: available))
    }

    func testAgentLaunchCommandsUseProviderSpecificPromptModes() {
        func command(_ provider: InfinittyAIProvider) -> String {
            VoiceAgentLaunchSpec(
                provider: provider,
                executableURL: URL(fileURLWithPath: "/opt/bin/agent"))
                .command(work: "Fix today's build")
        }

        XCTAssertEqual(command(.codex), "'/opt/bin/agent' 'Fix today'\\''s build'")
        XCTAssertEqual(command(.claude), "'/opt/bin/agent' 'Fix today'\\''s build'")
        XCTAssertEqual(
            command(.opencode),
            "'/opt/bin/agent' run --interactive 'Fix today'\\''s build'")
    }

    func testVoiceAgentRequestDefaultsToSharedChatAndSupportsExplicitDestinations() throws {
        let shared = try VoiceAgentStartRequest(arguments: [
            "agent": "codex", "work": "Fix the build",
        ])
        XCTAssertEqual(shared.destination, .sharedChat)
        XCTAssertNil(shared.chatID)

        let separate = try VoiceAgentStartRequest(arguments: [
            "agent": "claude", "work": "Review it", "destination": "new_chat",
            "name": "reviewer", "effort": "High",
        ])
        XCTAssertEqual(separate.destination, .newChat)
        XCTAssertEqual(separate.name, "reviewer")
        XCTAssertEqual(separate.effort, "High")

        let targeted = try VoiceAgentStartRequest(arguments: [
            "agent": "codex", "work": "Continue", "chat_id": "chat-4",
        ])
        XCTAssertEqual(targeted.destination, .chat)
        XCTAssertEqual(targeted.chatID, "chat-4")

        let terminal = try VoiceAgentStartRequest(arguments: [
            "agent": "opencode", "work": "Inspect logs", "destination": "terminal",
        ])
        XCTAssertEqual(terminal.destination, .terminal)
        XCTAssertThrowsError(try VoiceAgentStartRequest(arguments: [
            "agent": "codex", "work": "No", "destination": "somewhere",
        ]))
    }

    func testVoiceAgentRequestCanParkWithoutAnExplicitTask() throws {
        let capabilityRequest = try VoiceAgentStartRequest(arguments: [
            "agent": "claude",
            "capability": "general coding and debugging",
        ])
        let readyRequest = try VoiceAgentStartRequest(arguments: [
            "agent": "claude",
        ])

        XCTAssertEqual(capabilityRequest.work, "general coding and debugging")
        XCTAssertEqual(
            readyRequest.work,
            "Join this Chat and wait for the user's next instruction.")
    }

    @MainActor
    func testMessageAgentFallsBackToAnAgentAlreadyInChat() async throws {
        let handler = FloatingCursorToolHandler()
        var received: (agent: String, message: String)?
        handler.onMessageAgent = { agent, message in
            received = (agent, message)
            return "Adopted and sent"
        }

        let result = try await handler.message_agent([
            "agent": "opus",
            "message": "Fix the voice cursor spinner",
        ])

        XCTAssertEqual(result, "Adopted and sent")
        XCTAssertEqual(received?.agent, "opus")
        XCTAssertEqual(received?.message, "Fix the voice cursor spinner")
    }

    @MainActor
    func testListAgentsUsesCombinedParkedAndChatRoster() async throws {
        let handler = FloatingCursorToolHandler()
        handler.onListAgents = {
            "Agents already in Chat:\nchat-1: Claude Opus 5 (@opus)"
        }

        let result = try await handler.list_agents([:])

        XCTAssertTrue(result.contains("Claude Opus 5"))
        XCTAssertTrue(result.contains("chat-1"))
    }

    @MainActor
    func testParkedAgentLifecycleAndLookup() throws {
        let store = VoiceAgentDockStore()
        var sent = ""
        var stopped = false
        let first = store.park(
            agentName: "Codex", task: "Fix the build",
            binding: .init(
                message: { sent = $0 },
                stop: { stopped = true }))
        let second = store.park(agentName: "Claude", task: "Review the diff")

        store.update(first, status: .running, detail: "Running tests")
        store.update(second, status: .done, detail: "Review complete")

        XCTAssertEqual(store.items.count, 2)
        XCTAssertEqual(store.item(matching: "codex")?.id, first)
        XCTAssertEqual(store.item(matching: first.uuidString)?.status, .running)
        XCTAssertTrue(store.summary().contains("Running tests"))
        XCTAssertTrue(store.summary().contains("Review complete"))

        try store.send("Run the focused test", to: first)
        XCTAssertEqual(sent, "Run the focused test")
        XCTAssertEqual(store.item(matching: first.uuidString)?.detail, "Follow-up sent")
        XCTAssertThrowsError(try store.send("This must not reach a shell", to: second))
        XCTAssertThrowsError(try store.requireItem(matching: "  "))
        XCTAssertThrowsError(try store.stop(second))

        try store.stop(first)
        XCTAssertTrue(stopped)
        XCTAssertEqual(store.item(matching: first.uuidString)?.status, .stopped)

        store.dismiss(second)
        XCTAssertEqual(store.items.map(\.id), [first])
    }

    @MainActor
    func testParkedAgentCompletionIsRelayedOnceToActiveVoiceSession() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = VoiceController(conversationQualityLog: ConversationQualityLog(
            directoryURL: directory))
        let session = VoiceSessionHandleSpy()
        controller.installSessionHandleForTesting(session)
        let store = VoiceAgentDockStore()
        store.onCompletion = { item in controller.reportAgentCompletion(item) }
        let id = store.park(agentName: "Claude Opus 5", task: "Fix the cursor spinner")

        store.update(
            id, status: .done, detail: "Completed",
            recentOutput: "The spinner now stops after speech playback drains.")
        store.update(id, status: .done, detail: "Completed")

        XCTAssertEqual(session.notifications.count, 1)
        XCTAssertTrue(session.notifications[0].contains("Claude Opus 5"))
        XCTAssertTrue(session.notifications[0].contains("Fix the cursor spinner"))
        XCTAssertTrue(session.notifications[0].contains(
            "The spinner now stops after speech playback drains."))
    }

    @MainActor
    func testUnchangedAgentMonitorSampleDoesNotRefreshDock() {
        let store = VoiceAgentDockStore()
        let id = store.park(agentName: "Codex", task: "Build")
        var refreshes = 0
        store.onItemsChanged = { refreshes += 1 }

        store.update(
            id, status: .starting, detail: "Preparing the agent")
        XCTAssertEqual(refreshes, 0)

        store.update(id, status: .running, detail: "Working")
        XCTAssertEqual(refreshes, 1)
    }

    @MainActor
    func testCompletedChatAgentCanReceiveAnotherVoiceFollowUp() throws {
        let store = VoiceAgentDockStore()
        var sent = ""
        let id = store.park(
            agentName: "Reviewer", task: "Review the diff",
            binding: .init(
                message: { sent = $0 },
                acceptsFollowUpsWhenDone: true))
        store.update(id, status: .done, detail: "Review complete")

        XCTAssertTrue(store.canSend(to: id))
        try store.send("Now review the tests", to: id)

        XCTAssertEqual(sent, "Now review the tests")
        XCTAssertEqual(store.item(matching: id.uuidString)?.status, .running)
    }

    @MainActor
    func testSynchronousChatFollowUpCompletionIsNotOverwrittenAsRunning() throws {
        let store = VoiceAgentDockStore()
        var id: UUID!
        id = store.park(
            agentName: "Builder", task: "Build",
            binding: .init(
                message: { _ in
                    store.update(id, status: .done, detail: "Finished immediately")
                },
                acceptsFollowUpsWhenDone: true))
        store.update(id, status: .done)

        try store.send("One more thing", to: id)

        XCTAssertEqual(store.item(matching: id.uuidString)?.status, .done)
        XCTAssertEqual(
            store.item(matching: id.uuidString)?.detail, "Finished immediately")
    }

    @MainActor
    func testClosedChatFollowUpThrowsAndRestoresCompletedStatus() throws {
        let store = VoiceAgentDockStore()
        let id = store.park(
            agentName: "Builder", task: "Build",
            binding: .init(
                message: { _ in
                    throw VoiceAgentDockError.actionUnavailable(
                        "accept messages because its Chat was closed")
                },
                acceptsFollowUpsWhenDone: true))
        store.update(id, status: .done, detail: "Previously completed")

        XCTAssertThrowsError(try store.send("More work", to: id))
        XCTAssertEqual(store.item(matching: id.uuidString)?.status, .done)
        XCTAssertEqual(
            store.item(matching: id.uuidString)?.detail, "Previously completed")
    }

    @MainActor
    func testRunningChatAgentFailsWhenOwningAssistantCloses() throws {
        let store = VoiceAgentDockStore()
        let codex = PetAssistant.AgentChoice(
            kind: .codex, modelID: "gpt-voice-test",
            displayName: "Codex Voice Test", symbolName: "o.circle")
        var assistant: PetAssistant? = PetAssistant(
            config: AppConfig(), availableChoices: [.auto, codex],
            requestRunner: { _, _, _, _ in })
        let agent = try XCTUnwrap(assistant).addAgentFromControl(query: "codex")
        let threadID = try XCTUnwrap(assistant).controlState().activeThreadID
        try XCTUnwrap(assistant).submitToAgentFromControl(
            agentID: agent.id, threadID: threadID, text: "Keep running")
        let itemID = store.park(agentName: agent.displayName, task: "Keep running")
        store.update(itemID, status: .running)
        let monitor = VoiceChatAgentMonitor(
            assistant: try XCTUnwrap(assistant), agentID: agent.id,
            threadID: threadID, itemID: itemID, store: store)
        monitor.startMonitoring()

        assistant = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.9))

        XCTAssertEqual(store.item(matching: itemID.uuidString)?.status, .failed)
        XCTAssertEqual(
            store.item(matching: itemID.uuidString)?.detail,
            "The owning Chat was closed")
        _ = monitor
    }

    func testComputerControlRejectsAmbiguousKeysAndUnknownModifiers() {
        XCTAssertThrowsError(try VoiceComputerInput.pressKey("deleteEverything", modifiers: []))
        XCTAssertThrowsError(try VoiceComputerInput.pressKey("a", modifiers: ["hyper"]))
    }

    func testScreenshotTargetMapsThroughWindowBounds() {
        let capture = VoiceScreenCapture(
            imageData: Data(),
            window: VoiceComputerUseWindowInfo(
                id: 9, pid: 42, owner: "Safari", name: "Example",
                quartzBounds: CGRect(x: 100, y: 60, width: 800, height: 600)),
            pixelSize: CGSize(width: 1600, height: 1200))
        let target = capture.quartzTarget(
            pixelRect: CGRect(x: 400, y: 300, width: 320, height: 240),
            label: "Options")

        XCTAssertEqual(target.quartzRect.origin.x, 300, accuracy: 0.001)
        XCTAssertEqual(target.quartzRect.origin.y, 210, accuracy: 0.001)
        XCTAssertEqual(target.quartzRect.width, 160, accuracy: 0.001)
        XCTAssertEqual(target.quartzRect.height, 120, accuracy: 0.001)
        XCTAssertEqual(target.label, "Options")
    }

    func testFileCreationRefusesOverwriteUnlessExplicit() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let created = try VoiceFileOperations.createFile(
            path: "notes/today.txt", content: "first", baseDirectory: root,
            overwrite: false)
        XCTAssertEqual(try String(contentsOf: created), "first")
        XCTAssertThrowsError(try VoiceFileOperations.createFile(
            path: "notes/today.txt", content: "second", baseDirectory: root,
            overwrite: false))
        _ = try VoiceFileOperations.createFile(
            path: "notes/today.txt", content: "second", baseDirectory: root,
            overwrite: true)
        XCTAssertEqual(try String(contentsOf: created), "second")
    }

    func testFileCreationRefusesPathsOutsideTheWorkspace() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertThrowsError(try VoiceFileOperations.createFile(
            path: "/tmp/infinitty-escape.txt",
            content: "nope",
            baseDirectory: root,
            workspaceRoot: root,
            overwrite: false))
    }

    func testRealtimeResponseGateAbortInputClearsCapture() {
        var gate = RealtimeResponseGate()
        gate.startInitialInput()
        XCTAssertTrue(gate.isCapturingInput)
        gate.abortInput()
        XCTAssertFalse(gate.isCapturingInput)
        XCTAssertTrue(gate.requestResponse())
    }
}

private final class VoiceSessionHandleSpy: VoiceSessionHandle {
    var notifications: [String] = []

    func stop() {}
    func beginInput() throws {}
    func finishInput() {}
    func syncContext(_ context: VoiceContextSnapshot) {}
    func syncConversationJournal(_ journal: String) {}
    func notify(_ text: String) { notifications.append(text) }
}
