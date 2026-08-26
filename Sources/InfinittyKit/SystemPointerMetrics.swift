import AppKit

/// How big the user's actual mouse pointer is, so the companion can sit beside
/// it instead of under it.
///
/// macOS scales the pointer through Accessibility ▸ Pointer ▸ Pointer size,
/// stored as `mouseDriverCursorSize` in the `com.apple.universalaccess` domain
/// (1.0 = normal, up to ~4.0). `NSCursor.arrow.image.size` does NOT reflect
/// that scale, so the multiplier has to be read separately — a hard-coded
/// offset puts the avatar under the pointer for anyone who has enlarged it.
@MainActor
enum SystemPointerMetrics {
  /// The arrow at 1x: roughly 17x24pt of artwork from the hotspot down-right.
  private static let baseArrow = CGSize(width: 17, height: 24)

  private static var cachedScale: CGFloat = 1
  private static var lastRead: CFTimeInterval = 0

  /// Accessibility pointer scale, re-read at most once a second so the avatar
  /// keeps up if the slider moves while Infinitty is running.
  static var scale: CGFloat {
    let now = CACurrentMediaTime()
    if now - lastRead > 1 {
      lastRead = now
      let stored =
        UserDefaults(suiteName: "com.apple.universalaccess")?
        .double(forKey: "mouseDriverCursorSize") ?? 0
      cachedScale = stored > 0 ? CGFloat(stored) : 1
    }
    return cachedScale
  }

  /// Size of the visible pointer, in points.
  static var arrowSize: CGSize {
    let image = NSCursor.arrow.image.size
    let base = (image.width > 0 && image.height > 0) ? image : baseArrow
    let scale = self.scale
    return CGSize(width: base.width * scale, height: base.height * scale)
  }

  /// Where the companion's top-left should sit relative to the pointer hotspot
  /// so it clears the arrow without drifting miles away from it.
  static var companionOffset: CGSize {
    let arrow = arrowSize
    return CGSize(width: arrow.width * 0.62, height: arrow.height * 0.62)
  }
}
