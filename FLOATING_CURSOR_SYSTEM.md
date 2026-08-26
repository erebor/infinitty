# Floating Cursor System: Unified Intelligent Terminal Architecture

**Vision:** Merge open-clicky's visual intelligence layer (floating cursor, annotations, voice control) with titerm's agent orchestration to create a hybrid system that combines the best of both.

---

## 1. Architecture Overview

```
┌─────────────────────────────────────────────────────────────┐
│                     Infinitty/titerm App                    │
├─────────────────────────────────────────────────────────────┤
│  ┌──────────────────────────────────────────────────────┐   │
│  │         Voice Layer (OpenAI Realtime + Grok)        │   │
│  │  - Bi-directional audio (mic → model, model → audio)│   │
│  │  - Tool calling to agents                           │   │
│  │  - Transcription visible in UI                      │   │
│  └──────────────────────────────────────────────────────┘   │
│  ┌──────────────────────────────────────────────────────┐   │
│  │         Floating Cursor Layer                        │   │
│  │  ┌──────────────────────────────────────────────┐   │   │
│  │  │ Mouse Tracking + Avatar Rendering            │   │   │
│  │  │  - Triangle cursor (scalable, colorizable)   │   │   │
│  │  │  - Follows pointer in real-time              │   │   │
│  │  │  - Animation states (idle, pointing, flying) │   │   │
│  │  └──────────────────────────────────────────────┘   │   │
│  │  ┌──────────────────────────────────────────────┐   │   │
│  │  │ Element Detection + Capture                  │   │   │
│  │  │  - Hover detection (text, UI, panes)        │   │   │
│  │  │  - Window/element snapshots                 │   │   │
│  │  │  - Context extraction (code, terminal text) │   │   │
│  │  └──────────────────────────────────────────────┘   │   │
│  │  ┌──────────────────────────────────────────────┐   │   │
│  │  │ Annotations & Visual Guidance                │   │   │
│  │  │  - Circles, rectangles, scribbles           │   │   │
│  │  │  - Captions & callouts                      │   │   │
│  │  │  - Glow effects, trails                     │   │   │
│  │  └──────────────────────────────────────────────┘   │   │
│  └──────────────────────────────────────────────────────┘   │
│  ┌──────────────────────────────────────────────────────┐   │
│  │    Agent Integration & Orchestration Layer         │   │
│  │  - Voice command → tool dispatch                   │   │
│  │  - Multi-agent coordination                        │   │
│  │  - Work scheduling & assignment                    │   │
│  │  - Cursor pointing for agent context               │   │
│  └──────────────────────────────────────────────────────┘   │
│  ┌──────────────────────────────────────────────────────┐   │
│  │    "Rail" / Control Panel (Floating or Docked)     │   │
│  │  - Agent dashboard                                  │   │
│  │  - Work queue visualization                         │   │
│  │  - Voice indicator + transcript                    │   │
│  │  - Quick actions                                    │   │
│  └──────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────┘
```

---

## 2. Phase 1: Foundation (Week 1-2)

### 2.1 Floating Cursor System Core

**Files to create:**
- `Sources/InfinittyKit/FloatingCursor.swift` — Core state & animation
- `Sources/InfinittyKit/FloatingCursorView.swift` — Rendering layer
- `Sources/InfinittyKit/CursorMouseTracker.swift` — Mouse position tracking

**Key Components:**

