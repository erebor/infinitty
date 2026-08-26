# Phase 2: Voice Integration — Usage Guide

## What's Implemented

✅ **VoiceController.swift** (280 lines) — Core voice state machine
- OpenAI Realtime + Grok voice 2 support
- Ephemeral session key handling
- Transcript streaming
- Tool call routing
- Audio stream management

✅ **realtime-session.ts** (180 lines) — Server-side session minting
- `/api/realtime/session` POST endpoint
- Secure ephemeral key generation
- Support for both OpenAI and xAI (Grok)
- Configurable models/voices

✅ **FloatingCursorToolHandler.swift** (270 lines) — Voice → Cursor bridge
- Tool dispatch system
- 6 core tools: `point_at`, `annotate_screen`, `list_panes`, `get_context`, `schedule_work`, `execute_command`
- Graceful error handling
- App integration callbacks

**Total Phase 2: ~730 lines of new code**

---

## Architecture: Voice → Cursor → Action

```
User speaks:
  "Point at the login button"
       ↓
OpenAI Realtime receives audio
       ↓
Model calls tool: point_at(target: "login button")
       ↓
FloatingCursorToolHandler.point_at() is invoked
       ↓
ElementDetector finds "login button" on screen
       ↓
Floating cursor flies to button location
       ↓
Voice model continues responding (hears cursor movement)
       ↓
User sees cursor pointing + understands what voice is referring to
```

---

## How to Use It

### 1. Set Up Environment Variables

```bash
# In your .env or shell environment:
export OPENAI_API_KEY="sk-..."
export XAI_API_KEY="xai-..."  # Optional, for Grok voice 2
```

### 2. Start Voice Session (in App.swift or wherever)

```swift
let voiceController = VoiceController()

// Set provider (default is OpenAI)
voiceController.voiceProvider = .openai

// Listen for state changes
voiceController.onStateChange = { state in
  print("Voice state:", state)
}

// Listen for transcripts
voiceController.onTranscript = { turn in
  print("\(turn.role): \(turn.text)")
}

// Listen for tool events
voiceController.onToolEvent = { event in
  print("Tool \(event.name): \(event.phase)")
}

// Start listening
try await voiceController.startSession()
```

### 3. Wire Up Tool Handlers

```swift
let handler = FloatingCursorToolHandler(cursorManager: FloatingCursorManager.shared)

// Connect callbacks
handler.onScheduleWork = { agent, work in
  // TODO: Call your agent scheduler
  print("Schedule \(work) for \(agent)")
}

handler.onExecuteCommand = { command in
  // TODO: Execute in active terminal pane
  print("Execute: \(command)")
}

handler.onGetContext = {
  // Return current app state
  return VoiceContextSnapshot(
    activePane: "Terminal 1",
    visiblePanes: ["Terminal 1", "Browser", "Editor"],
    selectedText: nil,
    recentTerminalOutput: "$ npm test\nPassed: 42 tests",
    timestamp: Date()
  )
}

// When voice model calls a tool:
let result = try await handler.dispatchTool(name: toolName, args: toolArgs)
```

### 4. Connect Voice to Floating Cursor

```swift
let cursor = FloatingCursorManager.shared.userCursor

// When voice state changes, update cursor
voiceController.onStateChange = { state in
  cursor.updateVoiceState(state)
}

// Voice can now see the cursor responding
```

---

## Tool Reference

### `point_at(target: String, caption?: String)`

Fly cursor to a UI element.

```swift
// Voice: "Point at the error message"
handler.point_at([
  "target": "error message",
  "caption": "This is the bug"
])
```

**Result:** Cursor animates to element location, displays caption for 5s.

---

### `annotate_screen(shape: String, target: String)`

Draw a shape around an element.

```swift
// Voice: "Circle the submit button"
handler.annotate_screen([
  "shape": "circle",
  "target": "submit button"
])
```

**Valid shapes:** `circle`, `rectangle`, `line`

**Result:** Drawn annotation auto-fades after 4s.

---

### `list_panes()`

Get list of open panes/tabs.

```swift
// Voice: "What panes are open?"
let result = handler.list_panes([:])
// Returns: "Open panes: Terminal 1, Browser, Editor. Currently viewing: Terminal 1"
```

---

### `get_context()`

Get current app state (active pane, selected text, terminal output).

```swift
// Voice: "What's on screen?"
let result = handler.get_context([:])
// Returns full context snapshot as readable text
```

---

### `schedule_work(agent: String, work: String)`

Assign work to an agent.

```swift
// Voice: "Have Claude debug this"
handler.schedule_work([
  "agent": "claude",
  "work": "Debug the login failure"
])
```

**Result:** Work is queued for agent.

---

### `execute_command(command: String)`

Run terminal command.

```swift
// Voice: "Run the tests"
handler.execute_command([
  "command": "npm test"
])
```

**Result:** Command executes in active terminal pane.

---

## Server Endpoint Setup

### Express/Node.js Example

```typescript
import express from 'express'
import realtimeRouter from './routes/realtime-session'

const app = express()
app.use(express.json())

// Register the voice endpoint
app.use('/api', realtimeRouter)

app.listen(3000, () => {
  console.log('Voice server running on :3000')
})
```

### Request Examples

**OpenAI Realtime:**
```bash
curl -X POST http://localhost:3000/api/realtime/session \
  -H "Content-Type: application/json" \
  -d '{
    "provider": "openai",
    "model": "gpt-realtime-2.1-mini"
  }'
```

