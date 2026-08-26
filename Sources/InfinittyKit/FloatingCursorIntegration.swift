import AppKit

enum FloatingCursorSemanticAction: String {
    case show
    case move
    case hide
    case remove
}

struct FloatingCursorSemanticRequest: Equatable {
    let action: FloatingCursorSemanticAction
    let point: CGPoint?
    let caption: String?

    init(arguments: [String: Any]) throws {
        let raw = (arguments["action"] as? String)
            ?? (arguments["operation"] as? String)
            ?? "show"
        guard let action = FloatingCursorSemanticAction(rawValue: raw.lowercased()) else {
            throw NSError(
                domain: "FloatingCursorIntegration", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Unknown cursor action: \(raw)"])
        }
        self.action = action
        caption = (arguments["caption"] as? String) ?? (arguments["note"] as? String)
        let x = Self.number(arguments["x"])
        let y = Self.number(arguments["y"])
        guard (x == nil) == (y == nil) else {
            throw NSError(
                domain: "FloatingCursorIntegration", code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Cursor coordinates require both x and y"])
        }
        point = x.flatMap { x in y.map { CGPoint(x: x, y: $0) } }
        if action == .move, point == nil {
            throw NSError(
                domain: "FloatingCursorIntegration", code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Moving the cursor requires x and y"])
        }
    }

    private static func number(_ value: Any?) -> CGFloat? {
        if let value = value as? NSNumber { return CGFloat(value.doubleValue) }
        if let value = value as? Double { return CGFloat(value) }
        if let value = value as? Int { return CGFloat(value) }
        return nil
    }
}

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
    private var tourGeneration = 0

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
        cancelActiveTour()
        shared?.overlay?.orderOut(nil)
        shared?.overlay?.close()
        shared?.tracker?.stopTracking()
        shared = nil
    }

    static func cancelActiveTour() {
        guard let integration = shared else { return }
        integration.tourGeneration += 1
        let mouse = NSEvent.mouseLocation
        integration.prepareOverlay(for: mouse)
        integration.cursor.resumeFollowing(
            at: CursorGeometry.overlayPoint(fromScreen: mouse))
    }

    /// Stable semantic entry point shared by realtime voice and canonical
    /// presence operations. Coordinates are AppKit global screen coordinates.
    static func perform(_ request: FloatingCursorSemanticRequest) -> [String: Any] {
        guard let integration = shared else {
            return ["ok": false, "error": "The floating cursor is disabled"]
        }
        switch request.action {
        case .show:
            if let point = request.point {
                guard Self.point(
                    atAppKitScreenPoint: point,
                    caption: request.caption ?? "Here") else {
                    return coordinateFailure()
                }
            } else {
                let mouse = NSEvent.mouseLocation
                guard integration.prepareOverlay(for: mouse) else {
                    return coordinateFailure()
                }
                let overlayPoint = CursorGeometry.overlayPoint(fromScreen: mouse)
                integration.cursor.resumeFollowing(at: overlayPoint)
                integration.cursor.show()
                if let caption = request.caption, !caption.isEmpty {
                    integration.cursor.pointAt(overlayPoint, with: caption)
                }
            }
        case .move:
            guard let point = request.point else {
                return ["ok": false, "error": "Moving the cursor requires x and y"]
            }
            guard Self.point(
                atAppKitScreenPoint: point,
                caption: request.caption ?? "Here") else {
                return coordinateFailure()
            }
        case .hide:
            cancelActiveTour()
            integration.cursor.hide()
        case .remove:
            cancelActiveTour()
            integration.cursor.clearAnnotations()
            integration.cursor.hide()
        }
        var result: [String: Any] = [
            "ok": true,
            "action": request.action.rawValue,
            "color": "blue",
        ]
        if let point = request.point {
            result["point"] = ["x": point.x, "y": point.y]
        }
        if let caption = request.caption { result["caption"] = caption }
        return result
    }

    private static func coordinateFailure() -> [String: Any] {
        ["ok": false, "error": "Cursor coordinate is outside every display"]
    }

    /// Fly to a target expressed in Quartz global coordinates, pause with a
    /// caption, then swoop back to the user's real pointer.
    @discardableResult
    static func point(
        at target: VoiceScreenTarget, caption: String,
        onArrival: ((Bool) -> Void)? = nil
    ) -> Bool {
        guard let appKitPoint = VoiceScreenCoordinateMapper.appKitPoint(
            fromQuartz: target.quartzPoint) else { return false }
        return point(
            atAppKitScreenPoint: appKitPoint, caption: caption, onArrival: onArrival)
    }

    @discardableResult
    static func point(
        atAppKitScreenPoint point: CGPoint, caption: String,
        onArrival: ((Bool) -> Void)? = nil
    ) -> Bool {
        guard let integration = shared,
              integration.prepareOverlay(for: point) else { return false }
        let overlayPoint = CursorGeometry.overlayPoint(fromScreen: point)
        let cursor = integration.cursor
        let tour = integration.beginTour()
        cursor.show()
        cursor.flyTo(overlayPoint, duration: 0.62) { arrived in
            guard arrived else { onArrival?(false); return }
            cursor.pointAt(overlayPoint, with: caption)
            onArrival?(true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                integration.returnToUserPointer(ifCurrent: tour)
            }
        }
        return true
    }

    /// Point at a rect that is already local to the active overlay (the
    /// in-process NSView detector returns this coordinate space).
    @discardableResult
    static func point(
        atOverlayRect rect: CGRect, caption: String,
        onArrival: ((Bool) -> Void)? = nil
    ) -> Bool {
        guard let integration = shared else { return false }
        if let screen = NSApp.keyWindow?.screen { integration.overlay?.follow(screen) }
        let target = CGPoint(x: rect.midX, y: rect.midY)
        let cursor = integration.cursor
        let tour = integration.beginTour()
        cursor.show()
        cursor.flyTo(target, duration: 0.55) { arrived in
            guard arrived else { onArrival?(false); return }
            cursor.pointAt(target, with: caption)
            onArrival?(true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                integration.returnToUserPointer(ifCurrent: tour)
            }
        }
        return true
    }

    static func pointBeforeAction(at target: VoiceScreenTarget, caption: String) async -> Bool {
        await withCheckedContinuation { continuation in
            guard point(
                at: target, caption: caption,
                onArrival: { continuation.resume(returning: $0) }) else {
                continuation.resume(returning: false)
                return
            }
        }
    }

    static func pointBeforeAction(
        atAppKitScreenPoint point: CGPoint, caption: String
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            guard Self.point(
                atAppKitScreenPoint: point, caption: caption,
                onArrival: { continuation.resume(returning: $0) }) else {
                continuation.resume(returning: false)
                return
            }
        }
    }

