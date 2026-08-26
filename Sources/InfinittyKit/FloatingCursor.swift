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
    switch self {
    case .circle(let center, let radius, _):
      return "circle:\(center.x):\(center.y):\(radius)"
    case .rectangle(let rect, _):
      return "rectangle:\(rect.origin.x):\(rect.origin.y):\(rect.width):\(rect.height)"
    case .scribble(let points, _):
      return "scribble:" + points.map { "\($0.x):\($0.y)" }.joined(separator: ",")
    case .line(let from, let to, _):
      return "line:\(from.x):\(from.y):\(to.x):\(to.y)"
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

  /// openclicky spec: baseline clockwise tilt of triangle avatars.
  static let triangleBaseRotationDegrees: CGFloat = 12.0

  // Position and rendering
  @Published var position: CGPoint = .zero
  @Published var isVisible: Bool = false
  @Published var animationState: AnimationState = .idle
  @Published var scale: CGFloat = 1.0
  @Published var rotationDegrees: CGFloat = 0

  /// Offset from the real pointer hotspot, sized to the user's actual pointer.
  @Published var pointerOffset: CGSize = .zero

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
  private nonisolated(unsafe) var pendingHide: DispatchWorkItem? = nil
  static let autoHideDelay: TimeInterval = 5.0

  // Animation tracking
  private nonisolated(unsafe) var flightTimer: Timer?
  private var flightCompletion: ((Bool) -> Void)?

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

  /// A restrained idle orbit keeps the companion visibly alive around the
  /// real pointer without covering its hotspot or making precise pointing
  /// feel unstable.
  func updateFollowingMotion(at time: TimeInterval) {
    guard animationState == .idle else { return }
    let base = SystemPointerMetrics.companionOffset
    let phase = CGFloat(time * 1.45)
    pointerOffset = CGSize(
      width: base.width + cos(phase) * 3.5,
      height: base.height + sin(phase) * 3.5)
    rotationDegrees = sin(phase) * 7
  }

  /// Animate cursor flying to a target location (when voice points at something)
  func flyTo(
    _ target: CGPoint, duration: TimeInterval = 0.6,
    completion: @MainActor @escaping (Bool) -> Void = { _ in }
  ) {
    let scaledDuration = min(duration, 1.5)  // Cap at 1.5s for very far distances

    flightTimer?.invalidate()
    flightTimer = nil
    flightCompletion?(false)
    flightCompletion = completion
    cancelPendingHide()
    animationState = .flying

    // Interpolate from a FIXED start point. Lerping from `position` each tick
    // (what this did before) re-bases the easing every frame, so the swoop
    // decayed toward the target instead of arcing into it.
    let start = position
    let startTime = CACurrentMediaTime()
    let timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) {
      [weak self] timer in
      Task { @MainActor [weak self] in
        guard let self = self else { return }
        let elapsed = CACurrentMediaTime() - startTime
        let progress = min(elapsed / scaledDuration, 1.0)

        // Smoothstep easing (3t² - 2t³): slow out, fast middle, slow in.
        let eased = progress * progress * (3 - 2 * progress)
        self.position = CGPoint(
          x: start.x + (target.x - start.x) * eased,
          y: start.y + (target.y - start.y) * eased)

        // Spec: buddyFlightScale peaks near 1.3 mid-flight, and the glow radius
        // rides along with it.
        self.scale = 1 + sin(progress * .pi) * 0.3

        // Bank into the direction of travel, on top of the 12° base tilt.
        if progress < 1.0 {
          let angle = atan2(target.y - start.y, target.x - start.x)
          self.rotationDegrees = max(-25, min(25, angle * 180 / .pi * 0.25))
        }

        if progress >= 1.0 {
          timer.invalidate()
          self.flightTimer = nil
          self.position = target
          self.scale = 1.0
          self.rotationDegrees = 0
          self.animationState = .pointing
          let completion = self.flightCompletion
          self.flightCompletion = nil
          completion?(true)
        }
      }
    }

    RunLoop.main.add(timer, forMode: .common)
    flightTimer = timer
  }

  /// Point at a location with optional caption
  func pointAt(_ location: CGPoint, with note: String? = nil) {
    position = location
    animationState = .pointing

    if let note = note {
      label = note
      showLabel = true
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

  /// Resume ordinary mouse-following after a scripted point/annotation tour.
  func resumeFollowing(at point: CGPoint) {
    cancelPendingHide()
    flightTimer?.invalidate()
    flightTimer = nil
    flightCompletion?(false)
    flightCompletion = nil
    position = point
    animationState = .idle
    scale = 1
    rotationDegrees = 0
    showLabel = false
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
    // pendingHide is nonisolated(unsafe): deinit is not main-actor isolated,
    // and the object is already unreachable here so no one else can race it.
    pendingHide?.cancel()
    flightTimer?.invalidate()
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
