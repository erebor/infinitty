import SwiftUI

/// SwiftUI rendering of the floating cursor avatar (triangle + optional label)
/// openclicky's `ClickyTriangleShape` (spec 15-overlay §5.2), as a Shape.
///
/// This started life as a `Canvas`, which drew nothing inside the transparent
/// overlay panel; a plain Shape composites correctly and is what the spec
/// describes anyway. Geometry is copied verbatim — SwiftUI's y-down space is
/// the same space the spec's numbers are written in.
private struct ClickyTriangleShape: Shape {
  func path(in rect: CGRect) -> Path {
    let cx = rect.midX
    let cy = rect.midY
    let size = min(rect.width, rect.height) * 0.82
    let h = (size * 3.0.squareRoot()) / 2

    var path = Path()
    path.move(to: CGPoint(x: cx, y: cy + h * 0.56))
    path.addLine(to: CGPoint(x: cx - size / 2, y: cy - h * 0.44))
    path.addLine(to: CGPoint(x: cx + size / 2, y: cy - h * 0.44))
    path.closeSubpath()
    return path
  }
}

private struct FloatingCursorTriangle: View {
  let color: NSColor
  let isPointing: Bool
  let isFlying: Bool
  /// User size scale; openclicky clamps this to [0.65, 1.85].
  var sizeScale: CGFloat = 1.0
  /// 1.0 idle, ~1.3 at flight apex — drives the glow radius with it.
  var flightScale: CGFloat = 1.0
  /// Filled triangle, or the outline variant.
  var outlined: Bool = false

  /// openclicky spec §9.5: triangle avatars are 25x33 (48x52 is the *pet*
  /// sprite size). Anything bigger reads as a giant arrowhead.
  static let baseSize = CGSize(width: 25, height: 33)

  private var swatch: Color { Color(color) }

  var body: some View {
    Group {
      if outlined {
        ZStack {
          // Soft halo pass, then the crisp edge — spec §5.1.
          ClickyTriangleShape()
            .stroke(swatch.opacity(0.34), style: StrokeStyle(lineWidth: 8, lineJoin: .round))
            .blur(radius: 1.8)
          ClickyTriangleShape()
            .stroke(swatch, style: StrokeStyle(lineWidth: 3.2, lineJoin: .round))
        }
      } else {
        ClickyTriangleShape()
          .fill(swatch)
          .overlay(
            ClickyTriangleShape()
              .stroke(swatch.opacity(0.9), lineWidth: 1)
          )
      }
    }
    .frame(
      width: Self.baseSize.width * sizeScale,
      height: Self.baseSize.height * sizeScale
    )
    // Spec: opacity .86, radius 8 + (flightScale - 1) * 20, so the glow blooms
    // as the cursor swoops.
    .shadow(color: swatch.opacity(0.86), radius: 8 + (flightScale - 1.0) * 20)
  }
}

/// Voice state indicator (waveform or spinner)
private struct VoiceIndicator: View {
  let state: VoiceStatus
  let color: NSColor

  @State private var wavePhase: Double = 0

  var body: some View {
    Group {
      switch state {
      case .listening:
        HStack(spacing: 2) {
          ForEach(0..<3, id: \.self) { i in
            RoundedRectangle(cornerRadius: 1)
              .fill(Color(color))
              .frame(width: 3, height: CGFloat(4 + i * 3))
              .offset(y: CGFloat(-2 + sin(wavePhase + Double(i) * 0.3) * 2))
          }
        }
        .onAppear {
          withAnimation(.linear(duration: 0.8).repeatForever(autoreverses: true)) {
            wavePhase = .pi * 2
          }
        }

      case .processing:
        Circle()
          .trim(from: 0, to: 0.7)
          .stroke(Color(color), lineWidth: 2)
          .frame(width: 20, height: 20)
          .rotationEffect(.degrees(wavePhase))
          .onAppear {
            withAnimation(.linear(duration: 1).repeatForever(autoreverses: false)) {
              wavePhase = 360
            }
          }

      default:
        EmptyView()
      }
    }
    .frame(width: 30, height: 30)
  }
}

