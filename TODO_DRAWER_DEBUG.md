# TODO Drawer Debug & Fix Plan

## Current Status (Post-commit)
- Code: ✅ Compiled successfully (per @Opus's build report)
- Tests: ✅ All unit tests pass (ChatTodoTests.swift)
- Issue: "Drawer not appearing/expanding from under chat input"

## Root Cause Analysis

### The Design Choice (Line 142, ChatTodoDrawer.swift)
```swift
if !runState.todos.isEmpty {
    // Render drawer UI
}
```

**Effect:** Drawer is **completely invisible** until an agent publishes todos.

### Why This Happens
1. Drawer only renders when `runState.todos.count > 0`
2. No placeholder, empty state, or "add item" UI shown
3. Fresh chat has no todos initially
4. User sees: nothing (expectation: a "Plan" bar they can click)

---

## Three-Layer Issue Stack

### Layer 1: No Initial Visibility
**Problem:** User can't see the drawer exists on first open
**Current:** Silent, invisible component
**Expected:** Always-visible "Plan" bar (even if empty)

**Fix Needed:**
```swift
// Current: only render if todos exist
if !runState.todos.isEmpty {
    // render
}

// Better: always render the bar, hide the list when empty
VStack(spacing: 0) {
    summaryBar  // Always visible, shows "No plan yet" or "0/0"
    if runState.todosExpanded && !runState.todos.isEmpty {
        list
    }
}
```

### Layer 2: Layout Priority (May be causing visual bugs)
**Location:** ShadcnTitermAssistantPanel.swift, lines 75-108

The drawer sits between `queue`/`images` and `composer`:
```
transcript    (priority 0) ← fights for space
queue         (optional)   ← competes for space
imageChips    (optional)   ← competes for space
ChatTodoDrawer (priority 0) ← NO PRIORITY SPECIFIED
composer      (priority 1) ← protected size
```

**Risk:** If the drawer tries to expand (`todosExpanded=true`), it might be squeezed by transcript trying to fill available height.

**Fix:** Add layout priority:
```swift
ChatTodoDrawer(runState: runState, agents: rosterAliases)
    .layoutPriority(0.5)  // Between transcript (0) and composer (1)
```

### Layer 3: Expansion Animation Not Tested
**Status:** Code has animation (`.easeOut(duration: 0.16)`) but was never run.

The animation might:
- ✅ Work perfectly (most likely)
- ⚠️ Be too fast/slow to notice
- ⚠️ Get clipped by parent VStack
- ⚠️ Have rendering artifacts (SwiftUI layout surprises)

---

## How to Test (When Build Works)

### Test 1: Empty State
1. Open a new Chat pane
2. **Expected:** "Plan" bar visible above composer, shows "0/0"
3. **Current:** Nothing visible

### Test 2: Expansion
1. Add a todo via `infinitty_todos set` MCP command
2. Click "Plan" bar
3. **Expected:** Smooth slide-down, list appears below bar
4. **Current:** Unknown (needs run test)

### Test 3: Interaction
1. Click a todo item
2. **Expected:** Status cycles (not started → pending → done), assignee changes
3. Click expanded bar again
4. **Expected:** Smooth slide-up, list collapses

### Test 4: Layout Under Load
1. Open a Chat with many messages (200+)
2. Make Plan tall with 6 todos
3. Type in composer
4. **Expected:** Drawer stays docked above composer, no overlap
5. **Current:** Needs verification

---

## Fixes to Apply (Ranked by Priority)

### Priority 1: Always-Visible Bar (CRITICAL)
**File:** `Sources/InfinittyKit/ChatTodoDrawer.swift`
**Line:** 140-158
**Change:**
```swift
var body: some View {
    VStack(alignment: .leading, spacing: 0) {
        summaryBar  // Always render, even if todos is empty
        if runState.todosExpanded && !runState.todos.isEmpty {
            ShadcnSeparator()
            list
        }
    }
    .background(...)
    .shadcnBorder(...)
    .padding(...)
}
```

**Why:** Users can't interact with invisible UI. The bar needs to be always visible.

### Priority 2: Add Layout Priority (DEFENSIVE)
**File:** `Sources/InfinittyKit/ShadcnTitermAssistantPanel.swift`
**Line:** 92
**Change:**
```swift
ChatTodoDrawer(runState: runState, agents: rosterAliases)
    .layoutPriority(0.5)
```

**Why:** Prevents transcript from squeezing the drawer when expanding.

### Priority 3: Empty State Label (POLISH)
**File:** `Sources/InfinittyKit/ChatTodoDrawer.swift`
**Method:** `summaryBar`

When empty, show:
```swift
Text("Plan")
Text("—")  // Em-dash, not count
```

Instead of:
```swift
Text("Plan")
Text("0/0")
```

---

## Testing Without Build

### Verify Code Logic
✅ All unit tests pass:
```bash
swift test --filter ChatTodoTests 2>/dev/null | grep -E "testCase|Passed|Failed"
```

### Verify Layout Hierarchy
Check that drawer is positioned correctly in panel:
```bash
grep -A20 "ChatTodoDrawer" Sources/InfinittyKit/ShadcnTitermAssistantPanel.swift
```

### Verify State Management
Check that `todosExpanded` is properly published:
```bash
grep -B5 -A5 "todosExpanded" Sources/InfinittyKit/ShadcnAssistantHost.swift
```

---

## Next Steps

1. **Apply Priority 1 fix** → Always show the "Plan" bar
2. **Apply Priority 2 fix** → Protect from layout squeezing
3. **Re-build the app** → Test expansion animation and interaction
4. **Add empty-state test** → Verify bar is visible even with no todos

---

## Code References

- **Drawer UI:** `Sources/InfinittyKit/ChatTodoDrawer.swift` (251 lines)
- **State management:** `Sources/InfinittyKit/ShadcnAssistantHost.swift` (56-127)
- **Panel integration:** `Sources/InfinittyKit/ShadcnTitermAssistantPanel.swift` (92)
- **Tests:** `Tests/InfinittyKitTests/ChatTodoTests.swift` (162 lines, all pass)

