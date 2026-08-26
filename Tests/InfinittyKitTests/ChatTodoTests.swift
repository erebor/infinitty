import XCTest
@testable import InfinittyKit

final class ChatTodoTests: XCTestCase {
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
}
