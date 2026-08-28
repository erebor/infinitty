import XCTest
@testable import InfinittyKit

final class ChatTodoTests: XCTestCase {
    func testPlanSummaryReportsActiveDoneAndQueuedWork() {
        let summary = ChatTodoPlanSummary(todos: [
            todo("active-1", .pending),
            todo("active-2", .pending),
            todo("queued-1", .notStarted),
            todo("queued-2", .notStarted),
            todo("queued-3", .notStarted),
        ])

        XCTAssertEqual(summary.compactLabel, "2 active · 0/5 done · 3 queued")
        XCTAssertEqual(
            summary.accessibilityLabel,
            "Plan, 0 of 5 done, 2 in progress, 3 queued")
        XCTAssertEqual(ChatTodo.Status.pending.label, "In progress")
        XCTAssertEqual(ChatTodo.Status.notStarted.label, "Queued")
    }

    private func todo(
        _ id: String, _ status: ChatTodo.Status = .notStarted, assignee: String? = nil
    ) -> ChatTodo {
        ChatTodo(id: id, text: "task \(id)", status: status, assignee: assignee)
    }

    // MARK: Status cycle

    func testStatusCyclesNotStartedToPendingToDoneAndBack() {
        XCTAssertEqual(ChatTodo.Status.notStarted.next, .pending)
        XCTAssertEqual(ChatTodo.Status.pending.next, .done)
        XCTAssertEqual(ChatTodo.Status.done.next, .notStarted)
    }

    // MARK: PaneTodo round-trip

    func testPaneTodoRoundTripPreservesAllThreeStates() {
        for status in ChatTodo.Status.allCases {
            let original = ChatTodo(id: "x", text: "t", status: status)
            let restored = ChatTodo(original.paneTodo, index: 0)
            XCTAssertEqual(restored.status, status, "\(status) did not survive")
            XCTAssertEqual(restored.text, "t")
        }
    }