#### FloatingCursor.swift
```swift
@MainActor
final class FloatingCursor: NSObject, ObservableObject, Identifiable {
  enum AnimationState {
    case idle, pointing, flying, detecting
  }
  
  let id = "user-cursor"  // Single system cursor
  @Published var position: CGPoint = .zero
  @Published var isVisible: Bool = true
  @Published var animationState: AnimationState = .idle
  @Published var scale: CGFloat = 1.0
  @Published var rotation: CGFloat = 0
  
  // Voice state integration
  @Published var voiceState: VoiceStatus = .idle
  @Published var voiceActivity: String?
  
  // Detected element info
  @Published var hoveredElement: DetectedElement?
  @Published var captureContext: CursorCapture?
  
  func flyTo(_ target: CGPoint, duration: TimeInterval, completion: @escaping () -> Void)
  func pointAt(_ location: CGPoint, with note: String? = nil)
  func annotate(with shape: AnnotationShape)
}

struct DetectedElement {
  let type: ElementType  // .text, .button, .pane, .code
  let bounds: NSRect
  let content: String
  let context: String?
}

struct CursorCapture {
  let element: DetectedElement
  let screenshot: NSImage
  let timestamp: Date
}

enum AnnotationShape {
  case circle(center: CGPoint, radius: CGFloat)
  case rectangle(NSRect)
  case scribble([CGPoint])
  case line(from: CGPoint, to: CGPoint)
}
```

#### CursorMouseTracker.swift
```swift
@MainActor
final class CursorMouseTracker: NSObject {
  weak var cursor: FloatingCursor?
  weak var contentView: NSView?
  
  private var trackingArea: NSTrackingArea?
  
  // Poll system cursor position (60Hz) — mirrors open-clicky's approach
  func startTracking()
  func stopTracking()
  private func updatePosition()  // Called on timer
}
```

**Integration Points:**
- Hook into App.swift window setup to install cursor overlay
- Add to existing `AgentCursorOverlayView` layer (reuse the infrastructure)

---

### 2.2 Voice Integration Adapter

**File to create:**
- `Sources/InfinittyKit/VoiceController.swift` — Voice state machine + integration

**Goals:**
1. Port the realtime voice logic from ideation-canvas to Swift
2. Create server bridge `/api/realtime/session` endpoint
3. Connect voice events to cursor state updates

```swift
@MainActor
class VoiceController: NSObject, ObservableObject {
  @Published var status: VoiceStatus = .idle
  @Published var activity: String?
  @Published var transcript: VoiceTranscript?
  @Published var audioStreams: VoiceAudioStreams?
  
  var isListening: Bool { status == .listening }
  var isProcessing: Bool { status == .processing }
  
  // Start/stop realtime session
  func startSession(with agent: CanvasAgent) async throws
  func stopSession()
  
  // Voice provider selection
  var voiceProvider: VoiceProvider { get set }  // .openai or .xai
  
  // Feed tool events back to UI
  var onToolEvent: ((VoiceToolEvent) -> Void)?
}

enum VoiceProvider { case openai, xai }
enum VoiceStatus { case idle, connecting, listening, processing, stopped, error(String) }
```

**Server Integration:**
- Create `/api/realtime/session` POST endpoint (same as ideation-canvas)
- Support both OpenAI Realtime + Grok voice 2 (via xAI WebSocket)
- Mint ephemeral keys securely

---

## 3. Phase 2: Element Detection & Capture (Week 2-3)

### 3.1 UI Element Inspector

**File to create:**
- `Sources/InfinittyKit/ElementDetector.swift` — Hit-testing + context extraction

```swift
@MainActor
final class ElementDetector: NSObject {
  weak var appWindow: NSWindow?
  weak var cursor: FloatingCursor?
  
  // What's under the cursor right now?
  func detectElement(at position: CGPoint) -> DetectedElement?
  
  // Extract meaningful context from detected elements
  func captureContext(for element: DetectedElement) -> String
  
  // Screenshot just the element
  func captureSnapshot(of element: DetectedElement) -> NSImage?
}
```

**Detection Strategy:**
- **Terminal Panes:** Parse line under cursor from `Terminal.swift`
- **UI Elements:** Traverse `NSView` hierarchy for buttons, text fields, menus
- **Code/Text:** Extract from `CodeSearch` or visible text layers
- **Window Titles:** Grab pane names from tab bar

---

### 3.2 Context Builder for Voice

**File to create:**
- `Sources/InfinittyKit/CursorContextBuilder.swift`

