import AppKit

/// Handles tool calls from the voice model (OpenAI Realtime or Grok).
/// Routes commands like "point at the login button" to cursor actions.
/// This is the bridge between voice input and UI manipulation.
@MainActor
final class FloatingCursorToolHandler: NSObject {
  weak var cursorManager: FloatingCursorManager?
  weak var elementDetector: ElementDetector?
  weak var agentStore: VoiceAgentDockStore?
  let computerUse: VoiceComputerUseController
  let conversationQualityLog: ConversationQualityLog

  // Callbacks for app-level actions
  var onScheduleWork: ((String, String) -> Void)?
  var onExecuteCommand: ((String) -> Void)?
  var onGetContext: (() -> VoiceContextSnapshot?)?
  var onStartAgent: ((VoiceAgentStartRequest) throws -> UUID)?
  var onListAgents: (() -> String)?
  var onMessageAgent: ((String, String) throws -> String)?
  var onOpenURL: ((String) async throws -> String)?
  var onBrowserAction: (([String: Any]) async throws -> String)?
  var onOpenFolder: ((URL, String) throws -> String)?

  init(
    cursorManager: FloatingCursorManager? = nil,
    computerUse: VoiceComputerUseController? = nil,
    conversationQualityLog: ConversationQualityLog = .shared
  ) {
    self.cursorManager = cursorManager ?? FloatingCursorManager.shared
    self.computerUse = computerUse ?? VoiceComputerUseController()
    self.conversationQualityLog = conversationQualityLog
    super.init()
  }

  func cancelPendingActions() {
    FloatingCursorIntegration.cancelActiveTour()
  }

  // MARK: - Tool Handlers (called by voice model)

  /// "Point at the login button"
  /// Detects the element, flies cursor to it, shows a caption
  func point_at(_ args: [String: Any]) async throws -> String {
    let target = args["target"] as? String ?? ""
    let caption = args["caption"] as? String

    print("[VoiceTools] point_at: \(target)")
    guard !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return "Error: A visible target is required"
    }

    if NSApp.isActive, !computerUse.hasFreshScreenCapture,
       let element = elementDetector?.detectElementByDescription(target) {
      guard FloatingCursorIntegration.point(
        atOverlayRect: element.bounds, caption: caption ?? target) else {
        return "Error: The floating cursor is disabled"
      }
      return "Pointing at \(target) in Infinitty"
    }

