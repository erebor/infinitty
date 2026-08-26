import AppKit
import SwiftUI

/// Detected element under cursor: what are we pointing at?
struct DetectedElement: Identifiable {
  let id: String
  let type: ElementType
  let bounds: NSRect
  let content: String
  let context: String?
  let timestamp: Date = Date()

  enum ElementType: String, Codable {
    case terminalText = "terminal"
    case button = "button"
    case textField = "textfield"
    case code = "code"
    case paneTitle = "panetitle"
    case tabBar = "tabbar"
    case menu = "menu"
    case other = "other"
  }
}

/// Captured context at cursor position: element + screenshot + surrounding info
struct CursorCapture: Identifiable {
  let id: String
  let element: DetectedElement
  let screenshot: NSImage?
  let timestamp: Date

  init(element: DetectedElement, screenshot: NSImage? = nil) {
    self.id = UUID().uuidString
    self.element = element
    self.screenshot = screenshot
    self.timestamp = Date()
  }
}

/// Visual shape to annotate on screen
enum AnnotationShape: Identifiable {
  case circle(center: CGPoint, radius: CGFloat, color: NSColor)
  case rectangle(NSRect, color: NSColor)
  case scribble([CGPoint], color: NSColor)
  case line(from: CGPoint, to: CGPoint, color: NSColor)

  var id: String {
    UUID().uuidString
  }
}

/// Voice integration state
enum VoiceStatus: Equatable {
  case idle
  case connecting
  case listening
  case processing
  case stopped
  case error(String)

  var isActive: Bool {
    switch self {
    case .idle, .stopped: return false
    default: return true
    }
  }
}

/// Main floating cursor state machine
/// Mirrors the cursor avatar in open-clicky: follows mouse, can animate to targets,
/// displays voice state, and captures context for agents to act on.
@MainActor
final class FloatingCursor: NSObject, ObservableObject, Identifiable {
  enum AnimationState {
    case idle
    case pointing
    case flying
    case detecting
  }

  let id = "user-floating-cursor"

  // Position and rendering
  @Published var position: CGPoint = .zero
  @Published var isVisible: Bool = false
  @Published var animationState: AnimationState = .idle
  @Published var scale: CGFloat = 1.0
  @Published var rotationDegrees: CGFloat = 0

  // Voice state integration
  @Published var voiceState: VoiceStatus = .idle
  @Published var voiceActivity: String? = nil

  // Detected element under cursor
  @Published var hoveredElement: DetectedElement? = nil
  @Published var captureContext: CursorCapture? = nil

  // Annotations to render
  @Published var activeAnnotations: [AnnotationShape] = []

  // Avatar customization
  var avatarColor: NSColor = NSColor(
    red: 0.20, green: 0.60, blue: 1.00, alpha: 1
  )  // Default blue
  var avatarScale: CGFloat = 1.0
  var showLabel: Bool = false
  var label: String = "Cursor"

  // Auto-hide timer for ephemeral captions
  private var pendingHide: DispatchWorkItem? = nil
  static let autoHideDelay: TimeInterval = 5.0

  // Animation tracking
  private var flightAnimation: CABasicAnimation? = nil
  private var flightStartTime: CFTimeInterval = 0
  private var flightDuration: CFTimeInterval = 0
  private var flightCompletion: (() -> Void)? = nil

  override init() {
    super.init()
  }

  /// Show floating cursor (usually called once on app launch)
  func show() {
    guard !isVisible else { return }
    isVisible = true
    animationState = .idle
    cancelPendingHide()
  }

  /// Hide floating cursor
  func hide() {
    guard isVisible else { return }
    isVisible = false
    cancelPendingHide()
  }

  /// Update cursor position (called by mouse tracker 60Hz)
  func updatePosition(_ point: CGPoint) {
    position = point
    animationState = .idle
  }

  /// Animate cursor flying to a target location (when voice points at something)
  func flyTo(
    _ target: CGPoint, duration: TimeInterval = 0.6, completion: @escaping () -> Void = {}
  ) {
    let distance = hypot(target.x - position.x, target.y - position.y)
    let scaledDuration = min(duration, 1.5)  // Cap at 1.5s for very far distances

    animationState = .flying

    // Smooth easing: start slow, peak in middle, end slow
    let startTime = CACurrentMediaTime()
    let timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) {
      [weak self] _ in
      guard let self = self else { return }
      let elapsed = CACurrentMediaTime() - startTime
      let progress = min(elapsed / scaledDuration, 1.0)

      // Smoothstep easing (3t² - 2t³)
      let eased = progress * progress * (3 - 2 * progress)
      let newX = self.position.x + (target.x - self.position.x) * eased
      let newY = self.position.y + (target.y - self.position.y) * eased

      self.position = CGPoint(x: newX, y: newY)

      // Scale up at peak, down at end
      let scaleAtPeak = 1.2
      let scalePulse = 1 + sin(progress * .pi) * (scaleAtPeak - 1) * 0.2
      self.scale = scalePulse

      // Rotate toward target
      if progress < 1.0 {
        let angle = atan2(target.y - self.position.y, target.x - self.position.x)
        self.rotationDegrees = angle * 180 / .pi
      }

      if progress >= 1.0 {
        self.position = target
        self.scale = 1.0
        self.animationState = .pointing
        completion()
      }
    }

    RunLoop.main.add(timer, forMode: .common)
  }

  /// Point at a location with optional caption
  func pointAt(_ location: CGPoint, with note: String? = nil) {
    position = location
    animationState = .pointing

    if let note = note {
      print("[FloatingCursor] Pointing at \(location) — \(note)")
    }

    // Auto-hide after delay if not sticky
    cancelPendingHide()
    let work = DispatchWorkItem { [weak self] in
      self?.animationState = .idle
    }
    pendingHide = work
    DispatchQueue.main.asyncAfter(
      deadline: .now() + Self.autoHideDelay, execute: work
    )
  }

  /// Draw an annotation on screen (circle, rectangle, etc.)
  func annotate(with shape: AnnotationShape, autoFade: Bool = true) {
    activeAnnotations.append(shape)

    if autoFade {
      DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
        self?.activeAnnotations.removeAll { $0.id == shape.id }
      }
    }
  }

  /// Clear all annotations
  func clearAnnotations() {
    activeAnnotations.removeAll()
  }

  /// Update voice state (connected from VoiceController)
  func updateVoiceState(_ state: VoiceStatus, activity: String? = nil) {
    voiceState = state
    voiceActivity = activity
  }

  /// Set detected element info
  func setHoveredElement(_ element: DetectedElement?) {
    hoveredElement = element
  }

  /// Capture context at current position
  func captureContext(_ capture: CursorCapture?) {
    captureContext = capture
  }

  // MARK: - Private Helpers

  private func cancelPendingHide() {
    pendingHide?.cancel()
    pendingHide = nil
  }

  deinit {
    cancelPendingHide()
  }
}

// MARK: - Manager (can have multiple cursors in theory, but we primarily use one)

/// Manages the global floating cursor for the user.
/// In the future this could support multiple cursors (one for user, one per agent if needed).
@MainActor
final class FloatingCursorManager: NSObject, ObservableObject {
  static let shared = FloatingCursorManager()

  @Published var userCursor: FloatingCursor
  @Published var isEnabled: Bool = false

  private override init() {
    userCursor = FloatingCursor()
    super.init()
  }

  func enable() {
    isEnabled = true
    userCursor.show()
  }

  func disable() {
    isEnabled = false
    userCursor.hide()
  }

  func toggleVisibility() {
    isEnabled ? disable() : enable()
  }
}
