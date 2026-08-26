import AppKit

/// Tracks the user's mouse position in real-time and updates the floating cursor.
/// Polls the system cursor position at ~60Hz, similar to open-clicky's approach.
/// This is necessary because a WebView (or embedded SwiftUI) can't easily access global
/// mouse position across the entire macOS screen while respecting Spaces.
@MainActor
final class CursorMouseTracker: NSObject {
  weak var cursor: FloatingCursor?
  weak var contentView: NSView?
  weak var window: NSWindow?

  private var displayLink: CVDisplayLink?
  private var lastPosition: CGPoint = .zero
  private var isTracking: Bool = false

  deinit {
    stopTracking()
  }

  /// Begin tracking mouse position
  func startTracking() {
    guard !isTracking else { return }
    isTracking = true

    // Use CVDisplayLink for smooth 60Hz polling (synchronized with display refresh)
    var displayLink: CVDisplayLink?
    let result = CVDisplayLinkCreateWithActiveCGDisplay(&displayLink)

    guard result == kCVReturnSuccess, let link = displayLink else {
      // Fallback to Timer if CVDisplayLink isn't available
      startWithTimer()
      return
    }

    // Set up callback
    let displayLinkHandle = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
    CVDisplayLinkSetOutputCallback(
      link,
      { _, _, _, _, _, displayLinkHandle in
        let trackerPtr = Unmanaged<CursorMouseTracker>.fromOpaque(displayLinkHandle!)
        trackerPtr.takeUnretainedValue().updatePosition()
        return kCVReturnSuccess
      },
      displayLinkHandle
    )

    self.displayLink = link
    CVDisplayLinkStart(link)
  }

  /// Stop tracking mouse position
  func stopTracking() {
    guard isTracking else { return }
    isTracking = false

    if let link = displayLink {
      CVDisplayLinkStop(link)
    }
    displayLink = nil
  }

  // MARK: - Private

  /// Fallback to Timer-based polling if CVDisplayLink isn't available
  private func startWithTimer() {
    let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
      self?.updatePosition()
    }
    RunLoop.main.add(timer, forMode: .common)
    // Keep a reference (usually the timer is retained by RunLoop)
  }

  /// Poll system cursor and update floating cursor position
  private func updatePosition() {
    guard let cursor = cursor, let window = window else { return }

    let screenPoint = NSEvent.mouseLocation
    guard let contentView = contentView else { return }

    // Convert from screen coordinates to window's content view coordinates
    let windowRect = window.convertFromScreen(NSRect(origin: screenPoint, size: .zero))
    let localPoint = contentView.convert(windowRect.origin, from: nil)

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
  weak var contentView: NSView?

  private var trackingArea: NSTrackingArea?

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

  override func mouseMoved(with event: NSEvent) {
    guard let contentView = contentView else { return }
    let localPoint = contentView.convert(event.locationInWindow, from: nil)
    cursor?.updatePosition(localPoint)
  }

  override func mouseEntered(with event: NSEvent) {
    cursor?.show()
  }

  override func mouseExited(with event: NSEvent) {
    cursor?.hide()
  }

  deinit {
    remove()
  }
}
