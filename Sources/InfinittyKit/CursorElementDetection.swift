import AppKit

/// Turning "the settings button" into a rectangle the cursor can fly to.
///
/// The overlay is a screen-sized, y-down panel, so every rect handed to the
/// cursor has to be in that space — not window space and not AppKit's y-up
/// screen space. Everything here converts before it returns.
enum CursorGeometry {

  /// AppKit screen point (y-up, origin bottom-left) → overlay point (y-down).
  static func overlayPoint(fromScreen point: CGPoint) -> CGPoint {
    guard let frame = screenFrame(containing: point) else { return point }
    return CGPoint(x: point.x - frame.minX, y: frame.maxY - point.y)
  }

  /// AppKit screen rect → overlay rect.
  static func overlayRect(fromScreen rect: NSRect) -> NSRect {
    guard let frame = screenFrame(containing: CGPoint(x: rect.midX, y: rect.midY)) else {
      return rect
    }
    return NSRect(
      x: rect.minX - frame.minX,
      y: frame.maxY - rect.maxY,
      width: rect.width,
      height: rect.height)
  }

  /// Overlay point → AppKit screen point, for synthesising clicks.
  static func screenPoint(fromOverlay point: CGPoint, on screen: NSScreen?) -> CGPoint {
    guard let frame = (screen ?? NSScreen.main)?.frame else { return point }
    return CGPoint(x: point.x + frame.minX, y: frame.maxY - point.y)
  }

  private static func screenFrame(containing point: CGPoint) -> NSRect? {
    (NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main)?.frame
  }

  /// A view's frame in overlay coordinates.
  @MainActor
  static func overlayRect(of view: NSView) -> NSRect? {
    guard let window = view.window else { return nil }
    let inWindow = view.convert(view.bounds, to: nil)
    return overlayRect(fromScreen: window.convertToScreen(inWindow))
  }
}

/// Names a view answers to when someone says "point at the ___".
@MainActor
struct CursorViewCandidate {
  let view: NSView
  let labels: [String]
  let type: DetectedElement.ElementType

  init?(view: NSView) {
    guard !view.isHidden, view.window != nil, view.alphaValue > 0.05 else { return nil }
    let bounds = view.bounds
    guard bounds.width >= 6, bounds.height >= 6 else { return nil }

    var labels: [String] = []
    func add(_ value: String?) {
      guard let value, !value.trimmingCharacters(in: .whitespaces).isEmpty else { return }
      labels.append(value)
    }

    add(view.accessibilityLabel())
    add(view.accessibilityTitle())
    add(view.toolTip)
    add(view.identifier?.rawValue)
    if let control = view as? NSControl {
      add(control.stringValue)
      if let cell = control.cell { add(cell.title) }
    }
    if let button = view as? NSButton {
      add(button.title)
      add(button.alternateTitle)
    }
    if let field = view as? NSTextField { add(field.placeholderString) }
    // Class name last: "TerminalView" makes "the terminal" resolvable, but a
    // real label should always win over it.
    add(String(describing: Swift.type(of: view)))

    guard !labels.isEmpty else { return nil }
    self.view = view
    self.labels = labels

    switch view {
    case is NSButton: type = .button
    case is NSTextField: type = .textField
    default:
      let name = String(describing: Swift.type(of: view)).lowercased()
      if name.contains("terminal") {
        type = .terminalText
      } else if name.contains("tab") {
        type = .tabBar
      } else {
        type = .other
      }
    }
  }

  /// 0 = no match. Exact label match beats a substring beats loose word overlap.
  func score(for query: String) -> Double {
    let needle = CursorViewCandidate.normalize(query)
    guard !needle.isEmpty else { return 0 }
    let needleWords = Set(needle.split(separator: " ").map(String.init))

    var best = 0.0
    for (index, label) in labels.enumerated() {
      let hay = CursorViewCandidate.normalize(label)
      guard !hay.isEmpty else { continue }
      // Later labels are weaker evidence (class name is last).
      let weight = 1.0 - Double(index) * 0.08

      var raw = 0.0
      if hay == needle {
        raw = 1.0
      } else if hay.contains(needle) || needle.contains(hay) {
        raw = 0.8
      } else {
        let hayWords = Set(hay.split(separator: " ").map(String.init))
        let shared = needleWords.intersection(hayWords)
        if !shared.isEmpty {
          raw = 0.6 * Double(shared.count) / Double(needleWords.count)
        }
      }
      best = max(best, raw * weight)
    }
    return best
  }

  /// Strips the filler words people say out loud ("the login button please").
  private static func normalize(_ text: String) -> String {
    let stop: Set<String> = ["the", "a", "an", "please", "my", "that", "this", "view", "on"]
    let cleaned = text.lowercased().map { $0.isLetter || $0.isNumber ? $0 : " " }
    return String(cleaned)
      .split(separator: " ")
      .map(String.init)
      .filter { !stop.contains($0) }
      .joined(separator: " ")
  }
}

@MainActor
enum CursorViewScanner {

  /// Every candidate view in the app's visible windows, deepest first so a
  /// label on a leaf beats the container that holds it.
  static func candidates(in window: NSWindow?) -> [CursorViewCandidate] {
    let windows: [NSWindow] =
      if let window { [window] } else { NSApp.windows.filter { $0.isVisible } }
    var found: [CursorViewCandidate] = []
    for window in windows {
      AppAccessibilitySemantics.prepare(window: window)
      guard window.isVisible, let root = window.contentView else { continue }
      collect(root, into: &found)
    }
    return found
  }

  private static func collect(_ view: NSView, into found: inout [CursorViewCandidate]) {
    for subview in view.subviews { collect(subview, into: &found) }
    if let candidate = CursorViewCandidate(view: view) { found.append(candidate) }
  }

  /// Best match for a spoken description, or nil when nothing is close enough.
  static func bestMatch(for description: String, in window: NSWindow?)
    -> (candidate: CursorViewCandidate, score: Double)?
  {
    let scored =
      candidates(in: window)
      .map { ($0, $0.score(for: description)) }
      .filter { $0.1 >= 0.45 }
      .sorted { $0.1 > $1.1 }
    guard let best = scored.first else { return nil }
    return (best.0, best.1)
  }

  static func element(from candidate: CursorViewCandidate) -> DetectedElement? {
    guard let rect = CursorGeometry.overlayRect(of: candidate.view) else { return nil }
    return DetectedElement(
      id: UUID().uuidString,
      type: candidate.type,
      bounds: rect,
      content: candidate.labels.first ?? "",
      context: String(describing: Swift.type(of: candidate.view)))
  }

  /// Clicks a view for real: controls get their action fired, anything else
  /// gets a synthetic mouseDown/up at its centre. This stays inside our own
  /// process, so it needs no Accessibility grant.
  static func click(_ view: NSView) -> Bool {
    if let control = view as? NSControl, control.isEnabled {
      control.performClick(nil)
      return true
    }
    guard let window = view.window else { return false }
    let center = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
    let base: [NSEvent.EventType] = [.leftMouseDown, .leftMouseUp]
    for type in base {
      guard
        let event = NSEvent.mouseEvent(
          with: type,
          location: center,
          modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: window.windowNumber,
          context: nil,
          eventNumber: 0,
          clickCount: 1,
          pressure: type == .leftMouseDown ? 1 : 0)
      else { return false }
      window.sendEvent(event)
    }
    return true
  }
}
