# Process Isolation & Persistence Architecture

## Problem Statement
- App hung for 5+ minutes when Claude process became unresponsive during a Workflow operation
- UI froze (all chats/panels unresponsive) during the hang
- Timeout was 300s (5 minutes) — too long before failure was detected
- App required complete restart

## Discovery: Isolation Architecture EXISTS but Needs Verification
The codebase ALREADY has the infrastructure for process isolation:
- Each chat thread gets a unique `conversationID` (threadID + epoch)
- `PetAssistant.ask()` receives and passes this ID through the call chain
- `ClaudeBridge.turn()` accepts `conversationID: String?` parameter
- If conversationID is provided → creates child bridge; if nil → uses shared bridge

**But:** The actual logs don't show clear evidence of child bridges being used. Need to verify this is working by running with the new logging added.

## Root Cause (Suspected)
During Workflow tool call at +15.7s:
- Something in the Workflow execution was waiting on the Claude process
- Turn completed at +81.3s but underlying process continued running
- Process stayed unresponsive for 300+ more seconds (until timeout fired)

## Solution: Multi-Process Isolation + Persistence

### Phase 1: Process Isolation (CRITICAL)
Each chat panel must have its own isolated Claude process via `conversationID`.

**Architecture already supports this:**
```swift
// ClaudeBridge.turn() line 181:
if let conversationID {
    return try await conversationBridgeForTurn(for: conversationID)
        .turnLocally(...)  // ← Creates separate child bridge
}
```

**What needs to happen:**
1. Every `ChatThread` must have a unique `conversationID`
   - Format: `"thread-\(threadUUID)-epoch-\(epoch)"`
   - Incremented when thread backend resets
   - Persisted with thread state

2. Every `.askAI()` call MUST pass the thread's `conversationID`
   - Audit all `PetAssistant.askAI()` callsites
   - Verify `conversationID` parameter is not nil
   - Trace where conversation ID is generated

3. **Benefit:** If one panel's Claude hangs:
   - Only that panel times out (60s instead of 300s)
   - Other panels use independent bridges
   - App remains responsive

### Phase 2: Conversation Persistence
Save thread state periodically so crashes don't lose work.

**Per-thread state to persist:**
```
- threadID (UUID)
- title (String)
- messages: [AssistantChatMessage]
- backendSessionSignature (String?)
- backendEpoch (Int)
- needsBackendBootstrap (Bool)
- lastSelectedEffort (String)
- conversationID (derived from threadID + epoch)
- generation (Int) — invalidates mid-flight requests on crash
```

**Storage:**
- Write to `~/.infinitty/threads/{threadUUID}.json` after each message
- Load on app startup
- Purge old threads older than 30 days

**Recovery:**
- If thread.generation doesn't match in-flight request → discard response
- If backendEpoch differs → mark needsBackendBootstrap true
- On next ask, visible transcript seeds a fresh turn

### Phase 3: Tab & Pane Recovery
Remember which panels were open and restore layout.

**State to persist:**
- Open tabs (which sessions/windows)
- Active thread per tab
- Pane layout (splits, sizes, positions)
- Last focused pane

**Recovery on app start:**
- Restore pane tree structure
- Recreate panels with persisted thread IDs
- Load thread messages from storage
- Panels are ready to continue

## Implementation Roadmap

### 1. Audit: Find all askAI() calls
```bash
grep -rn "PetAssistant.askAI\|\.askAI(" Sources/InfinittyKit \
  | grep -v "^[^:]*:[^:]*:.*conversationID:"
```
Check if `conversationID` is being passed.

### 2. Fix: Ensure conversation ID is always set
- Modify PetAssistant to generate conversationID per thread
- Pass it through the ask() chain
- Verify ClaudeBridge receives it (non-nil)

### 3. Verify: Add logging
- Log conversationID when turn starts: `ClaudeBridge.spawn model=X conv=Y`
- Verify separate logs for each panel
- Confirm no two panels share a conversationID

### 4. Persistence: Add storage layer
- Implement ThreadStateStore (reads/writes ~/.infinitty/threads/)
- Hook into PetAssistant to save after each message
- Load threads on app init

### 5. Recovery: UI restore
- Save/restore pane tree structure
- Recreate panels with their original thread IDs
- Tests: crash mid-turn, recover

## Testing

### Isolation test:
```
1. Open two chat panels
2. In panel A, ask something that takes 60+ seconds
3. Panel B should remain fully responsive
4. Panel A should timeout at 60s, show error
5. Panel B should be unaffected
```

### Persistence test:
```
1. Open panel, ask question
2. Get partial response
3. Force-quit app
4. Restart app
5. Verify panel+thread recovered with history
6. Continue conversation
```

## Timeout Changes
- Changed `defaultInactivitySeconds`: 300s → 60s
- Rationale: Isolated processes mean one hung bridge doesn't freeze everything
- If legitimate operations need longer, use per-turn override

## Success Criteria
- ✅ Each panel has unique Claude process (conversationID isolation)
- ✅ One hung panel doesn't freeze others
- ✅ Timeout to failure is 60s max, not 5+ minutes
- ✅ Thread state persists across app crash
- ✅ Panel layout recovers on restart
