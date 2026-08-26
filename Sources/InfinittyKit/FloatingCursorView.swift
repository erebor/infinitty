import SwiftUI

/// SwiftUI rendering of the floating cursor avatar (triangle + optional label)
private struct FloatingCursorTriangle: View {
  let color: NSColor
  let isPointing: Bool
  let isFlying: Bool

  var body: some View {
    Canvas { context, size in
      // Triangle pointing up by default
      let width = size.width
      let height = size.height
      let cx = width / 2
      let cy = height / 2

      // Triangle geometry: roughly 0.86 aspect
      let size_tri = min(width, height) * 0.82
      let h = (size_tri * sqrt(3)) / 2

      let top = CGPoint(x: cx, y: cy + h * 0.56)
      let bottomLeft = CGPoint(x: cx - size_tri / 2, y: cy - h * 0.44)
      let bottomRight = CGPoint(x: cx + size_tri / 2, y: cy - h * 0.44)

      var path = Path()
      path.move(to: top)
      path.addLine(to: bottomLeft)
      path.addLine(to: bottomRight)
      path.closeSubpath()

      // Filled + glowing shadow
      context.fill(path, with: .color(Color(color)))
      context.setBlendMode(.colorDodge)
      context.stroke(
        path,
        with: .color(Color(color).opacity(0.4)),
        lineWidth: 2
      )
    }
    .frame(width: 48, height: 52)
    .shadow(color: Color(color).opacity(0.6), radius: isFlying ? 12 : 6, y: 2)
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
          isFlying: cursor.animationState == .flying
        )
        .position(cursor.position)
        .scaleEffect(cursor.scale)
        .rotationEffect(.degrees(cursor.rotationDegrees), anchor: .center)
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: cursor.position)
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