    static func pointBeforeAction(atOverlayRect rect: CGRect, caption: String) async -> Bool {
        await withCheckedContinuation { continuation in
            guard point(
                atOverlayRect: rect, caption: caption,
                onArrival: { continuation.resume(returning: $0) }) else {
                continuation.resume(returning: false)
                return
            }
        }
    }

    static func annotate(
        target: VoiceScreenTarget, shape: String, caption: String?
    ) throws {
        guard let appKitRect = VoiceScreenCoordinateMapper.appKitRect(
            fromQuartz: target.quartzRect), let integration = shared else {
            throw NSError(
                domain: "FloatingCursorIntegration", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "The floating cursor is disabled"])
        }
        guard integration.prepareOverlay(for: CGPoint(
            x: appKitRect.midX, y: appKitRect.midY)) else {
            throw NSError(
                domain: "FloatingCursorIntegration", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Annotation coordinates are outside every display"])
        }
        try annotate(
            overlayRect: CursorGeometry.overlayRect(fromScreen: appKitRect),
            shape: shape, caption: caption ?? target.label)
    }

    static func annotate(
        appKitScreenRect rect: CGRect, shape: String, caption: String?
    ) throws {
        guard let integration = shared else {
            throw NSError(
                domain: "FloatingCursorIntegration", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "The floating cursor is disabled"])
        }
        guard integration.prepareOverlay(for: CGPoint(x: rect.midX, y: rect.midY)) else {
            throw NSError(
                domain: "FloatingCursorIntegration", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Annotation coordinates are outside every display"])
        }
        try annotate(
            overlayRect: CursorGeometry.overlayRect(fromScreen: rect),
            shape: shape, caption: caption)
    }