**Grok Voice 2:**
```bash
curl -X POST http://localhost:3000/api/realtime/session \
  -H "Content-Type: application/json" \
  -d '{
    "provider": "xai",
    "model": "grok-voice-2",
    "voice": "eve"
  }'
```

---

## Lifecycle Example

```swift
// 1. Initialize
let voiceController = VoiceController()
let toolHandler = FloatingCursorToolHandler()
let cursor = FloatingCursorManager.shared.userCursor

// 2. Wire everything together
voiceController.onStateChange = { state in
  cursor.updateVoiceState(state)
  updateUIIndicators(state)
}

voiceController.onTranscript = { turn in
  addToTranscriptView(turn)
}

// 3. Set up tool callbacks
toolHandler.onScheduleWork = { agent, work in
  scheduleWork(for: agent, with: work)
}

// 4. Start
try await voiceController.startSession()

// 5. Model is now listening and can call tools
// User: "Point at the login button"
// → Model calls point_at("login button")
// → Cursor flies to button
// → User hears: "I found the login button. It's right here."

// 6. Stop when done
voiceController.stopSession()
```

---

## Voice Model System Instructions

The voice controller sends these instructions to the model:

```
You are a voice assistant integrated into the Infinitty terminal application.
You have access to tools to:
- Point the cursor at UI elements ("point at the login button")
- Draw annotations (circles, rectangles) to highlight things
- Detect and describe what's on screen
- Schedule and manage work for agents
- Execute terminal commands
- Navigate between panes

Be direct and concise. Speak in short sentences. Use tools actively — when the user
mentions a UI element, point at it. When they ask about something visual, describe it.
```

The model learns from these system instructions to:
- Proactively use `point_at` when explaining UI elements
- Use `annotate_screen` to highlight important information
- Call `get_context` when needing to understand current state
- Call `schedule_work` when user asks to delegate tasks

---

## Integration Checklist

- [ ] Add `VoiceController.swift` to Xcode project
- [ ] Add `FloatingCursorToolHandler.swift` to Xcode project
- [ ] Set up Express server with `realtime-session.ts` route
- [ ] Configure `OPENAI_API_KEY` and `XAI_API_KEY` env vars
- [ ] Import VoiceController in App.swift
- [ ] Wire up tool handlers to your app logic
- [ ] Test with voice: "What panes are open?"
- [ ] Test cursor pointing: "Point at the terminal"
- [ ] Test annotations: "Circle the error message"

---

## Testing Phase 2

### Test 1: Voice Session Creation

```swift
let vc = VoiceController()
try await vc.startSession()  // Should print: "[Voice] OpenAI Realtime session acquired"
vc.stopSession()
```

### Test 2: Cursor Responds to Voice State

```swift
let cursor = FloatingCursorManager.shared.userCursor
let vc = VoiceController()

vc.onStateChange = { state in
  print("Cursor voice state:", state)
  // Should see: .listening, .processing, .idle
}

try await vc.startSession()
```

### Test 3: Tool Dispatch

```swift
let handler = FloatingCursorToolHandler()
handler.onGetContext = { VoiceContextSnapshot(...) }

let result = try await handler.dispatchTool(
  name: "list_panes",
  args: [:]
)
print(result)  // Should print list of panes
```

---

## Common Issues & Fixes

**"OPENAI_API_KEY not configured"**
- Set environment variable: `export OPENAI_API_KEY="sk-..."`
- Restart app to pick up new env

**"Session creation failed"**
- Check internet connection to api.openai.com
- Verify API key is valid
- Check server logs for HTTP status

**"No ephemeral key in response"**
- OpenAI API changed response format?
- Log the raw response in `realtime-session.ts`
- Compare against OpenAI docs: https://platform.openai.com/docs/guides/realtime

**Cursor doesn't appear when voice is listening**
- Verify `voiceController.onStateChange` callback is wired up
- Check that cursor's `updateVoiceState()` is called
- Inspect `FloatingCursorView.swift` for voice indicator rendering

**Tool handler not called**
- Log the tool call in VoiceController
- Verify tool name matches exactly (case-sensitive)
- Check `dispatchTool()` is invoked from voice event handler

---

## Next Steps (Phase 3)

- [ ] **ElementDetector** — Implement smart element matching
  - Parse on-screen buttons, text fields, error messages
  - Handle different pane types (terminal, browser, code editor)
  - Extract text from NSAttributedString layers

- [ ] **ContextBuilder** — Improve context snapshots
  - Capture selected text in active pane
  - Get recent terminal output
  - Extract code context from editor pane

- [ ] **Rail/Dashboard** — Agent management UI
  - Show running agents
  - Display work queue
  - Real-time transcript in sidebar

- [ ] **Advanced Voice Features**
  - Voice-driven pane switching
  - Code completion via voice
  - Multi-turn agent conversations

---

## File Locations

```
Sources/InfinittyKit/
├── VoiceController.swift
├── FloatingCursorToolHandler.swift
├── ElementDetector.swift (Phase 3)
└── CursorContextBuilder.swift (Phase 3)

Sources/Server/routes/
└── realtime-session.ts
```

---

## Architecture Notes

**Why ephemeral keys?**
- The server holds the long-lived API key (secure)
- Client gets a short-lived ephemeral key for this session only
- Even if compromised, attacker can only use voice for 1 hour

**Why separate OpenAI and Grok paths?**
- OpenAI uses WebRTC (peer connection) + SDP exchange
- Grok uses WebSocket (simpler, but requires relay)
- User can toggle between them in settings

**Why tool handlers on Swift side?**
- Tools execute in-app (cursor, panes, agents)
- Only the model logic (decision-making) runs server-side
- Lower latency, more secure, app-native feel
