import AppKit
import Foundation

/// Agent cursor overlay management, wired into the app's pane geometry.
///
/// Agents address panes, not pixels: an agent knows it wants to point at "the
/// chat pane" or "the top-left of pane 3", and has no idea where that lands on
/// screen. Everything here takes a pane handle (the same id `infinitty_list_panes`
/// reports) plus an optional normalized point inside it, and resolves that to a
/// position in the window the pane actually lives in.
@MainActor
extension AppDelegate {
    private var cursorManager: AgentCursorManager { .shared }

    /// Point an agent's cursor at a pane.
    ///
    /// - Parameters:
    ///   - agentID: stable agent handle; also the cursor's identity.
    ///   - agentName: label drawn beside the pointer.
    ///   - paneID: pane handle from `infinitty_list_panes`. When nil, the
    ///     caller's own pane is used — see `resolvePane`.
    ///   - callerScope: the calling agent's INFINITTY_ASSISTANT_SCOPE, used to
    ///     find the pane it is running in.
    ///   - point: normalized position within the pane, (0,0) top-left to
    ///     (1,1) bottom-right. Defaults to the pane's centre.
    ///   - note: optional short caption ("this button").
    ///   - sticky: stay until hidden, rather than fading after a few seconds.
    /// - Returns: a description of what was pointed at, or an `error` key
    ///   explaining why nothing was pointed at. The caller is told the pane it
    ///   actually landed on so it can tell whether it hit what it meant to.
    func pointAgentCursor(
        agentID: String,
        agentName: String,
        paneID: String?,
        callerScope: String? = nil,
        point: CGPoint? = nil,
        note: String? = nil,
        sticky: Bool = false
    ) -> [String: Any] {
        guard let pane = resolvePane(paneID, callerScope: callerScope) else {
            return ["error": paneID.map { "no pane with id \($0)" }
                ?? "could not work out which pane to point at"]
        }
        guard let window = pane.window, let content = window.contentView else {
            return ["error": "pane is not in a window"]
        }
        // Refuse to point at something nobody can see. Silently drawing a
        // cursor onto a background tab would leave the agent describing a
        // gesture the person never saw.
        guard window.isVisible, !window.isMiniaturized else {
            return ["error": "that pane's window is not on screen right now"]
        }
        guard !pane.isHiddenOrHasHiddenAncestor, pane.alphaValue > 0.01 else {
            return ["error": "that pane is not visible right now "
                + "(check `visible` in infinitty_list_panes)"]
        }

        // Normalized (top-left origin) -> pane coords -> window content coords.
        let unit = point ?? CGPoint(x: 0.5, y: 0.5)
        let clamped = CGPoint(
            x: min(max(unit.x, 0), 1), y: min(max(unit.y, 0), 1))
        let inPane = CGPoint(
            x: pane.bounds.minX + pane.bounds.width * clamped.x,
            y: pane.isFlipped
                ? pane.bounds.minY + pane.bounds.height * clamped.y
                : pane.bounds.maxY - pane.bounds.height * clamped.y)
        var position = pane.convert(inPane, to: content)
        // The SwiftUI layer draws in a flipped, top-left space.
        if !content.isFlipped { position.y = content.bounds.height - position.y }

        AgentCursorOverlayView.install(in: window, manager: cursorManager)
        cursorManager.registerCursor(for: agentID, name: agentName)
        cursorManager.showCursor(
            for: agentID, at: position, note: note, sticky: sticky)

        // Report the landing site. An agent that asked for "the chat" and is
        // told it pointed at a terminal can correct itself instead of
        // confidently narrating a gesture that went somewhere else.
        let endpoint = collaborationEndpoint(for: pane)
        return [
            "ok": true,
            "pane": endpoint.id,
            "paneLabel": endpoint.label,
            "paneKind": endpoint.kind.rawValue,
            "resolvedBy": paneID == nil ? "caller's own pane" : "requested id",
            "point": ["x": clamped.x, "y": clamped.y],
            "windowPosition": [
                "x": Int(position.x.rounded()), "y": Int(position.y.rounded()),
            ],
            "sticky": sticky,
        ]
    }

    /// Hide one agent's cursor.
    func hideAgentCursor(agentID: String) {
        cursorManager.hideCursor(for: agentID)
    }

    /// Hide every agent cursor.
    func hideAllAgentCursors() { cursorManager.hideAll() }

    /// Forget an agent's cursor entirely.
    func removeAgentCursor(agentID: String) {
        cursorManager.removeCursor(for: agentID)
    }

    /// Resolve which pane to point at.
    ///
    /// Order matters. An explicit handle always wins. Otherwise the default is
    /// the pane the *calling agent is running in* — not simply the first pane
    /// in the window, which is how a Chat agent ended up pointing at the
    /// terminal beside it while announcing it had pointed at the chat.
    private func resolvePane(
        _ paneID: String?, callerScope: String? = nil
    ) -> NSView? {
        let panes = liveCollaborationPanes()

        if let paneID, !paneID.isEmpty {
            for pane in panes {
                if collaborationEndpoint(for: pane).id == paneID { return pane }
                // Terminals are also addressable by their numeric session id,
                // which is what `list` reports for them.
                if let terminal = pane as? TerminalView,
                   let session = sessions.first(where: { $0.view === terminal }),
                   String(describing: session.id) == paneID
                {
                    return pane
                }
            }
            return nil
        }

        // The Chat that spawned this MCP client carries its scope in the
        // environment; find the pane hosting that conversation.
        if let callerScope, !callerScope.isEmpty {
            for pane in panes
            where Self.assistantPanel(in: pane)?.assistantScopeID == callerScope {
                return pane
            }
        }

        // Otherwise whatever the person is actually working in.
        if let key = NSApp.keyWindow,
           let responder = key.firstResponder as? NSView,
           let focused = panes.first(where: {
               $0 === responder || responder.isDescendant(of: $0)
           })
        {
            return focused
        }
        return panes.first { $0.window === NSApp.keyWindow } ?? panes.first
    }

    /// Depth-first search for the assistant panel hosted inside a chat pane.
    private static func assistantPanel(in view: NSView) -> PetAssistantPanelView? {
        if let panel = view as? PetAssistantPanelView { return panel }
        for subview in view.subviews {
            if let found = assistantPanel(in: subview) { return found }
        }
        return nil
    }
}
