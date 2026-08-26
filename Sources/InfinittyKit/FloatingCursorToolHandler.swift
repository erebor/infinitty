import AppKit

/// Handles tool calls from the voice model (OpenAI Realtime or Grok).
/// Routes commands like "point at the login button" to cursor actions.
/// This is the bridge between voice input and UI manipulation.
@MainActor
final class FloatingCursorToolHandler: NSObject {
  weak var cursorManager: FloatingCursorManager?
  weak var elementDetector: ElementDetector?

  // Callbacks for app-level actions
  var onScheduleWork: ((String, String) -> Void)?
  var onExecuteCommand: ((String) -> Void)?
  var onGetContext: (() -> VoiceContextSnapshot?)?

  init(cursorManager: FloatingCursorManager? = nil) {
    self.cursorManager = cursorManager ?? FloatingCursorManager.shared
    super.init()
  }

  // MARK: - Tool Handlers (called by voice model)

  /// "Point at the login button"
  /// Detects the element, flies cursor to it, shows a caption
  func point_at(_ args: [String: Any]) async throws -> String {
    let target = args["target"] as? String ?? ""
    let caption = args["caption"] as? String

    print("[VoiceTools] point_at: \(target)")

    guard let detector = elementDetector else {
      return "Error: Element detector not available"
    }

    // Find element matching description
    guard let element = detector.detectElementByDescription(target) else {
      return "Could not find '\(target)' on screen"
    }

    let center = CGPoint(x: element.bounds.midX, y: element.bounds.midY)

    // Fly cursor there
    cursorManager?.userCursor.flyTo(center, duration: 0.6) { [weak self] in
      self?.cursorManager?.userCursor.pointAt(center, with: caption ?? target)
    }

    return "Pointing at \(target)"
  }

  /// "Circle the error message" or "Draw a rectangle around the button"
  /// Finds element and draws an annotation shape
  func annotate_screen(_ args: [String: Any]) async throws -> String {
    let shapeStr = args["shape"] as? String ?? "circle"
    let target = args["target"] as? String ?? ""

    print("[VoiceTools] annotate_screen: \(shapeStr) on \(target)")

    guard let detector = elementDetector else {
      return "Error: Element detector not available"
    }

    guard let element = detector.detectElementByDescription(target) else {
      return "Could not find '\(target)' on screen"
    }

    let color = NSColor.systemRed
    let cursor = cursorManager?.userCursor

    // Draw appropriate shape
    switch shapeStr.lowercased() {
    case "circle":
      let radius = max(element.bounds.width, element.bounds.height) / 2 + 10
      cursor?.annotate(with: .circle(
        center: CGPoint(x: element.bounds.midX, y: element.bounds.midY),
        radius: radius,
        color: color
      ))

    case "rectangle":
      let inset = NSRect(
        x: element.bounds.minX - 8,
        y: element.bounds.minY - 8,
        width: element.bounds.width + 16,
        height: element.bounds.height + 16
      )
      cursor?.annotate(with: .rectangle(inset, color: color))

    case "line":
      // Draw line from cursor to element
      let cursorPos = cursor?.position ?? .zero
      cursor?.annotate(with: .line(from: cursorPos, to: element.bounds.origin, color: color))

    default:
      return "Unknown shape: \(shapeStr)"
    }

    return "Annotated \(target) with \(shapeStr)"
  }

  /// "What panes are open?" or "List the tabs"
  /// Returns list of visible panes/tabs
  func list_panes(_ args: [String: Any]) async throws -> String {
    print("[VoiceTools] list_panes")

    guard let context = onGetContext?() else {
      return "Error: Could not get app context"
    }

    let paneList = context.visiblePanes.joined(separator: ", ")
    var result = "Open panes: \(paneList)"

    if let active = context.activePane {
      result += ". Currently viewing: \(active)"
    }

    return result
  }

  /// "What's on the screen?" or "Describe the current state"
  /// Returns current app state (active pane, selected text, recent output)
  func get_context(_ args: [String: Any]) async throws -> String {
    print("[VoiceTools] get_context")

    guard let context = onGetContext?() else {
      return "Error: Could not get app context"
    }

    var result = "Current state:\n"
    if let pane = context.activePane {
      result += "• Active pane: \(pane)\n"
    }
    if !context.visiblePanes.isEmpty {
      result += "• Visible: \(context.visiblePanes.joined(separator: ", "))\n"
    }
    if let text = context.selectedText, !text.isEmpty {
      result += "• Selected: \(text.prefix(100))...\n"
    }
    if let output = context.recentTerminalOutput, !output.isEmpty {
      result += "• Recent output: \(output.prefix(200))...\n"
    }

    return result
  }

