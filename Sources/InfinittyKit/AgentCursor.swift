import AppKit
import SwiftUI

/// A single agent's virtual cursor: a pointer plus a name label, drawn inside
/// the Infinitty window so an agent can point at things while it explains them.
///
/// This is deliberately *not* the system pointer. There is only one of those,
/// it belongs to the human, and moving it would fight them. These are painted,
/// there can be as many as there are agents, and they never intercept a click.
@MainActor
final class AgentCursor: NSObject, ObservableObject, Identifiable {
    let id: String  // Agent ID
    let name: String  // Agent display name
    let color: NSColor

    /// Position in the window content view's coordinate space.
    @Published var position: CGPoint = .zero
    @Published var isVisible: Bool = false
    /// Optional short caption shown under the name ("this button").
    @Published var note: String?
    /// The window whose content coordinate space owns `position`.
    /// Kept as identity rather than a retained NSWindow so parked cursors do
    /// not extend a closed window's lifetime.
    private(set) var ownerWindowID: ObjectIdentifier?

    /// Pending auto-hide. Held so a re-point cancels the previous one —
    /// otherwise a cursor moved twice still vanishes 3s after the *first* show,
    /// which is exactly mid-explanation.
    private var pendingHide: DispatchWorkItem?

    /// How long a cursor lingers before fading on its own.
    static let autoHideDelay: TimeInterval = 6.0

    init(id: String, name: String, color: NSColor) {
        self.id = id
        self.name = name
        self.color = color
        super.init()
    }

    /// Point at a position in window coordinates and linger briefly.
    /// Pass `sticky` to stay put until explicitly hidden.
    func show(at position: CGPoint, note: String? = nil, sticky: Bool = false) {
        self.position = position
        self.note = note
        self.isVisible = true

        pendingHide?.cancel()
        pendingHide = nil
        guard !sticky else { return }

        let work = DispatchWorkItem { [weak self] in self?.hide() }
        pendingHide = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.autoHideDelay, execute: work)
    }

    func move(to window: NSWindow) {
        ownerWindowID = ObjectIdentifier(window)
    }

    /// Hide the cursor.
    func hide() {
        pendingHide?.cancel()
        pendingHide = nil
        isVisible = false
        note = nil
    }
}

/// Manages every agent cursor shown in the app.
@MainActor
final class AgentCursorManager: NSObject, ObservableObject {
    static let shared = AgentCursorManager()

    @Published var cursors: [AgentCursor] = []

    private var cursorsByID: [String: AgentCursor] = [:]
    private var assignedColors = 0

    /// Register an agent, assigning it the next palette colour on first sight.
    /// Returns the existing cursor if the agent already has one.
    @discardableResult
    func registerCursor(for agentID: String, name: String) -> AgentCursor {
        if let existing = cursorsByID[agentID] { return existing }
        let cursor = AgentCursor(
            id: agentID, name: name, color: Self.color(at: assignedColors))
        assignedColors += 1
        cursorsByID[agentID] = cursor
        cursors.append(cursor)
        return cursor
    }

    func cursor(for agentID: String) -> AgentCursor? { cursorsByID[agentID] }

    /// Show a cursor at a window-space position.
    func showCursor(
        for agentID: String,
        in window: NSWindow,
        at position: CGPoint,
        note: String? = nil,
        sticky: Bool = false
    ) {
        guard let cursor = cursorsByID[agentID] else { return }
        let ownerChanged = cursor.ownerWindowID != ObjectIdentifier(window)
        cursor.move(to: window)
        if ownerChanged {
            // Cursor layers filter by ownership. Notify every installed layer
            // before publishing the new window-local position so the cursor
            // cannot remain rendered in its previous window.
            objectWillChange.send()
        }
        cursor.show(at: position, note: note, sticky: sticky)
    }

    func cursors(in window: NSWindow) -> [AgentCursor] {
        let windowID = ObjectIdentifier(window)
        return cursors.filter { $0.ownerWindowID == windowID }
    }

    func hideCursor(for agentID: String) { cursorsByID[agentID]?.hide() }

    func hideAll() { cursors.forEach { $0.hide() } }

    func removeCursor(for agentID: String) {
        if cursorsByID.removeValue(forKey: agentID) != nil {
            cursors.removeAll { $0.id == agentID }
        }
    }

    /// Distinct, readable-on-dark colours, handed out in order.
    static func color(at index: Int) -> NSColor {
        let colors: [NSColor] = [
            NSColor(red: 0.20, green: 0.60, blue: 1.00, alpha: 1),  // Blue
            NSColor(red: 1.00, green: 0.50, blue: 0.20, alpha: 1),  // Orange
            NSColor(red: 0.80, green: 0.20, blue: 0.80, alpha: 1),  // Purple
            NSColor(red: 0.20, green: 0.80, blue: 0.40, alpha: 1),  // Green
            NSColor(red: 1.00, green: 0.20, blue: 0.20, alpha: 1),  // Red
            NSColor(red: 0.20, green: 0.80, blue: 0.80, alpha: 1),  // Cyan
        ]
        return colors[index % colors.count]
    }
}