```swift
struct CursorContext: Codable {
  let detectedElement: DetectedElement
  let nearbyElements: [DetectedElement]  // For context
  let windowState: WindowSnapshot
  let recentActions: [String]  // User action history
  
  func asJSON() -> String
  func summarize() -> String
}

// Sent to voice model so it understands what user is pointing at
struct WindowSnapshot: Codable {
  let title: String
  let visiblePanes: [PaneInfo]
  let focusedPane: String?
  
  struct PaneInfo: Codable {
    let id: String
    let type: String  // terminal, browser, code-editor
    let title: String
    let visible: Bool
  }
}
```

---

## 4. Phase 3: Visual Annotations & Guidance (Week 3-4)

### 4.1 Annotation Rendering

**File to create:**
- `Sources/InfinittyKit/AnnotationLayer.swift` — Canvas for shapes/scribbles

Port open-clicky's approach:
- Circles, rectangles, scribbles (from ideation-canvas model)
- Smooth drawing animation
- Color-coded per agent/context

**Integration:**
- Render as a separate NSView sublayer on top of `AgentCursorOverlayView`
- Share the same z-index management

---

### 4.2 Guidance Overlays

Reuse open-clicky patterns:
- **Active control glow** — highlight focused element
- **Fading trails** — show cursor path
- **Captions** — labels for shapes

---

## 5. Phase 4: "Rail" Control Panel (Week 4-5)

### 5.1 Floating Rail Design

**Options:**
1. **Inside titerm** — Integrated panel (docked or floating within app)
   - Pros: App-only, respects window management
   - Cons: Takes screen space

2. **System floating window** — Separate NSPanel (like open-clicky)
   - Pros: Always accessible, doesn't block main window
   - Cons: Must manage multi-window lifecycle

**Recommended:** Start with **docked rail inside titerm**, add floating variant later.

```swift
@MainActor
class CursorRailViewController: NSViewController {
  // Voice controls
  @IBOutlet var voiceButton: NSButton
  @IBOutlet var transcriptView: NSTextView
  
  // Agent dashboard
  @IBOutlet var agentsList: NSOutlineView  // Running agents
  @IBOutlet var taskQueue: NSOutlineView   // Scheduled work
  
  // Quick actions
  @IBOutlet var actionsView: NSStackView
  
  func updateVoiceState(_ state: VoiceStatus)
  func updateTranscript(_ turn: VoiceTranscriptTurn)
  func updateAgents(_ agents: [RunningAgent])
}

struct RunningAgent {
  let id: String
  let name: String
  let status: AgentStatus
  let tasks: [AgentTask]
  let cursorPointer: AgentCursor?  // Can still show cursors for agents
}
```

---

## 6. Phase 5: Voice → Cursor → Action Pipeline (Week 5-6)

### 6.1 Tool Dispatch Integration

Connect voice tool calls to cursor actions:

```swift
class FloatingCursorToolHandler {
  // Voice model calls these tools via realtime API
  
  func point_at(target: String) async throws -> String {
    // "point at the login button"
    // → detect button
    // → fly cursor there
    // → display caption
  }
  
  func show_context(element: String) async throws -> String {
    // "show me what's in the console"
    // → capture element
    // → send snapshot + text to voice model
  }
  
  func annotate_screen(shape: String, target: String) async throws -> String {
    // "circle the error message"
    // → detect error
    // → draw circle
    // → hold for duration
  }
  
  func schedule_agent(agent: String, work: String) async throws -> String {
    // "assign this to claude"
    // → lookup or spawn agent
    // → queue work
    // → return confirmation
  }
  
  func list_agents() async throws -> String
  func list_open_panes() async throws -> String
  func get_current_context() async throws -> String
}
```

**Server Endpoint:**
- `/api/realtime/session` routes tool calls through `FloatingCursorToolHandler`

---

## 7. Key Integration Points

### 7.1 Existing Code Reuse