    func testPaneTodoInProgressMapsToPendingNotNotStarted() {
        // The MCP schema calls the not-started state "pending"; the drawer's
        // "Pending" is in_progress. Guard the mapping against a silent flip.
        let parsed = PaneTodoParser.parse(
            #"[{"content":"a","status":"in_progress"},{"content":"b","status":"pending"}]"#)
        let todos = (parsed ?? []).enumerated().map { ChatTodo($0.element, index: $0.offset) }
        XCTAssertEqual(todos.map(\.status), [.pending, .notStarted])
    }

    func testCanonicalStatusVocabularyRoundTrips() {
        XCTAssertEqual(ChatTodo.Status(canonicalValue: "pending"), .notStarted)
        XCTAssertEqual(ChatTodo.Status(canonicalValue: "in_progress"), .pending)
        XCTAssertEqual(ChatTodo.Status(canonicalValue: "completed"), .done)
        XCTAssertNil(ChatTodo.Status(canonicalValue: "blocked"))
        XCTAssertEqual(ChatTodo.Status.notStarted.canonicalValue, "pending")
        XCTAssertEqual(ChatTodo.Status.pending.canonicalValue, "in_progress")
        XCTAssertEqual(ChatTodo.Status.done.canonicalValue, "completed")
    }

    // MARK: Assignment

    func testAssignsToLeastBusyAgent() {
        let existing = [
            todo("1", .pending, assignee: "opus"),
            todo("2", .pending, assignee: "opus"),
            todo("3", .pending, assignee: "sonnet"),
        ]
        XCTAssertEqual(
            ChatTodoAssignment.nextAssignee(
                agents: ["opus", "sonnet", "haiku"], todos: existing, current: nil),
            "haiku")
    }

    func testDoneItemsDoNotCountAsLoad() {
        let existing = [
            todo("1", .done, assignee: "opus"),
            todo("2", .done, assignee: "opus"),
            todo("3", .pending, assignee: "sonnet"),
        ]
        XCTAssertEqual(
            ChatTodoAssignment.nextAssignee(
                agents: ["opus", "sonnet"], todos: existing, current: nil),
            "opus")
    }

    func testTieBreakPrefersAnAgentOtherThanTheCurrentHolder() {
        // Everyone idle: re-pending an item should move it on, not hand it back.
        XCTAssertEqual(
            ChatTodoAssignment.nextAssignee(
                agents: ["opus", "sonnet"], todos: [], current: "opus"),
            "sonnet")
    }

    func testTieBreakIsStableWhenThereIsNoCurrentHolder() {
        XCTAssertEqual(
            ChatTodoAssignment.nextAssignee(
                agents: ["opus", "sonnet"], todos: [], current: nil),
            "opus")
    }

    func testNoAgentsYieldsNoAssignee() {
        XCTAssertNil(
            ChatTodoAssignment.nextAssignee(agents: [], todos: [], current: "opus"))
    }

    func testBusiestCurrentHolderStillLosesToAnIdleAgent() {
        // Load beats the tie-break rule: a genuinely idle agent wins even if
        // the current holder would also have been "preferred".
        let existing = [todo("1", .pending, assignee: "sonnet")]
        XCTAssertEqual(
            ChatTodoAssignment.nextAssignee(
                agents: ["sonnet", "haiku"], todos: existing, current: "haiku"),
            "haiku")
    }

    // MARK: Run-state transitions

    @MainActor
    func testAdvanceAssignsOnPendingAndClearsOnNotStarted() {
        let state = AssistantRunPresentationState()
        state.setTodos([todo("1"), todo("2")])
        var observed: [ChatTodo] = []
        state.onTodoChanged = { observed.append($0) }

        state.advanceTodo("1", agents: ["opus", "sonnet"])
        XCTAssertEqual(state.todos[0].status, .pending)
        XCTAssertEqual(state.todos[0].assignee, "opus")

        state.advanceTodo("1", agents: ["opus", "sonnet"])
        XCTAssertEqual(state.todos[0].status, .done)
        XCTAssertEqual(state.todos[0].assignee, "opus", "done keeps who did it")

        state.advanceTodo("1", agents: ["opus", "sonnet"])
        XCTAssertEqual(state.todos[0].status, .notStarted)
        XCTAssertNil(state.todos[0].assignee, "unstarted work belongs to nobody")

        XCTAssertEqual(observed.count, 3)
    }

    @MainActor
    func testReassignmentMovesWorkOffTheCurrentHolder() {
        let state = AssistantRunPresentationState()
        state.setTodos([todo("1")])
        state.advanceTodo("1", agents: ["opus", "sonnet"])   // -> pending/opus
        XCTAssertEqual(state.todos[0].assignee, "opus")
        state.advanceTodo("1", agents: ["opus", "sonnet"])   // -> done
        state.advanceTodo("1", agents: ["opus", "sonnet"])   // -> notStarted
        state.advanceTodo("1", agents: ["opus", "sonnet"])   // -> pending again
        XCTAssertEqual(state.todos[0].assignee, "sonnet")
    }

    @MainActor
    func testAgentRepublishDoesNotDropUserAssignments() {
        let state = AssistantRunPresentationState()
        state.setTodos([ChatTodo(id: "todo-0", text: "ship it")])
        state.advanceTodo("todo-0", agents: ["opus"])
        XCTAssertEqual(state.todos[0].assignee, "opus")

        // Agent republishes the same list (no assignee field on the wire).
        state.setTodos([ChatTodo(id: "todo-0", text: "ship it", status: .pending)])
        XCTAssertEqual(state.todos[0].assignee, "opus")
    }

    @MainActor
    func testClearingThePlanCollapsesTheDrawer() {
        let state = AssistantRunPresentationState()
        state.setTodos([todo("1")])
        state.todosExpanded = true
        state.setTodos([])
        XCTAssertFalse(state.todosExpanded)
    }

    @MainActor
    func testAdvancingAnUnknownIdIsANoOp() {
        let state = AssistantRunPresentationState()
        state.setTodos([todo("1")])
        var fired = false
        state.onTodoChanged = { _ in fired = true }
        state.advanceTodo("nope", agents: ["opus"])
        XCTAssertEqual(state.todos[0].status, .notStarted)
        XCTAssertFalse(fired)
    }

    @MainActor
    func testAssistantTodoControlIsPerThreadAndCompletesAllInOneMutation() throws {
        let assistant = PetAssistant(config: AppConfig(), availableChoices: [.auto])
        let panel = assistant.makeSidebarPanelView()
        let firstThreadID = assistant.controlState().activeThreadID
        let published = try XCTUnwrap(assistant.replaceTodosFromControl([
            ChatTodo(id: "build", text: "Build the app"),
            ChatTodo(id: "test", text: "Run focused tests"),
            ChatTodo(id: "review", text: "Review the result"),
        ]))

        XCTAssertEqual(published.map(\.id), ["build", "test", "review"])
        XCTAssertEqual(panel.shadcnTodosForTesting.map(\.id), published.map(\.id))

        let mutation = try XCTUnwrap(assistant.updateTodosFromControl(
            all: true, status: .done))
        XCTAssertTrue(mutation.changed)
        XCTAssertTrue(mutation.matched)
        XCTAssertEqual(mutation.todos.map(\.status), [.done, .done, .done])
        XCTAssertEqual(panel.shadcnTodosForTesting.map(\.status), [.done, .done, .done])
        let idempotent = try XCTUnwrap(assistant.updateTodosFromControl(
            todoID: "build", status: .done))
        XCTAssertFalse(idempotent.changed)
        XCTAssertTrue(idempotent.matched)

        assistant.startNewChat()
        XCTAssertEqual(assistant.todosFromControl(), [])
        XCTAssertTrue(assistant.selectThreadFromControl(firstThreadID))
        XCTAssertEqual(assistant.todosFromControl()?.map(\.status), [.done, .done, .done])
    }

    @MainActor
    func testComposerAddTodoPersistsInThreadStateAndProviderContext() throws {
        let started = expectation(description: "provider received plan")
        var providerUser = ""
        let assistant = PetAssistant(
            config: AppConfig(), availableChoices: [.auto],
            backendRunner: { _, _, user, _, _, _, _, done in
                providerUser = user
                started.fulfill()
                done(.text("ok"))
            })
        let panel = assistant.makeSidebarPanelView()

        panel.addShadcnTodoForTesting("Check the release")
        XCTAssertEqual(assistant.todosFromControl()?.map(\.text), ["Check the release"])

        panel.submitForTesting("continue")
        wait(for: [started], timeout: 2)
        XCTAssertTrue(providerUser.contains("--- visible Chat plan ---"))
        XCTAssertTrue(providerUser.contains("content=Check the release"))
    }

    @MainActor
    func testTodoWriteInputPublishesTheNativeClaudePlan() async throws {
        let assistant = PetAssistant(config: AppConfig(), availableChoices: [.auto])
        let threadID = assistant.controlState().activeThreadID
        let conversationID = threadID + "#epoch=1"
        let input = #"{"todos":[{"content":"Inspect","status":"completed"},{"content":"Fix","status":"in_progress"},{"content":"Test","status":"pending"}]}"#

        assistant.handleObservedChatToolForTesting(AssistantToolEvent(
            id: "todo-write", name: "TodoWrite", state: .running, input: input),
            conversationID: conversationID)
        assistant.handleObservedChatToolForTesting(AssistantToolEvent(
            id: "todo-write", name: "TodoWrite", state: .completed),
            conversationID: conversationID)
        try await waitForTodoCount(3, in: assistant)
        let todos = try XCTUnwrap(assistant.todosFromControl())
        XCTAssertEqual(todos.map(\.text), ["Inspect", "Fix", "Test"])
        XCTAssertEqual(todos.map(\.status), [.done, .pending, .notStarted])
    }

    @MainActor
    func testNativeTodoWriteOnlyPublishesAfterSuccessfulCompletion() async throws {
        let assistant = PetAssistant(config: AppConfig(), availableChoices: [.auto])
        let threadID = assistant.controlState().activeThreadID
        let conversationID = threadID + "#epoch=1"
        let input = #"{"todos":[{"content":"Ship","status":"completed"}]}"#

        assistant.handleObservedChatToolForTesting(AssistantToolEvent(
            id: "failed", name: "TodoWrite", state: .running, input: input),
            conversationID: conversationID)
        XCTAssertEqual(assistant.todosFromControl(), [])
        assistant.handleObservedChatToolForTesting(AssistantToolEvent(
            id: "failed", name: "TodoWrite", state: .failed,
            errorText: "provider rejected update"),
            conversationID: conversationID)
        XCTAssertEqual(assistant.todosFromControl(), [])

        assistant.handleObservedChatToolForTesting(AssistantToolEvent(
            id: "success", name: "TodoWrite", state: .running, input: input),
            conversationID: conversationID)
        XCTAssertEqual(assistant.todosFromControl(), [])
        assistant.handleObservedChatToolForTesting(AssistantToolEvent(
            id: "success", name: "TodoWrite", state: .completed),
            conversationID: conversationID)
        try await waitForTodoCount(1, in: assistant)
        XCTAssertEqual(assistant.todosFromControl()?.map(\.text), ["Ship"])
        XCTAssertEqual(assistant.todosFromControl()?.map(\.status), [.done])
    }

    @MainActor
    func testToolLoggingUsesThreadIdentityAndDeduplicatesTerminalEvents() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("chat-tool-log-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ConversationQualityLog(directoryURL: directory)
        let assistant = PetAssistant(
            config: AppConfig(), availableChoices: [.auto],
            conversationQualityLog: log)
        let threadID = assistant.controlState().activeThreadID
        let conversationID = AgentConversationIdentity.transportID(
            threadID: try XCTUnwrap(UUID(uuidString: threadID)),
            agentID: "claude", epoch: 3)
        let running = AssistantToolEvent(
            id: "same-call", name: "Read", state: .running,
            input: #"{"file_path":"README.md"}"#)
        let completed = AssistantToolEvent(
            id: "same-call", name: "Read", state: .completed, output: "ok")

        assistant.handleObservedChatToolForTesting(
            running, conversationID: conversationID)
        assistant.handleObservedChatToolForTesting(
            completed, conversationID: conversationID)
        assistant.handleObservedChatToolForTesting(
            completed, conversationID: conversationID)
        for _ in 0..<100 where log.summary().toolCallCount != 1 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(log.summary().toolCallCount, 1)

        let text = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "jsonl" }
            .map { try String(contentsOf: $0, encoding: .utf8) }
            .joined(separator: "\n")
        XCTAssertTrue(text.contains("\"conversationID\":\"\(threadID)\""))
        XCTAssertFalse(text.contains(conversationID))
    }

    @MainActor
    private func waitForTodoCount(
        _ count: Int, in assistant: PetAssistant
    ) async throws {
        for _ in 0..<100 {
            if assistant.todosFromControl()?.count == count { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for \(count) mirrored todos")
    }
}