/// One agent's pointer and label.
private struct AgentCursorView: View {
    @ObservedObject var cursor: AgentCursor

    var body: some View {
        if cursor.isVisible {
            HStack(alignment: .top, spacing: 4) {
                arrow
                label
            }
            .position(cursor.position)
            .transition(.opacity)
            .animation(.spring(response: 0.32, dampingFraction: 0.78),
                       value: cursor.position)
            .animation(.easeOut(duration: 0.18), value: cursor.isVisible)
        }
    }

    /// Classic pointer silhouette, white-outlined so it reads on any pane.
    private var arrow: some View {
        Path { path in
            path.move(to: CGPoint(x: 0, y: 0))
            path.addLine(to: CGPoint(x: 0, y: 15))
            path.addLine(to: CGPoint(x: 4.1, y: 11.4))
            path.addLine(to: CGPoint(x: 6.6, y: 16.6))
            path.addLine(to: CGPoint(x: 9.0, y: 15.4))
            path.addLine(to: CGPoint(x: 6.5, y: 10.4))
            path.addLine(to: CGPoint(x: 11.4, y: 10.2))
            path.closeSubpath()
        }
        .fill(Color(cursor.color))
        .overlay(
            Path { path in
                path.move(to: CGPoint(x: 0, y: 0))
                path.addLine(to: CGPoint(x: 0, y: 15))
                path.addLine(to: CGPoint(x: 4.1, y: 11.4))
                path.addLine(to: CGPoint(x: 6.6, y: 16.6))
                path.addLine(to: CGPoint(x: 9.0, y: 15.4))
                path.addLine(to: CGPoint(x: 6.5, y: 10.4))
                path.addLine(to: CGPoint(x: 11.4, y: 10.2))
                path.closeSubpath()
            }
            .stroke(Color.white.opacity(0.9), lineWidth: 1)
        )
        .frame(width: 12, height: 17)
        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(cursor.name)
                .font(.system(size: 10, weight: .semibold))
            if let note = cursor.note, !note.isEmpty {
                Text(note)
                    .font(.system(size: 9, weight: .regular))
                    .opacity(0.85)
            }
        }
        .foregroundColor(.white)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color(cursor.color))
        )
        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
        .fixedSize()
    }
}

/// Hosts every agent cursor for one window.
private struct AgentCursorLayer: View {
    @ObservedObject var manager: AgentCursorManager
    let windowID: ObjectIdentifier

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(manager.cursors.filter { $0.ownerWindowID == windowID }) { cursor in
                AgentCursorView(cursor: cursor)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Click-through overlay pinned over a window's content view.
///
/// This lives *inside* the window rather than in a screen-level window: the
/// cursors point at things in Infinitty, so they should be clipped to Infinitty,
/// move with it, and never float over other apps.
final class AgentCursorOverlayView: NSView {
    private let hosting: NSHostingView<AgentCursorLayer>
    let ownerWindowID: ObjectIdentifier

    init(window: NSWindow, manager: AgentCursorManager) {
        ownerWindowID = ObjectIdentifier(window)
        hosting = NSHostingView(rootView: AgentCursorLayer(
            manager: manager, windowID: ownerWindowID))
        super.init(frame: .zero)
        hosting.autoresizingMask = [.width, .height]
        // The layer paints only cursors; everything behind must show through.
        if #available(macOS 13.0, *) { hosting.sizingOptions = [] }
        addSubview(hosting)
        hosting.frame = bounds
        autoresizingMask = [.width, .height]
        wantsLayer = true
        layer?.backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    /// Never take a click — the overlay is decoration, the app underneath is live.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { false }

    /// Install (or reuse) the overlay on a window, kept as the topmost subview.
    @discardableResult
    static func install(in window: NSWindow, manager: AgentCursorManager)
        -> AgentCursorOverlayView?
    {
        guard let content = window.contentView else { return nil }
        if let existing = content.subviews.compactMap({
            $0 as? AgentCursorOverlayView
        }).first {
            existing.frame = content.bounds
            // Keep it above panes added after installation.
            existing.removeFromSuperview()
            content.addSubview(existing, positioned: .above, relativeTo: nil)
            return existing
        }
        let overlay = AgentCursorOverlayView(window: window, manager: manager)
        overlay.frame = content.bounds
        content.addSubview(overlay, positioned: .above, relativeTo: nil)
        return overlay
    }
}
