# Phase 1: Floating Cursor — Usage Guide

## What's Implemented

✅ **FloatingCursor.swift** — Core state machine
- Position tracking (real-time)
- Animation states (idle, pointing, flying)
- Voice state integration hooks
- Annotation management (circles, rectangles, scribbles)
- Element detection storage

✅ **FloatingCursorView.swift** — Rendering layer (SwiftUI)
- Triangle cursor avatar (matches open-clicky)
- Voice indicators (waveform, spinner)
- Annotation shape rendering
- Caption bubbles
- Shadow/glow effects

✅ **CursorMouseTracker.swift** — Position polling (60Hz)
- CVDisplayLink-based tracking (smooth, efficient)
- Timer fallback for older macOS
- Screen-to-window coordinate conversion
- Handles multiple displays

✅ **FloatingCursorIntegration.swift** — Setup & wiring
- Window integration helper
- Voice state bridges (for Phase 2)
- Settings hooks (for future)
- Keyboard shortcut helpers

---

## How to Use It

### 1. Install in Your Window (App.swift)

Find where windows are created in `App.swift` (search for `NSWindow` or `windowDidLoad`):

```swift
// In your window setup code:
let window = NSWindow(...)
// ... configure window ...

// Add this line to install floating cursor:
FloatingCursorIntegration.installIn(window)

window.makeKeyAndOrderFront(nil)
```

### 2. Enable/Disable Programmatically

```swift
let manager = FloatingCursorManager.shared

// Enable cursor
manager.enable()

// Disable cursor
manager.disable()

// Toggle
manager.toggleVisibility()
```

### 3. Make Cursor Point At Things

```swift
let manager = FloatingCursorManager.shared
let cursor = manager.userCursor

// Fly to a location
cursor.flyTo(CGPoint(x: 400, y: 300), duration: 0.6) {
  print("Arrived!")
}

// Point at location with caption
cursor.pointAt(CGPoint(x: 400, y: 300), with: "Login button")

// Auto-hides after 5 seconds
```

### 4. Draw Annotations

```swift
let cursor = FloatingCursorManager.shared.userCursor

// Draw a circle
cursor.annotate(with: .circle(
  center: CGPoint(x: 400, y: 300),
  radius: 50,
  color: .systemBlue
))

// Draw a rectangle
cursor.annotate(with: .rectangle(
  NSRect(x: 350, y: 250, width: 100, height: 50),
  color: .systemRed
))

// Draw a scribble (freehand)
let points = [CGPoint(x: 10, y: 10), CGPoint(x: 20, y: 30), CGPoint(x: 40, y: 20)]
cursor.annotate(with: .scribble(points, color: .systemGreen))

// All auto-fade after 4 seconds
```

### 5. Update Voice State (Hook from Phase 2)

```swift
let cursor = FloatingCursorManager.shared.userCursor

// When voice starts
cursor.updateVoiceState(.listening, activity: "Listening...")

// When voice is processing a tool
cursor.updateVoiceState(.processing, activity: "Calling: point_at_button")

// When voice stops
cursor.updateVoiceState(.idle)
```

### 6. Customize Avatar

```swift
let cursor = FloatingCursorManager.shared.userCursor

// Change color
cursor.avatarColor = .systemBlue

// Scale up/down
cursor.avatarScale = 1.5

// Show a label
cursor.showLabel = true
cursor.label = "Claude"
```

---

## File Locations

```
Sources/InfinittyKit/
├── FloatingCursor.swift              [Core state]
├── FloatingCursorView.swift          [Rendering]
├── CursorMouseTracker.swift          [Position tracking]
├── FloatingCursorIntegration.swift   [Setup helpers]
```

---

## What Happens When You Run

1. **On app launch:**
   - `FloatingCursorIntegration.installIn(window)` is called
   - Overlay view is added to window's content view (topmost layer)
   - Mouse tracker starts polling cursor position at 60Hz
   - Floating cursor appears on screen

2. **As user moves mouse:**
   - Tracker updates cursor position in real-time
   - FloatingCursorView re-renders triangle following mouse

3. **When voice starts (Phase 2):**
   - Cursor updates voice state
   - Waveform indicator appears on cursor
   - Cursor can fly to elements & draw annotations

4. **On window close:**
   - Tracker stops automatically
   - Overlay view is cleaned up

---

## Testing Phase 1

```swift
// Quick test in App.swift to verify it works:

FloatingCursorIntegration.installIn(window)

// Schedule some test animations for 1 second after app launch
DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
  let cursor = FloatingCursorManager.shared.userCursor
  
  // Fly to center
  cursor.flyTo(CGPoint(x: 400, y: 300), duration: 0.8) {
    // Draw circle at destination
    cursor.annotate(with: .circle(
      center: CGPoint(x: 400, y: 300),
      radius: 60,
      color: .systemBlue
    ))
  }
}
```

---

## Performance Notes

- **Mouse tracking:** CVDisplayLink syncs with display refresh (~16ms @ 60Hz)
- **Rendering:** SwiftUI with `.allowsHitTesting(false)` — zero input overhead
- **Annotations:** Stored in a simple array, cleared automatically after 4s
- **Memory:** Single FloatingCursor object (singleton), minimal allocations

---

## Next Steps (Phase 2)

- [ ] Implement VoiceController (voice state machine + realtime API)
- [ ] Connect voice tool handlers
- [ ] Create `ElementDetector` for hover detection
- [ ] Build context capture for voice model
- [ ] Test voice-driven pointing ("point at the login button")

---

## Keyboard Shortcuts (Reserved for Future)

These handlers exist in FloatingCursorIntegration but aren't wired up yet:

- `Cmd+Shift+C` — Toggle cursor visibility
- `Cmd+Shift+K` — Clear all annotations
- `Cmd+Shift+V` — Start voice session (Phase 2)

Wire these up in App.swift's key event handlers.

---

## Troubleshooting

**Cursor doesn't appear:**
- Check that `FloatingCursorIntegration.installIn(window)` is called
- Verify window's contentView exists
- Check console for `[FloatingCursor] Installed` message

**Cursor doesn't follow mouse:**
- Ensure `CursorMouseTracker.startTracking()` was called
- Check that contentView is set on tracker
- Verify window is in focus (CVDisplayLink respects window focus)

**Annotations don't show:**
- Verify `cursor.annotate(with: ...)` is called on main thread
- Check NSColor is visible (not clear)
- Annotations auto-fade after 4s — redraw if needed

---

## Architecture Notes

The floating cursor system is designed to be **independent and composable**:

1. **FloatingCursor** = state machine (can exist without rendering)
2. **FloatingCursorView** = SwiftUI rendering (can work with any state)
3. **CursorMouseTracker** = input source (can feed other state machines)
4. **FloatingCursorIntegration** = wiring (connects them together)

This means you can:
- Swap out the view layer (use Metal, CALayer, etc.)
- Replace the mouse tracker with gesture recognition
- Have multiple cursors (one per agent + user cursor)
- Reuse in other SwiftUI apps (copy the files, instantiate FloatingCursor)
