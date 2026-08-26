import AppKit

/// Tracks the user's mouse position in real-time and updates the floating cursor.
/// Polls the system cursor position at ~60Hz, similar to open-clicky's approach.
/// This is necessary because a WebView (or embedded SwiftUI) can't easily access global
/// mouse position across the entire macOS screen while respecting Spaces.
@MainActor
final class CursorMouseTracker: NSObject {
  weak var cursor: FloatingCursor?
  weak var overlayWindow: FloatingCursorOverlayWindow?

  // nonisolated(unsafe) so deinit (which is not main-actor isolated) can stop it.
  private nonisolated(unsafe) var pollTimer: Timer?
  private var lastPosition: CGPoint = .zero
  private var isTracking: Bool = false

  deinit {
    pollTimer?.invalidate()
  }

  /// Begin tracking mouse position
  func startTracking() {
    guard !isTracking else { return }
    isTracking = true
    startWithTimer()
  }

  /// Stop tracking mouse position
  func stopTracking() {
    guard isTracking else { return }
    isTracking = false
    pollTimer?.invalidate()
    pollTimer = nil
  }

  // MARK: - Private

  /// Poll the system cursor on the main run loop at ~60Hz.
  /// (CVDisplayLink is unavailable to Swift on current SDKs, so this is the only path.)
  private func startWithTimer() {
    let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.updatePosition() }
    }
    RunLoop.main.add(timer, forMode: .common)
    pollTimer = timer
  }

  /// Poll system cursor and update floating cursor position
  private func updatePosition() {
    guard let cursor = cursor else { return }

    // Scripted voice flights own the avatar until they point and return.
    // Updating from the real mouse here used to cancel every flight on the
    // next 60 Hz tick. Annotations have their own screen coordinates and must
    // not freeze the real-pointer follower for their full fade duration.
    guard cursor.animationState == .idle else { return }

    let screenPoint = NSEvent.mouseLocation
    let screen =
      NSScreen.screens.first { $0.frame.contains(screenPoint) } ?? NSScreen.main
    guard let screen else { return }
    overlayWindow?.follow(screen)

    // NSEvent.mouseLocation is screen coords with the origin bottom-left;
    // SwiftUI draws y-down. Flipping here — once — is what stops the avatar
    // travelling down the screen when the mouse goes up.
    let frame = screen.frame
    let localPoint = CGPoint(
      x: screenPoint.x - frame.minX,
      y: frame.maxY - screenPoint.y)
    cursor.updateFollowingMotion(at: ProcessInfo.processInfo.systemUptime)

    // Only update if position changed to avoid excessive redraws
    let delta = hypot(localPoint.x - lastPosition.x, localPoint.y - lastPosition.y)
    if delta > 0.5 {
      lastPosition = localPoint
      cursor.updatePosition(localPoint)
    }
  }
}

/// Optional: Gesture-based tracker for when the window has focus
/// (more efficient than polling, but only works when window is active)
@MainActor
final class CursorMouseTrackerGesture: NSObject {
  weak var cursor: FloatingCursor?
  nonisolated(unsafe) weak var contentView: NSView?

  private nonisolated(unsafe) var trackingArea: NSTrackingArea?

  private struct TrackingAreaRemoval: @unchecked Sendable {
    let view: NSView
    let area: NSTrackingArea
  }

  /// Install gesture tracking on a view
  func installOn(_ view: NSView) {
    contentView = view
    let trackingArea = NSTrackingArea(
      rect: view.bounds,
      options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
      owner: self,
      userInfo: nil
    )
    view.addTrackingArea(trackingArea)
    self.trackingArea = trackingArea
  }

  func remove() {
    if let area = trackingArea, let view = contentView {
      view.removeTrackingArea(area)
    }
    trackingArea = nil
  }

  @objc func mouseMoved(with event: NSEvent) {
    guard let contentView = contentView else { return }
    let localPoint = contentView.convert(event.locationInWindow, from: nil)
    cursor?.updatePosition(localPoint)
  }

  @objc func mouseEntered(with event: NSEvent) {
    cursor?.show()
  }

  @objc func mouseExited(with event: NSEvent) {
    cursor?.hide()
  }

  deinit {
    // deinit is not main-actor isolated; hand the AppKit work back to main.
    if let area = trackingArea, let view = contentView {
      let removal = TrackingAreaRemoval(view: view, area: area)
      DispatchQueue.main.async { removal.view.removeTrackingArea(removal.area) }
    }
  }
}
