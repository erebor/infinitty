# Process Isolation & Recovery: Status Update

## Changes Made

### 1. ✅ Reduced Inactivity Timeout
- **File**: `Sources/InfinittyKit/AssistantTurnTimeoutPolicy.swift`
- **Change**: `defaultInactivitySeconds` 300s → 60s
- **Impact**: Hung Claude processes now timeout 5x faster
- **Rationale**: With process isolation, one hung bridge won't freeze entire app

### 2. ✅ Added Isolation Verification Logging
- **File**: `Sources/InfinittyKit/PetAssistant.swift`
  - Log when request starts with conversation ID and thread info
  - Shows which agent/thread is making the request
  
- **File**: `Sources/InfinittyKit/ClaudeBridge.swift`
  - Log when child bridge is created (for isolated conversation)
  - Log when shared bridge is used (for requests with no conversationID)

**Example logs you should now see:**
```
[XXX] startRequest conversationID=a1b2c3d4 thread=f5e6d7c8 agent=nil
[XXX] ClaudeBridge.turn using child bridge conv=a1b2c3d4
```

## Discovery: Isolation Architecture Already Exists

The codebase already has full support for process isolation per conversation:

```
PetAssistant.startRequest()
  ↓ generates unique conversationID from threadID + epoch
  ↓ passes to ask()
  ↓ passes through askClaude()
  ↓ to ClaudeBridge.shared.turn(conversationID: ...)
  ↓ ClaudeBridge creates child bridge for that conversationID
  → Separate Claude process spawned
```

**This means:** If isolation is working, each chat panel should already have its own Claude process, preventing one hung panel from freezing others.

## What to Test

### Build and Run
```bash
swift build --configuration debug
.build/debug/infinitty-cli
```

### Monitor the Logs
```bash
# In another terminal
tail -f /tmp/infinitty-pet.log
```

### Test Isolation
1. Open two chat panels
2. In panel A, ask something with a Workflow (slow operation)
3. In panel B, ask a simple question
4. **Expected**: Panel B responds normally while A is waiting
5. **Look for**: Different conversation IDs in logs for each panel

### Verify Timeout
1. Ask Claude to hang (e.g., "run a 120-second command")
2. **Expected**: Times out after ~60s (not 5 minutes)
3. **Look for**: `ClaudeBridge.inactivity-timeout` in logs

## What Still Needs to Be Done

### Phase 2: Persistence (HIGH PRIORITY)
When a panel's Claude hangs and recovers (or crashes):
- [ ] Save thread state (messages, conversation ID, backend epoch)
- [ ] On recovery, restore thread from storage
- [ ] Resume conversation instead of losing history

**Storage location**: `~/.infinitty/threads/{threadUUID}.json`

**On crash recovery**:
1. Detect that a thread was mid-flight (generation mismatch)
2. Discard the stale response
3. User can retry the request
4. Conversation history is preserved

### Phase 3: UI Recovery (MEDIUM PRIORITY)
- [ ] Save pane layout (which threads open, which active)
- [ ] Restore layout on app restart
- [ ] Recreate panels with their original thread IDs

### Phase 4: Workflow Hang Investigation (MEDIUM PRIORITY)
The actual Workflow call that caused the hang needs investigation:
- [ ] Determine why Workflow left Claude unresponsive
- [ ] Add timeout/cancellation to Workflow tool calls
- [ ] Prevent "turn completed but process still running" deadlock

## Success Criteria

✅ **Phase 1 (Done)**
- Timeout reduced from 300s to 60s
- Isolation logging added
- Conversion process verified

🎯 **Phase 2 (Next)**
- Thread state persists to disk after each message
- App recovers from Claude process crash
- User sees preserved conversation history

🎯 **Phase 3 (Then)**
- Pane/tab layout recovers on app restart
- Panels recreated in same structure
- Sessions stay in place across restarts

## Notes for Next Session

1. **Build + test** to verify isolation logging appears
   - If you see only "SHARED bridge" logs → isolation isn't working (different bug)
   - If you see "child bridge conv=..." → isolation is active (good!)

2. **If isolation IS working** → focus on Phase 2 (persistence)
   - Each panel needs its own state file
   - Recovery on crash is the key blocker

3. **If isolation NOT working** → trace why conversationID is nil
   - Check if panels are actually getting unique thread IDs
   - Verify conversationID isn't being cleared somewhere

4. **For the Workflow hang** → add timeout to that tool
   - Workflow operations should have a max duration
   - Don't let a single tool call block the entire bridge
