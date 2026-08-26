import AppKit

/// Installs and manages the floating cursor system for the Infinitty app.
/// Call this from App.swift during window setup.
@MainActor
final class FloatingCursorIntegration: NSObject {
  private weak var window: NSWindow?
  private var tracker: CursorMouseTracker?
  private var overlay: FloatingCursorOverlayView?

  private let cursor = FloatingCursorManager.shared.userCursor

  /// Install the floating cursor in a window
  static func installIn(_ window: NSWindow) {
    let integration = FloatingCursorIntegration()
    integration.window = window
    integration.install()
    // Keep a reference to prevent early deallocation
    objc_setAssociatedObject(
      window, &FloatingCursorIntegrationKey, integration, .OBJC_ASSOCIATION_RETAIN
    )
  }

  private func install() {
    guard let window = window, let contentView = window.contentView else { return }

    // 1. Install the overlay view (renders cursor, annotations, voice indicators)
    overlay = FloatingCursorOverlayView.install(in: window, cursor: cursor)

    // 2. Install mouse tracker (polls cursor position, updates floating cursor)
    tracker = CursorMouseTracker()
    tracker?.cursor = cursor
    tracker?.contentView = contentView
    tracker?.window = window

    // 3. Start tracking
    tracker?.startTracking()

    // 4. Enable the cursor
    FloatingCursorManager.shared.enable()

    print("[FloatingCursor] Installed in window: \(window.title)")
  }

  deinit {
    tracker?.stopTracking()
  }
}

// Key for associated object storage
private var FloatingCursorIntegrationKey: Int = 0

// MARK: - Voice State Bridge (for future VoiceController integration)

extension FloatingCursorManager {
  /// Called from VoiceController when voice state changes
  func updateVoiceState(_ state: VoiceStatus, activity: String? = nil) {
    userCursor.updateVoiceState(state, activity: activity)
  }

  /// Called from voice tool handlers to make cursor point at things
  func pointAtDetectedElement(
    _ element: DetectedElement, with caption: String? = nil
  ) {
    let center = CGPoint(x: element.bounds.midX, y: element.bounds.midY)
    userCursor.flyTo(center, duration: 0.5) {
      self.userCursor.pointAt(center, with: caption)
    }
  }

  /// Called from voice tools to annotate screen
  func annotateElement(
    _ element: DetectedElement, shape: AnnotationShape
  ) {
    userCursor.annotate(with: shape, autoFade: true)
  }
}

// MARK: - Settings Integration

/// Settings keys for floating cursor behavior
enum FloatingCursorSettingKey: String {
  case enabled = "FloatingCursorEnabled"
  case avatarColor = "FloatingCursorAvatarColor"
  case avatarScale = "FloatingCursorAvatarScale"
  case voiceProviderName = "FloatingCursorVoiceProvider"
  case showVoiceTranscript = "FloatingCursorShowTranscript"
}

// MARK: - Keyboard Shortcuts

/// Can be wired up to key events in App.swift
extension FloatingCursorManager {
  /// Toggle cursor visibility (e.g., Cmd+Shift+C)
  func handleToggleCursorKey() {
    toggleVisibility()
  }

  /// Clear all annotations (e.g., Cmd+Shift+K)
  func handleClearAnnotationsKey() {
    userCursor.clearAnnotations()
  }

  /// Trigger voice (e.g., Cmd+Shift+V to start listening)
  // (Actual voice start would be in VoiceController)
  func handleVoiceKey() {
    print("[FloatingCursor] Voice key pressed — would start voice session")
  }
}