    /// Draw exact points expressed in AppKit global screen coordinates. This
    /// is the canonical pane-annotation seam used by MCP and voice commands.
    static func annotate(
        appKitScreenPoints points: [CGPoint], shape: String, caption: String?
    ) throws {
        guard let integration = shared, points.count >= 2 else {
            throw NSError(
                domain: "FloatingCursorIntegration", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "The floating cursor is disabled"])
        }
        let bounds = points.dropFirst().reduce(
            CGRect(origin: points[0], size: .zero)
        ) { $0.union(CGRect(origin: $1, size: .zero)) }
        guard integration.prepareOverlay(for: CGPoint(
            x: bounds.midX, y: bounds.midY)) else {
            throw NSError(
                domain: "FloatingCursorIntegration", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Annotation coordinates are outside every display"])
        }
        let overlayPoints = points.map(CursorGeometry.overlayPoint(fromScreen:))
        let overlayBounds = overlayPoints.dropFirst().reduce(
            CGRect(origin: overlayPoints[0], size: .zero)
        ) { $0.union(CGRect(origin: $1, size: .zero)) }.insetBy(dx: -8, dy: -8)
        let color = NSColor(
            calibratedRed: 0.49, green: 0.23, blue: 0.93, alpha: 1)
        let annotation: AnnotationShape
        switch shape.lowercased() {
        case "circle":
            annotation = .circle(
                center: CGPoint(x: overlayBounds.midX, y: overlayBounds.midY),
                radius: max(overlayBounds.width, overlayBounds.height) / 2,
                color: color)
        case "rectangle":
            annotation = .rectangle(overlayBounds, color: color)
        case "line":
            annotation = .line(
                from: overlayPoints[0], to: overlayPoints[overlayPoints.count - 1],
                color: color)
        case "scribble":
            annotation = .scribble(overlayPoints, color: color)
        default:
            throw NSError(
                domain: "FloatingCursorIntegration", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Unknown annotation shape: \(shape)"])
        }
        let cursor = integration.cursor
        let tour = integration.beginTour()
        cursor.show()
        cursor.annotate(with: annotation, autoFade: true)
        let target = CGPoint(x: overlayBounds.midX, y: overlayBounds.midY)
        cursor.flyTo(target, duration: 0.52) { arrived in
            guard arrived else { return }
            cursor.pointAt(target, with: caption)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                integration.returnToUserPointer(ifCurrent: tour)
            }
        }
    }

    static func annotate(
        overlayRect rect: CGRect, shape: String, caption: String?
    ) throws {
        guard let integration = shared else {
            throw NSError(
                domain: "FloatingCursorIntegration", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "The floating cursor is disabled"])
        }
        let cursor = integration.cursor
        let tour = integration.beginTour()
        let expanded = rect.insetBy(dx: -8, dy: -8)
        let color = NSColor(
            calibratedRed: 0.49, green: 0.23, blue: 0.93, alpha: 1)
        let annotation: AnnotationShape
        switch shape.lowercased() {
        case "circle":
            annotation = .circle(
                center: CGPoint(x: expanded.midX, y: expanded.midY),
                radius: max(expanded.width, expanded.height) / 2, color: color)
        case "rectangle":
            annotation = .rectangle(expanded, color: color)
        case "line":
            annotation = .line(
                from: cursor.position,
                to: CGPoint(x: expanded.midX, y: expanded.midY), color: color)
        case "scribble":
            annotation = .scribble(scribblePoints(around: expanded), color: color)
        default:
            throw NSError(
                domain: "FloatingCursorIntegration", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Unknown annotation shape: \(shape)"])
        }
        cursor.show()
        cursor.annotate(with: annotation, autoFade: true)
        let target = CGPoint(x: expanded.midX, y: expanded.midY)
        cursor.flyTo(target, duration: 0.52) { arrived in
            guard arrived else { return }
            cursor.pointAt(target, with: caption)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                integration.returnToUserPointer(ifCurrent: tour)
            }
        }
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

    @discardableResult
    private func prepareOverlay(for appKitPoint: CGPoint) -> Bool {
        guard appKitPoint.x.isFinite, appKitPoint.y.isFinite,
              let screen = NSScreen.screens.first(where: {
                  $0.frame.contains(appKitPoint)
              }) else { return false }
        overlay?.follow(screen)
        return true
    }

    private func beginTour() -> Int {
        tourGeneration += 1
        return tourGeneration
    }

    private func returnToUserPointer(ifCurrent generation: Int) {
        guard generation == tourGeneration else { return }
        let mouse = NSEvent.mouseLocation
        prepareOverlay(for: mouse)
        let target = CursorGeometry.overlayPoint(fromScreen: mouse)
        cursor.flyTo(target, duration: 0.48) { [weak self] arrived in
            guard arrived else { return }
            self?.cursor.resumeFollowing(at: target)
        }
    }

    private static func scribblePoints(around rect: CGRect) -> [CGPoint] {
        let steps = 34
        return (0...steps).map { index in
            let angle = CGFloat(index) / CGFloat(steps) * .pi * 2
            let wobble = CGFloat(index % 3 - 1) * 2
            return CGPoint(
                x: rect.midX + cos(angle) * (rect.width / 2 + wobble),
                y: rect.midY + sin(angle) * (rect.height / 2 + wobble))
        }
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
    userCursor.flyTo(center, duration: 0.5) { arrived in
      guard arrived else { return }
      self.userCursor.pointAt(center, with: caption ?? element.content)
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