| Component | From | Reuse Path |
|-----------|------|-----------|
| Agent cursors | `AgentCursor.swift` | Extend to support floating user cursor |
| Cursor overlay | `AgentCursorOverlayView` | Add floating layer + annotations |
| Voice/realtime | ideation-canvas | Port `realtimeVoice.ts` → Swift |
| Tool dispatch | ideation-canvas | Adapt `canvasAgentTools` pattern |
| Element detection | titerm existing | Leverage pane/terminal inspection |
| App control | `App.swift` | Extend with voice-driven UI actions |

### 7.2 New Server Endpoints

```
POST /api/realtime/session
  → Mint ephemeral OpenAI/xAI key, return WSUrl
  
WS /api/realtime/events
  → Bidirectional voice + tool dispatch
  
POST /api/cursor/detect
  → Query element at screen position
  
POST /api/cursor/capture
  → Screenshot element + context
  
GET /api/agents/list
  → Running agents (for voice queries)
  
POST /api/work/schedule
  → Queue work for agent
```

---

## 8. File Structure

```
Sources/InfinittyKit/
├── FloatingCursor.swift           [Core state machine]
├── FloatingCursorView.swift        [SwiftUI rendering]
├── FloatingCursorOverlay.swift     [NSView wrapper for overlay]
├── CursorMouseTracker.swift        [Position tracking]
├── ElementDetector.swift           [UI/terminal inspection]
├── CursorContextBuilder.swift      [Context extraction]
├── AnnotationLayer.swift           [Shape rendering]
├── VoiceController.swift           [Voice state + WebRTC]
├── FloatingCursorToolHandler.swift [Tool dispatch handler]
├── CursorRailViewController.swift  [Dashboard UI]
└── CursorAppIntegration.swift      [Hooks into App.swift]

Server Endpoints (Express/Node.js or Hono):
├── api/realtime/session.ts
├── api/realtime/events.ts
├── api/cursor/detect.ts
├── api/cursor/capture.ts
├── api/agents/list.ts
└── api/work/schedule.ts
```

---

## 9. Implementation Sequence

**Week 1:** Floating cursor + mouse tracking  
**Week 2:** Voice integration (audio I/O, realtime connection)  
**Week 3:** Element detection + context builder  
**Week 4:** Annotations + voice-driven pointing  
**Week 5:** Tool dispatch pipeline + rail UI  
**Week 6:** Polish, testing, edge cases  

---

## 10. Open Questions & Decisions

1. **Floating window or docked?** 
   - Start docked, add floating variant in Phase 4b

2. **Desktop vs. app-only cursor?**
   - System cursor follows desktop (hard in WebView)
   - App cursor follows within titerm window (feasible, mirrors open-clicky limitation)

3. **Multi-agent vs. single user cursor?**
   - Keep agent cursors (they point at things agents are working on)
   - Add single system cursor for user voice control
   - Both layers render together

4. **Voice provider strategy?**
   - OpenAI Realtime as primary (most stable)
   - Grok voice 2 as optional alternate (better cost for some use cases)
   - User toggles in settings

5. **Annotation persistence?**
   - Ephemeral (fade after 3-5s, like open-clicky)
   - Or persist until manually cleared?
   - → Start ephemeral for simplicity

---

## 11. References

- **open-clicky:** `/Users/jkneen/Documents/GitHub/openclickynative`
  - CursorAvatar.tsx — Triangle rendering
  - OverlayLayer.tsx — Mouse tracking + animation
  - realtimeVoice.ts — Voice integration pattern
  
- **ideation-canvas:** `/Users/jkneen/Documents/GitHub/ideation-canvas`
  - realtimeVoice.ts — Full OpenAI Realtime + Grok implementation
  - canvasAgentTools.ts — Tool definition pattern
  - app.ts — Server-side session minting
  
- **titerm/Infinitty:**
  - AgentCursor.swift — Existing cursor infrastructure
  - App.swift — Window/UI setup
  - Terminal.swift — Terminal pane management
  - ClaudeBridge.swift — Claude integration model

---

**Next Steps:**
1. ✅ You review this plan
2. ☐ Confirm phases & priorities
3. ☐ Start Phase 1 (FloatingCursor core + mouse tracking)
4. ☐ Set up server endpoints for voice