/// Caption bubble under cursor
private struct CaptionBubble: View {
  let text: String
  let color: NSColor
  let opacity: Double

  var body: some View {
    VStack(alignment: .center, spacing: 0) {
      Text(text)
        .font(.system(size: 12, weight: .semibold))
        .foregroundColor(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
          RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(Color(color))
        )

      // Small arrow pointing up
      Triangle()
        .fill(Color(color))
        .frame(width: 6, height: 4)
        .offset(y: -2)
    }
    .opacity(opacity)
    .shadow(color: Color.black.opacity(0.2), radius: 2, y: 1)
  }
}

/// Simple triangle shape for the pointer
private struct Triangle: Shape {
  func path(in rect: CGRect) -> Path {
    var path = Path()
    path.move(to: CGPoint(x: rect.midX, y: rect.minY))
    path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
    path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
    path.closeSubpath()
    return path
  }
}

/// Annotation shapes (circles, rectangles, scribbles)
private struct AnnotationShapeView: View {
  let shape: AnnotationShape

  var body: some View {
    Group {
      switch shape {
      case .circle(let center, let radius, let color):
        Circle()
          .stroke(Color(color), lineWidth: 2)
          .frame(width: radius * 2, height: radius * 2)
          .position(center)
          .animation(.easeOut(duration: 0.3), value: center)

      case .rectangle(let rect, let color):
        Rectangle()
          .stroke(Color(color), lineWidth: 2)
          .frame(width: rect.width, height: rect.height)
          .position(CGPoint(x: rect.midX, y: rect.midY))
          .animation(.easeOut(duration: 0.3), value: rect)

      case .scribble(let points, let color):
        Canvas { context, size in
          var path = Path()
          if let first = points.first {
            path.move(to: first)
            for point in points.dropFirst() {
              path.addLine(to: point)
            }
          }
          context.stroke(
            path,
            with: .color(Color(color)),
            lineWidth: 2
          )
        }

      case .line(let from, let to, let color):
        Canvas { context, size in
          var path = Path()
          path.move(to: from)
          path.addLine(to: to)
          context.stroke(
            path,
            with: .color(Color(color)),
            lineWidth: 2
          )
        }
      }
    }
  }
}

/// Main floating cursor rendering (like open-clicky's ClickyTriangleCursorView)
struct FloatingCursorLayer: View {
  @ObservedObject var cursor: FloatingCursor

  var body: some View {
    if cursor.isVisible {
      ZStack(alignment: .topLeading) {
        Color.clear

        // Main cursor avatar (triangle)
        FloatingCursorTriangle(
          color: cursor.avatarColor,
          isPointing: cursor.animationState == .pointing,
          isFlying: cursor.animationState == .flying,
          sizeScale: cursor.avatarScale,
          flightScale: cursor.scale
        )
        // ORDER MATTERS. scaleEffect/rotationEffect must be applied to the
        // avatar itself, BEFORE .position(). Applied after, they transform the
        // full-screen positioning layer instead: a 12° rotation about the
        // centre of a 3840-point canvas throws the avatar hundreds of points
        // away from the mouse and drags it further the further out you go.
        .scaleEffect(cursor.scale)
        // Baseline clockwise tilt (spec: triangleBaseRotationDegrees = 12).
        .rotationEffect(
          .degrees(FloatingCursor.triangleBaseRotationDegrees + cursor.rotationDegrees))
        // Sit to the bottom-right of the real pointer instead of underneath
        // it: the system arrow's hotspot is its top-left tip, so a centred
        // avatar covers the thing you're aiming with. The clearance comes from
        // the user's ACTUAL pointer size (Accessibility can scale it 1–4x), not
        // a fixed number.
        .position(
          x: cursor.position.x + cursor.pointerOffset.width
            + FloatingCursorTriangle.baseSize.width / 2 * cursor.avatarScale,
          y: cursor.position.y + cursor.pointerOffset.height
            + FloatingCursorTriangle.baseSize.height / 2 * cursor.avatarScale)
        // The bounce: spec §9.5 position animation while following the mouse.
        // A slower/heavier spring is what made it feel dead.
        .animation(
          cursor.animationState == .flying
            ? nil
            : .spring(response: 0.2, dampingFraction: 0.6, blendDuration: 0),
          value: cursor.position)
        .transition(.opacity)

        // Voice indicator (overlay on cursor)
        if cursor.voiceState.isActive {
          VoiceIndicator(state: cursor.voiceState, color: cursor.avatarColor)
            .position(CGPoint(x: cursor.position.x + 35, y: cursor.position.y + 5))
            .transition(.scale.combined(with: .opacity))
        }

        // Annotations (circles, rectangles, scribbles)
        ForEach(cursor.activeAnnotations, id: \.id) { annotation in
          AnnotationShapeView(shape: annotation)
        }

        // Optional caption/label
        if cursor.showLabel {
          CaptionBubble(
            text: cursor.label,
            color: cursor.avatarColor,
            opacity: 0.9
          )
          .position(CGPoint(x: cursor.position.x + 30, y: cursor.position.y + 35))
          .transition(.scale.combined(with: .opacity))
        }
      }
      .allowsHitTesting(false)
    }
  }
}