  /// "Assign this to claude" or "Have grok debug this"
  /// Schedules work for an agent
  func schedule_work(_ args: [String: Any]) async throws -> String {
    let agentName = args["agent"] as? String ?? ""
    let work = args["work"] as? String ?? ""

    print("[VoiceTools] schedule_work: agent=\(agentName), work=\(work)")

    guard !agentName.isEmpty, !work.isEmpty else {
      return "Error: Both agent name and work description required"
    }

    onScheduleWork?(agentName, work)
    return "Scheduled work for \(agentName): \(work)"
  }

  /// "Run npm test" or "ls -la"
  /// Executes a terminal command
  func execute_command(_ args: [String: Any]) async throws -> String {
    let command = args["command"] as? String ?? ""

    print("[VoiceTools] execute_command: \(command)")

    guard !command.isEmpty else {
      return "Error: Command required"
    }

    onExecuteCommand?(command)
    return "Executing: \(command)"
  }

  /// "Click the settings button" — points at it, then actually clicks it.
  func click_element(_ args: [String: Any]) async throws -> String {
    let target = args["target"] as? String ?? ""

    print("[VoiceTools] click_element: \(target)")

    guard let detector = elementDetector else {
      return "Error: Element detector not available"
    }
    guard let element = detector.detectElementByDescription(target),
      let view = detector.view(matching: target)
    else {
      return "Could not find '\(target)' on screen"
    }

    let center = CGPoint(x: element.bounds.midX, y: element.bounds.midY)
    cursorManager?.userCursor.flyTo(center, duration: 0.35) { [weak self] in
      self?.cursorManager?.userCursor.pointAt(center, with: target)
    }

    guard CursorViewScanner.click(view) else {
      return "Found '\(target)' but it would not accept a click"
    }
    return "Clicked \(target)"
  }

  // MARK: - Dispatch Tool Call

  /// Main entry point for voice model tool calls
  /// Called by VoiceController when model invokes a tool
  func dispatchTool(name: String, args: [String: Any]) async throws -> Any {
    switch name {
    case "point_at":
      return try await point_at(args)
    case "annotate_screen":
      return try await annotate_screen(args)
    case "click_element":
      return try await click_element(args)
    case "list_panes":
      return try await list_panes(args)
    case "get_context":
      return try await get_context(args)
    case "schedule_work":
      return try await schedule_work(args)
    case "execute_command":
      return try await execute_command(args)
    default:
      throw NSError(
        domain: "FloatingCursorToolHandler",
        code: -1,
        userInfo: [NSLocalizedDescriptionKey: "Unknown tool: \(name)"]
      )
    }
  }
}

// MARK: - Element Detector Interface

/// Detects UI elements on screen that the voice model can point at
/// Placeholder — would be implemented in ElementDetector.swift
@MainActor
protocol ElementDetectorProtocol {
  /// Find element by voice description ("login button", "error message", etc.)
  func detectElementByDescription(_ description: String) -> DetectedElement?

  /// Get element at screen position
  func detectElement(at position: CGPoint) -> DetectedElement?

  /// Get text under cursor
  func captureTextUnderCursor() -> String?

  /// The live view behind a spoken description, for clicking it.
  func view(matching description: String) -> NSView?
}

// Simple implementation for now (expanded in Phase 3)
@MainActor
class ElementDetector: NSObject, ElementDetectorProtocol {
  private weak var appWindow: NSWindow?

  init(window: NSWindow? = nil) {
    self.appWindow = window
    super.init()
  }

  func detectElementByDescription(_ description: String) -> DetectedElement? {
    guard let match = CursorViewScanner.bestMatch(for: description, in: searchWindow) else {
      print("[ElementDetector] no match for: \(description)")
      return nil
    }
    print(
      "[ElementDetector] \(description) -> \(match.candidate.labels.first ?? "?") "
        + "(score \(String(format: "%.2f", match.score)))")
    return CursorViewScanner.element(from: match.candidate)
  }

  func detectElement(at position: CGPoint) -> DetectedElement? {
    guard let window = searchWindow, let root = window.contentView else { return nil }
    // `position` is in overlay space; hitTest wants window space.
    let screenPoint = CursorGeometry.screenPoint(fromOverlay: position, on: window.screen)
    let inWindow = window.convertPoint(fromScreen: screenPoint)
    guard let hit = root.hitTest(inWindow),
      let candidate = CursorViewCandidate(view: hit)
    else { return nil }
    return CursorViewScanner.element(from: candidate)
  }

  /// The live view behind a spoken description, so `click` can act on it.
  func view(matching description: String) -> NSView? {
    CursorViewScanner.bestMatch(for: description, in: searchWindow)?.candidate.view
  }

  /// Scan the window this detector was built for, or whatever is frontmost.
  private var searchWindow: NSWindow? {
    appWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
  }

  func captureTextUnderCursor() -> String? {
    // TODO: Extract text from selected view
    return nil
  }
}
