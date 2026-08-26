# Task Icon Feature — Add Messages to Todo List

## Overview
Added an easy way to create/offset tasks from the chat composer. Users can now:

1. **Add current message as a todo** — Click the checkmark icon next to submit button
2. **Convert queued messages to todos** — Right-click queued message → "Add to todo list"

## Implementation

### Changes Made

#### 1. `ShadcnAssistantHost.swift`
Added `addTodo(_ text: String)` method to `AssistantRunPresentationState`:
- Takes the input text and creates a new `ChatTodo` item
- Automatically expands the todo drawer
- Trims whitespace and validates non-empty input
- Fires `onTodoChanged` callback so host can persist

```swift
func addTodo(_ text: String) {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    let todo = ChatTodo(
        id: "todo-\(UUID().uuidString)",
        text: text.trimmingCharacters(in: .whitespacesAndNewlines),
        status: .notStarted)
    todos.append(todo)
    todosExpanded = true
    onTodoChanged?(todo)
}
```

#### 2. `ShadcnTitermAssistantPanel.swift`

**A. Added TASK icon button in composer tools (line ~813)**
- Uses `ShadcnIcon.checkCircle` icon
- Disabled when input is empty
- Tooltip: "Add current message to todo list"
- Positioned right before the "Add selected agent" button

**B. Added queue message action (line ~498)**
- "Add to todo list" option in queued message popup menu
- Separated from "Send now"/"Handoff" actions with a divider
- Allows converting pending prompts to todos

**C. Added helper method (line ~893)**
```swift
private func addCurrentInputToTodos() {
    runState.addTodo(model.input)
}
```

## User Experience

### From Composer
```
[Chat input field]
  ┌─────────────────────────────────┐
  │  ⚙  Model  📊  Permissions  ✓  ➕ │ ← checkmark = Add to todo
  └─────────────────────────────────┘
```

When clicked:
1. Current text is added to todo drawer
2. Drawer automatically expands to show the new item
3. Item starts in "Not started" state (can be clicked to advance)
4. Input field remains open for next message

### From Queued Messages
```
Queue:
  ○ "Fix the login bug"  ↑   ✕
         ↑ = Send now / Handoff / Add to todo list
```

Right-click menu includes:
- **Send now** — execute immediately
- **Handoff** — reassign to another agent
- **Add to todo list** — convert to a task

## Integration Points

1. **ChatTodo model** — Reuses existing todo structure
2. **onTodoChanged callback** — Host is notified when items are added/changed
3. **Todo drawer** — Automatically expands when items are added
4. **Roster assignment** — New todos start unassigned; user can cycle status to assign

## Testing

### Manual Test Plan

**Test 1: Add from Composer**
```
1. Type "Fix the login bug" in chat input
2. Click the checkmark icon (should be enabled)
3. Expected: Todo drawer expands, shows "Fix the login bug" as "Not started"
4. Composer input remains for next message
```

**Test 2: Add from Queue**
```
1. Queue a message: "Research Claude pricing"
2. Click the ↑ (up arrow) on the queued row
3. Select "Add to todo list"
4. Expected: Todo drawer shows new item, queued message remains
```

**Test 3: Empty Input Disables Icon**
```
1. Composer is empty
2. Expected: Checkmark icon is disabled (grayed out)
3. Type a space, delete it
4. Expected: Icon stays disabled
```

**Test 4: Todo Lifecycle**
```
1. Add "Research API docs" from composer
2. Drawer expands, item shows as "Not started"
3. Click item: cycles to "Pending", assigns to least-busy agent
4. Click again: cycles to "Done" (shows checkmark)
5. Click again: cycles back to "Not started"
```

## Technical Notes

- **ID Generation**: UUIDs ensure no collisions when adding multiple todos rapidly
- **State Persistence**: `onTodoChanged` callback handles delivery to MCP tool; storage is host's responsibility
- **Empty Check**: Trimmed before adding, so "   " won't create a blank task
- **Auto-expand**: Drawer opens when user adds a task (better discoverability than silent add)
- **Reuses Existing**: `ChatTodo` model, drawer UI, and assignment logic are unchanged

## Future Enhancements

Possible next steps (not implemented):
- **Quick assign on add** — "Create and assign to @opus" button variant
- **Template library** — Save/reuse common task patterns
- **Bulk convert** — "Add all queued messages to todo list" option
- **Keyboard shortcut** — Cmd+Shift+T to add current input as todo
- **Inline editing** — Edit task text directly in queue before converting

## Backwards Compatibility

✅ Fully backwards compatible
- No changes to todo data model
- No changes to drawer UI
- No changes to MCP tool schema
- Existing todos render unchanged

## Files Changed

- `Sources/InfinittyKit/ShadcnAssistantHost.swift` — Added `addTodo()` method
- `Sources/InfinittyKit/ShadcnTitermAssistantPanel.swift` — Added button + menu option + helper
