import AppKit

/// Installs and manages the floating cursor system for the Infinitty app.
/// Call this from App.swift during window setup.
@MainActor
final class FloatingCursorIntegration: NSObject {
    /// The app gets exactly ONE overlay panel and ONE mouse tracker.
    /// Installing per-window (the first cut) stacked a full-screen panel and a
    /// 60Hz tracker every single time, so you saw several avatars drifting apart
    /// and the whole thing appeared to grow.
    private static var shared: FloatingCursorIntegration?

    private var overlay: FloatingCursorOverlayWindow?
    // nonisolated(unsafe) so deinit can reach it; the stop itself hops to main.
    private nonisolated(unsafe) var tracker: CursorMouseTracker?

    private let cursor = FloatingCursorManager.shared.userCursor

    /// Idempotent: safe to call on every window creation and every voice start.
    static func installIn(_ window: NSWindow) {
        if let existing = shared {
            existing.overlay?.orderFrontRegardless()
            return
        }
        let integration = FloatingCursorIntegration()
        integration.install()
        shared = integration
    }

    /// Tear the overlay down (cursor disabled in settings).
    static func uninstall() {
        shared?.overlay?.orderOut(nil)
        shared?.overlay?.close()
        shared?.tracker?.stopTracking()
        shared = nil
    }

    private func install() {
        // A screen-wide click-through panel, not a subview of the terminal —
        // the cursor has to be able to leave the app.
        let panel = FloatingCursorOverlayWindow(cursor: cursor)
        overlay = panel

        let tracker = CursorMouseTracker()
        tracker.cursor = cursor
        tracker.overlayWindow = panel
        tracker.startTracking()
        self.tracker = tracker

        FloatingCursorManager.shared.enable()

    }

    deinit {
        if let tracker {
            DispatchQueue.main.async { tracker.stopTracking() }
        }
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