/// Installs the floating cursor overlay into an NSWindow (like open-clicky's approach)
final class FloatingCursorOverlayView: NSView {
  private let hosting: NSHostingView<FloatingCursorLayer>

  init(cursor: FloatingCursor) {
    hosting = NSHostingView(rootView: FloatingCursorLayer(cursor: cursor))
    super.init(frame: .zero)
    hosting.autoresizingMask = [.width, .height]

    if #available(macOS 13.0, *) {
      hosting.sizingOptions = []
    }

    addSubview(hosting)
    hosting.frame = bounds

    autoresizingMask = [.width, .height]
    wantsLayer = true
    layer?.backgroundColor = .clear
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is unavailable")
  }

  /// Never intercept clicks — this is a decoration layer only
  override func hitTest(_ point: NSPoint) -> NSView? {
    nil
  }

  override var acceptsFirstResponder: Bool {
    false
  }

  /// Install (or reuse) the overlay on a window, kept as topmost subview
  @discardableResult
  static func install(in window: NSWindow, cursor: FloatingCursor) -> FloatingCursorOverlayView? {
    guard let content = window.contentView else { return nil }

    if let existing = content.subviews.compactMap({ $0 as? FloatingCursorOverlayView }).first {
      existing.frame = content.bounds
      existing.removeFromSuperview()
      content.addSubview(existing, positioned: .above, relativeTo: nil)
      return existing
    }

    let overlay = FloatingCursorOverlayView(cursor: cursor)
    overlay.frame = content.bounds
    content.addSubview(overlay, positioned: .above, relativeTo: nil)
    return overlay
  }
}


/// Screen-wide overlay the cursor actually lives in.
///
/// The first cut hosted the avatar inside the terminal window's contentView,
/// which is why the cursor stopped at the app's edges and why its y axis was
/// inverted (AppKit view coords are y-up, SwiftUI's are y-down). This is a
/// borderless click-through panel sized to a whole screen, so the avatar can
/// follow the mouse anywhere — the same thing openclicky does per screen.
final class FloatingCursorOverlayWindow: NSPanel {
  private let hosting: NSHostingView<FloatingCursorLayer>
  private(set) var screenFrame: NSRect

  init(cursor: FloatingCursor) {
    let frame = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    hosting = NSHostingView(rootView: FloatingCursorLayer(cursor: cursor))
    screenFrame = frame
    super.init(
      contentRect: frame,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false)

    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    ignoresMouseEvents = true
    level = .screenSaver
    collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
    isReleasedWhenClosed = false
    if #available(macOS 13.0, *) { hosting.sizingOptions = [] }
    hosting.frame = NSRect(origin: .zero, size: frame.size)
    hosting.autoresizingMask = [.width, .height]
    contentView = hosting
    orderFrontRegardless()
  }

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  /// Follow the mouse across displays.
  func follow(_ screen: NSScreen) {
    guard screen.frame != screenFrame else { return }
    screenFrame = screen.frame
    setFrame(screen.frame, display: false)
  }
}