    let resolved = try await computerUse.resolveTarget(target)
    try Task.checkCancellation()
    guard FloatingCursorIntegration.point(
      at: resolved, caption: caption ?? resolved.label) else {
      return "Error: The floating cursor is disabled"
    }
    return "Pointing at \(resolved.label)"
  }

  /// "Circle the error message" or "Draw a rectangle around the button"
  /// Finds element and draws an annotation shape
  func annotate_screen(_ args: [String: Any]) async throws -> String {
    let shapeStr = args["shape"] as? String ?? "circle"
    let target = args["target"] as? String ?? ""
    let caption = args["caption"] as? String

    print("[VoiceTools] annotate_screen: \(shapeStr) on \(target)")

    if VoiceScreenGeometry.isCenteredDisplayTarget(target) {
      let rect = VoiceScreenGeometry.centeredSquare(
        in: try computerUse.currentDisplayFrame())
      try FloatingCursorIntegration.annotate(
        appKitScreenRect: rect, shape: "rectangle", caption: caption)
      return "Drew a square in the middle of the current display"
    }

    if let x = number(args["x"]), let y = number(args["y"]),
       let width = number(args["width"]), let height = number(args["height"]),
       width > 0, height > 0 {
      try FloatingCursorIntegration.annotate(
        appKitScreenRect: CGRect(x: x, y: y, width: width, height: height),
        shape: shapeStr, caption: caption)
      return "Drew the requested \(shapeStr) annotation"
    }
    if let rawPoints = args["points"] as? [[String: Any]] {
      let points = rawPoints.compactMap { value -> CGPoint? in
        guard let x = number(value["x"]), let y = number(value["y"]) else { return nil }
        return CGPoint(x: x, y: y)
      }
      guard points.count == rawPoints.count, points.count >= 2 else {
        return "Error: Annotation points require at least two valid x and y coordinates"
      }
      try FloatingCursorIntegration.annotate(
        appKitScreenPoints: points, shape: shapeStr, caption: caption)
      return "Drew the requested \(shapeStr) annotation"
    }
    guard !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return "Error: A visible target, rectangle, or at least two points are required"
    }
    if NSApp.isActive, !computerUse.hasFreshScreenCapture,
       let element = elementDetector?.detectElementByDescription(target) {
      try FloatingCursorIntegration.annotate(
        overlayRect: element.bounds, shape: shapeStr, caption: caption)
      return "Marked \(target) with a \(shapeStr)"
    }
    let resolved = try await computerUse.resolveTarget(target)
    try Task.checkCancellation()
    try FloatingCursorIntegration.annotate(
      target: resolved, shape: shapeStr, caption: caption)
    return "Marked \(resolved.label) with a \(shapeStr)"
  }

  func screen_context(_ args: [String: Any]) async throws -> String {
    let question = args["question"] as? String
    let scope = VoiceScreenQueryPolicy.captureScope(
      scope: args["scope"] as? String, question: question)
    var result = try await computerUse.screenContext(
      question: question,
      scope: scope,
      allowDisplayCloudAnalysis: false)
    if let selection = onGetContext?()?.selectedText?.trimmingCharacters(
      in: .whitespacesAndNewlines), !selection.isEmpty {
      result += "\n\nUser-selected content in Infinitty:\n\(selection.prefix(6_000))"
    }
    return result
  }

  func screen_snapshot(_ args: [String: Any]) async throws -> String {
    let operation = (args["operation"] as? String ?? "capture_and_open")
      .lowercased().replacingOccurrences(of: "-", with: "_")
    let scope = VoiceScreenQueryPolicy.captureScope(
      scope: args["scope"] as? String ?? "current_display",
      question: args["question"] as? String)
    let scopeLabel: String
    switch scope {
    case .activeWindow: scopeLabel = "active window"
    case .currentDisplay: scopeLabel = "current display"
    case .allDisplays: scopeLabel = "all displays"
    }

    switch operation {
    case "capture":
      let url = try await computerUse.captureScreenshot(scope: scope)
      return "Captured the \(scopeLabel) at \(url.path). \(computerUse.latestCaptureArtifactDescription())"
    case "show", "capture_and_open", "capture_open":
      _ = try await computerUse.captureScreenshot(scope: scope)
      let url = try await computerUse.openLatestScreenshotInPreview(
        captureIfMissing: false, captureScope: scope)
      return "Captured and opened the screenshot in Preview at \(url.path). \(computerUse.latestCaptureArtifactDescription())"
    case "open", "open_preview", "preview":
      let url = try await computerUse.openLatestScreenshotInPreview(
        captureIfMissing: true, captureScope: scope)
      return "Opened the latest screenshot in Preview at \(url.path)"
    case "reveal", "show_in_finder", "open_folder":
      let url = try computerUse.revealLatestScreenshot()
      return "Revealed the latest screenshot in Finder at \(url.path)"
    default:
      return "Error: Screenshot operation must be capture, capture_and_open, open_preview, or reveal"
    }
  }

  func permission_status(_ args: [String: Any]) async throws -> String {
    let requested = try permissionCapabilities(from: args)
    let statuses = requested.map { computerUse.permissionAccess.status($0).dictionary }
    return try jsonString(["ok": true, "permissions": statuses])
  }

  func permission_request(_ args: [String: Any]) async throws -> String {
    guard args["capability"] != nil || args["permission"] != nil else {
      throw NSError(
        domain: "FloatingCursorToolHandler", code: -5,
        userInfo: [NSLocalizedDescriptionKey: "Requesting permission requires a capability"])
    }
    let requested = try permissionCapabilities(from: args)
    let access = computerUse.permissionAccess
    let plan = VoiceComputerPermissionAccess.serializedRequestPlan(
      requested,
      isGranted: { access.status($0).granted })
    for capability in plan {
      _ = await access.request(capability)
    }
    let statuses = requested.map { access.status($0) }
    let allGranted = statuses.allSatisfy(\.granted)
    return try jsonString([
      "ok": allGranted,
      "permissions": statuses.map(\.dictionary),
    ])
  }

  func permission_settings(_ args: [String: Any]) async throws -> String {
    guard args["capability"] != nil || args["permission"] != nil else {
      throw NSError(
        domain: "FloatingCursorToolHandler", code: -5,
        userInfo: [NSLocalizedDescriptionKey: "Opening permission settings requires a capability"])
    }
    let requested = try permissionCapabilities(from: args)
    let opened = requested.map { capability -> [String: Any] in
      [
        "capability": capability.rawValue,
        "opened": computerUse.permissionAccess.openSettings(capability),
        "settings_url": capability.settingsURL.absoluteString,
      ]
    }
    return try jsonString(["ok": true, "settings": opened])
  }

  func cursor_action(_ args: [String: Any]) async throws -> String {
    try jsonString(FloatingCursorIntegration.perform(
      try FloatingCursorSemanticRequest(arguments: args)))
  }

  func caption_cursor(_ args: [String: Any]) async throws -> String {
    guard let caption = args["caption"] as? String,
          !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return "Error: A cursor caption is required"
    }
    let x = number(args["x"])
    let y = number(args["y"])
    guard (x == nil) == (y == nil) else {
      return "Error: Cursor coordinates require both x and y"
    }
    var request: [String: Any] = ["action": "show", "caption": caption]
    if let x, let y {
      request["action"] = "move"
      request["x"] = x
      request["y"] = y
    }
    return try await cursor_action(request)
  }

  func menu_action(_ args: [String: Any]) async throws -> String {
    guard let target = args["target"] as? String,
          !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return "Error: A menu or menu item is required"
    }
    guard let candidate = try VoiceAccessibilityScanner.bestMenuMatch(
      target, permissionAccess: computerUse.permissionAccess) else {
      return "Error: Could not find the requested menu or menu item"
    }
    _ = FloatingCursorIntegration.point(at: candidate.target, caption: candidate.label)
    guard VoiceAccessibilityScanner.performDefaultAction(candidate) else {
      return "Error: Found the requested menu but macOS would not activate it"
    }
    return "Opened \(candidate.label.isEmpty ? target : candidate.label)"
  }

  func clipboard_action(_ args: [String: Any]) async throws -> String {
    let operation = (args["operation"] as? String ?? "").lowercased()
    let pasteboard = NSPasteboard.general
    switch operation {
    case "read":
      return try jsonString([
        "ok": true, "operation": "read",
        "text": pasteboard.string(forType: .string) ?? "",
      ])
    case "write":
      guard let value = args["text"] as? String else {
        return "Error: Clipboard text is required for write"
      }
      pasteboard.clearContents()
      let wrote = pasteboard.setString(value, forType: .string)
      return try jsonString([
        "ok": wrote, "operation": "write", "characters": value.count,
      ])
    case "clear":
      pasteboard.clearContents()
      return try jsonString(["ok": true, "operation": "clear"])
    default:
      return "Error: Clipboard operation must be read, write, or clear"
    }
  }

  func conversation_quality(_ args: [String: Any]) async throws -> String {
    let snapshot = await conversationQualityLog.snapshotAsync()
    let summary = snapshot.summary
    let toolFailures = Dictionary(uniqueKeysWithValues: Array(
      summary.toolFailureCounts.sorted(by: { $0.key < $1.key }).prefix(64)))
    return try jsonString([
      "ok": true,
      "storage": "private_local",
      "events": summary.eventCount,
      "messages": summary.messageCount,
      "tool_calls": summary.toolCallCount,
      "failed_tool_calls": summary.failedToolCallCount,
      "signals": summary.signalCounts,
      "tool_failures": toolFailures,
    ])
  }

  func clear_annotations(_ args: [String: Any]) async throws -> String {
    cursorManager?.userCursor.clearAnnotations()
    return "Cleared the screen annotations"
  }

  func click_at(_ args: [String: Any]) async throws -> String {
    guard let x = number(args["x"]), let y = number(args["y"]) else {
      return "Error: x and y coordinates are required"
    }
    let point = CGPoint(x: x, y: y)
    guard await FloatingCursorIntegration.pointBeforeAction(
      atAppKitScreenPoint: point, caption: args["caption"] as? String ?? "Click") else {
      return "Error: The floating cursor is disabled or the action was cancelled"
    }
    try Task.checkCancellation()
    try await computerUse.click(appKitPoint: point)
    return "Clicked the requested screen location"
  }

  func type_text(_ args: [String: Any]) async throws -> String {
    guard let text = args["text"] as? String, !text.isEmpty else {
      return "Error: Text is required"
    }
    try await computerUse.typeText(text, submit: args["submit"] as? Bool ?? false)
    return "Typed the requested text"
  }

  func press_key(_ args: [String: Any]) async throws -> String {
    guard let key = args["key"] as? String, !key.isEmpty else {
      return "Error: A key is required"
    }
    try await computerUse.pressKey(key, modifiers: args["modifiers"] as? [String] ?? [])
    return "Pressed \(key)"
  }

  func scroll(_ args: [String: Any]) async throws -> String {
    let direction = args["direction"] as? String ?? "down"
    try await computerUse.scroll(direction: direction, amount: args["amount"] as? Int ?? 4)
    return "Scrolled \(direction)"
  }

  func open_app(_ args: [String: Any]) async throws -> String {
    guard let app = args["app"] as? String, !app.isEmpty else {
      return "Error: An application name is required"
    }
    return try await computerUse.openApplication(app)
  }

  func open_url(_ args: [String: Any]) async throws -> String {
    guard let rawURL = args["url"] as? String, !rawURL.isEmpty else {
      return "Error: A URL is required"
    }
    guard let onOpenURL else { return "Error: Infinitty browser control is unavailable" }
    return try await onOpenURL(rawURL)
  }

  func browser_action(_ args: [String: Any]) async throws -> String {
    guard let onBrowserAction else { return "Error: Infinitty browser control is unavailable" }
    return try await onBrowserAction(args)
  }

  func open_folder(_ args: [String: Any]) async throws -> String {
    guard let path = args["path"] as? String else { return "Error: A folder path is required" }
    let base = onGetContext?()?.currentDirectory.map(URL.init(fileURLWithPath:))
    let folder = try VoiceFileOperations.existingDirectory(path: path, baseDirectory: base)
    let destination = args["where"] as? String ?? "infinitty"
    if let onOpenFolder { return try onOpenFolder(folder, destination) }
    NSWorkspace.shared.open(folder)
    return "Opened \(folder.path)"
  }

  func create_file(_ args: [String: Any]) async throws -> String {
    guard let path = args["path"] as? String,
          let content = args["content"] as? String else {
      return "Error: A path and complete file content are required"
    }
    let base = onGetContext?()?.currentDirectory.map(URL.init(fileURLWithPath:))
    guard let base else { return "Error: No workspace folder is available" }
    let url = try VoiceFileOperations.createFile(
      path: path, content: content, baseDirectory: base, workspaceRoot: base,
      overwrite: args["overwrite"] as? Bool ?? false)
    return "Created \(url.path)"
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

  func start_agent(_ args: [String: Any]) async throws -> String {
    let request = try VoiceAgentStartRequest(arguments: args)
    guard let onStartAgent else {
      return VoiceToolResultEnvelope.failure(
        tool: "start_agent", code: "agent_launcher_unavailable",
        message: "Agent launching is unavailable.", category: "unavailable")
    }
    let id = try onStartAgent(request)
    let location = request.destination == .terminal
      ? "a background terminal"
      : "a hidden Infinitty worker Chat"
    return "Started and parked \(request.agent) agent \(id.uuidString.prefix(8)) in \(location) for: \(request.work)"
  }

  func list_agents(_ args: [String: Any]) async throws -> String {
    onListAgents?() ?? agentStore?.summary() ?? "No agents are parked or seated in Chat."
  }

  func agent_status(_ args: [String: Any]) async throws -> String {
    guard let query = args["agent"] as? String else { return "Error: Agent is required" }
    guard let store = agentStore else { return "No agents are parked." }
    let item = try store.requireItem(matching: query)
    return store.summary(for: item.id.uuidString)
  }

  func message_agent(_ args: [String: Any]) async throws -> String {
    guard let query = args["agent"] as? String,
          let message = args["message"] as? String,
          !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return "Error: Agent and message are required"
    }
    if let store = agentStore, let item = store.item(matching: query) {
      try store.send(message, to: item.id)
      return "Sent the follow-up to \(item.agentName)"
    }
    if let onMessageAgent { return try onMessageAgent(query, message) }
    return VoiceToolResultEnvelope.failure(
      tool: "message_agent", code: "agent_not_found",
      message: "No parked or Chat agent matches \(query).", category: "unavailable")
  }

  func stop_agent(_ args: [String: Any]) async throws -> String {
    guard let query = args["agent"] as? String else { return "Error: Agent is required" }
    guard let store = agentStore else {
      return VoiceToolResultEnvelope.failure(
        tool: "stop_agent", code: "agent_store_unavailable",
        message: "No agents are parked.", category: "unavailable")
    }
    let item = try store.requireItem(matching: query)
    try store.stop(item.id)
    return "Stopped \(item.agentName) agent \(item.id.uuidString.prefix(8))"
  }

  /// "Run npm test" or "ls -la"
  /// Executes a terminal command
  func execute_command(_ args: [String: Any]) async throws -> String {
    let command = args["command"] as? String ?? ""

    guard !command.isEmpty else {
      return "Error: Command required"
    }
    guard computerUse.confirmHID("run \(command)") else {
      return "Error: The user declined to run that command"
    }
    guard let onExecuteCommand else {
      return "Error: No terminal is available"
    }
    onExecuteCommand(command)
    return "Executing: \(command)"
  }

  /// "Click the settings button" — points at it, then actually clicks it.
  func click_element(_ args: [String: Any]) async throws -> String {
    let target = args["target"] as? String ?? ""

    print("[VoiceTools] click_element: \(target)")

    if NSApp.isActive, !computerUse.hasFreshScreenCapture,
       let detector = elementDetector,
       let element = detector.detectElementByDescription(target),
       let view = detector.view(matching: target) {
      guard await FloatingCursorIntegration.pointBeforeAction(
        atOverlayRect: element.bounds, caption: target) else {
        return "Error: The floating cursor is disabled or the action was cancelled"
      }
      try Task.checkCancellation()
      guard CursorViewScanner.click(view) else {
        return VoiceToolResultEnvelope.failure(
          tool: "click_element", code: "click_rejected",
          message: "Found '\(target)' but it would not accept a click.",
          category: "operational")
      }
      return "Clicked \(target) in Infinitty"
    }

    let resolved = try await computerUse.resolveTarget(target)
    try Task.checkCancellation()
    guard await FloatingCursorIntegration.pointBeforeAction(
      at: resolved, caption: resolved.label) else {
      return "Error: The floating cursor is disabled or the action was cancelled"
    }
    try Task.checkCancellation()
    try await computerUse.click(resolved)
    return "Clicked \(resolved.label)"
  }

  // MARK: - Dispatch Tool Call

  /// Main entry point for voice model tool calls
  /// Called by VoiceController when model invokes a tool
  func dispatchTool(name: String, args: [String: Any]) async throws -> Any {
    try Task.checkCancellation()
    do {
      return try await dispatchToolUnchecked(name: name, args: args)
    } catch let error as VoiceComputerUseError {
      if let payload = error.structuredPermissionResult(using: computerUse.permissionAccess) {
        return try jsonString(payload)
      }
      throw error
    }
  }

  private func dispatchToolUnchecked(name: String, args: [String: Any]) async throws -> Any {
    switch name {
    case "permission_status":
      return try await permission_status(args)
    case "permission_request":
      return try await permission_request(args)
    case "permission_settings":
      return try await permission_settings(args)
    case "cursor_action":
      return try await cursor_action(args)
    case "caption_cursor":
      return try await caption_cursor(args)
    case "screen_context":
      return try await screen_context(args)
    case "screen_snapshot":
      return try await screen_snapshot(args)
    case "point_at":
      return try await point_at(args)
    case "annotate_screen":
      return try await annotate_screen(args)
    case "clear_annotations":
      return try await clear_annotations(args)
    case "menu_action":
      return try await menu_action(args)
    case "clipboard_action":
      return try await clipboard_action(args)
    case "conversation_quality":
      return try await conversation_quality(args)
    case "click_element":
      return try await click_element(args)
    case "click_at":
      return try await click_at(args)
    case "type_text":
      return try await type_text(args)
    case "press_key":
      return try await press_key(args)
    case "scroll":
      return try await scroll(args)
    case "open_app":
      return try await open_app(args)
    case "open_url":
      return try await open_url(args)
    case "browser_action":
      return try await browser_action(args)
    case "open_folder":
      return try await open_folder(args)
    case "create_file":
      return try await create_file(args)
    case "list_panes":
      return try await list_panes(args)
    case "get_context":
      return try await get_context(args)
    case "start_agent":
      return try await start_agent(args)
    case "list_agents":
      return try await list_agents(args)
    case "agent_status":
      return try await agent_status(args)
    case "message_agent":
      return try await message_agent(args)
    case "stop_agent":
      return try await stop_agent(args)
    case "schedule_work": // compatibility with sessions started before this catalog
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

  /// Entry point for canonical presence tools without coupling them to voice
  /// tool names. The App layer can call this directly when wiring operations.
  func performSemanticPresenceOperation(
    _ operation: String, arguments: [String: Any]
  ) async throws -> Any {
    switch operation {
    case "presence.cursor_set":
      var adapted = arguments
      adapted["action"] = adapted["action"] ?? "show"
      return try await cursor_action(adapted)
    case "presence.cursor_remove":
      var adapted = arguments
      adapted["action"] = "remove"
      return try await cursor_action(adapted)
    case "presence.annotation_add":
      if arguments["target"] != nil {
        return try await annotate_screen(arguments)
      }
      guard let x = number(arguments["x"]), let y = number(arguments["y"]),
            let width = number(arguments["width"]),
            let height = number(arguments["height"]), width > 0, height > 0 else {
        return "Error: annotation_add requires a target or x, y, width, and height"
      }
      let shape = arguments["shape"] as? String ?? "rectangle"
      try FloatingCursorIntegration.annotate(
        appKitScreenRect: CGRect(x: x, y: y, width: width, height: height),
        shape: shape, caption: arguments["caption"] as? String)
      return "Added a \(shape) annotation"
    case "presence.annotation_clear":
      return try await clear_annotations(arguments)
    default:
      throw NSError(
        domain: "FloatingCursorToolHandler", code: -2,
        userInfo: [NSLocalizedDescriptionKey: "Unknown presence operation: \(operation)"])
    }
  }

  func performSemanticPermissionOperation(
    _ operation: String, arguments: [String: Any]
  ) async throws -> Any {
    switch operation {
    case "system.permission_status": return try await permission_status(arguments)
    case "system.permission_request": return try await permission_request(arguments)
    case "system.permission_open": return try await permission_settings(arguments)
    default:
      throw NSError(
        domain: "FloatingCursorToolHandler", code: -3,
        userInfo: [NSLocalizedDescriptionKey: "Unknown permission operation: \(operation)"])
    }
  }

  private func number(_ value: Any?) -> CGFloat? {
    if let number = value as? NSNumber { return CGFloat(number.doubleValue) }
    if let value = value as? Double { return CGFloat(value) }
    if let value = value as? Int { return CGFloat(value) }
    return nil
  }

  private func permissionCapabilities(
    from arguments: [String: Any]
  ) throws -> [VoicePermissionCapability] {
    let value = (arguments["capability"] as? String)
      ?? (arguments["permission"] as? String)
      ?? "all"
    if value.lowercased() == "all" { return VoicePermissionCapability.allCases }
    guard let capability = VoicePermissionCapability(toolValue: value) else {
      throw NSError(
        domain: "FloatingCursorToolHandler", code: -4,
        userInfo: [NSLocalizedDescriptionKey: "Unknown permission capability: \(value)"])
    }
    return [capability]
  }

  private func jsonString(_ object: Any) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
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
  private static let minimumSemanticMatchScore = 0.75
  private weak var appWindow: NSWindow?

  init(window: NSWindow? = nil) {
    self.appWindow = window
    super.init()
  }

  func detectElementByDescription(_ description: String) -> DetectedElement? {
    guard let match = CursorViewScanner.bestMatch(for: description, in: searchWindow),
          match.score >= Self.minimumSemanticMatchScore else {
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
    guard let match = CursorViewScanner.bestMatch(for: description, in: searchWindow),
          match.score >= Self.minimumSemanticMatchScore else { return nil }
    return match.candidate.view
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
