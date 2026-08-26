import AppKit
import ShadcnUI
import SwiftUI

/// Composer state for `@`/`/` completion and Up/Down history.
@MainActor
final class ComposerCompletionModel: ObservableObject {
    @Published private(set) var suggestions: [ComposerCompletion.Suggestion] = []
    @Published private(set) var selectedIndex = 0
    @Published private(set) var trigger: ComposerCompletion.Trigger?

    /// Repo the `@` file list is drawn from. Set by the owning assistant.
    var projectRoot: String?
    /// Ensemble roster that can be tagged with `@` — the chat's actual
    /// participants (aliases like `opus`, `fable`), not the provider list.
    var agents: [(id: String, label: String, isEnabled: Bool)] = []

    private var history = ComposerHistory()

    var isOpen: Bool { trigger != nil && !suggestions.isEmpty }

    var selected: ComposerCompletion.Suggestion? {
        guard suggestions.indices.contains(selectedIndex) else { return nil }
        return suggestions[selectedIndex]
    }

    // MARK: Text

    /// Recompute the menu after a keystroke.
    func textChanged(_ text: String, caret: Int? = nil) {
        guard let found = ComposerCompletion.trigger(in: text, caret: caret) else {
            close()
            return
        }
        let candidates: [ComposerCompletion.Suggestion]
        switch found.prefix {
        case .at:
            // Agents first: there are a handful of them and hundreds of files,
            // so ranking alone would bury the thing you meant.
            // Enabled agents before disabled ones so the ones you can actually
            // talk to are at the top of the menu.
            let roster = agents.sorted { $0.isEnabled && !$1.isEnabled }
            candidates = roster.map {
                .init(kind: .agent, label: $0.label,
                      detail: $0.isEnabled ? "agent" : "agent · disabled",
                      insertion: "@\($0.label)", isEnabled: $0.isEnabled)
            } + ComposerCatalog.shared.files(projectRoot: projectRoot)
        case .slash:
            candidates = ComposerCatalog.shared
                .commandsAndSkills(projectRoot: projectRoot)
        }
        let ranked = ComposerCompletion.rank(candidates, query: found.query)
        trigger = found
        if ranked != suggestions {
            suggestions = ranked
            selectedIndex = 0
        }
    }

    func close() {
        guard trigger != nil || !suggestions.isEmpty else { return }
        trigger = nil
        suggestions = []
        selectedIndex = 0
    }

    func moveSelection(by delta: Int) {
        guard !suggestions.isEmpty else { return }
        let count = suggestions.count
        selectedIndex = ((selectedIndex + delta) % count + count) % count
    }

    func select(_ suggestion: ComposerCompletion.Suggestion) {
        guard let index = suggestions.firstIndex(of: suggestion) else { return }
        selectedIndex = index
    }

    /// Apply the highlighted suggestion, returning the replacement text.
    func accept(into text: String) -> String? {
        guard let trigger, let suggestion = selected else { return nil }
        let result = ComposerCompletion.apply(
            suggestion, to: text, trigger: trigger)
        close()
        return result.text
    }

    // MARK: History

    func recordSent(_ text: String) { history.record(text) }

    func recallPrevious(current: String) -> String? {
        history.previous(current: current)
    }

    func recallNext() -> String? { history.next() }

    func endHistoryWalk() { history.reset() }

    var isBrowsingHistory: Bool { history.isBrowsing }
}

/// Keys the composer wants before the text view sees them.
enum ComposerKey {
    case up, down, tab, escape, enter
}

/// Intercepts a few keys for the composer that `AIPromptInput` does not expose.
///
/// A local monitor sees the event before the responder chain, which is the only
/// way to claim Up/Down/Tab from the `NSTextView` inside the prompt input
/// without modifying that package. It stays inert unless the first responder is
/// a text view inside *this* composer, so several open Chats never fight.
struct ComposerKeyCatcher: NSViewRepresentable {
    /// Return true to swallow the key.
    var onKey: (ComposerKey) -> Bool

    func makeNSView(context: Context) -> NSView {
        let view = CatcherView()
        view.onKey = onKey
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? CatcherView)?.onKey = onKey
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        (nsView as? CatcherView)?.teardown()
    }

    final class CatcherView: NSView {
        var onKey: ((ComposerKey) -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { teardown() } else { install() }
        }

        private func install() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
                [weak self] event in
                guard let self, self.shouldHandle(event) else { return event }
                guard let key = Self.key(for: event) else { return event }
                return self.onKey?(key) == true ? nil : event
            }
        }

        func teardown() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        deinit {
            // deinit can land off the main actor; the monitor token is safe to
            // remove from anywhere.
            if let monitor { NSEvent.removeMonitor(monitor) }
        }

        /// Only when the focused text view lives in the same composer subtree.
        private func shouldHandle(_ event: NSEvent) -> Bool {
            guard let window, window.isKeyWindow, event.window === window,
                  let responder = window.firstResponder as? NSView,
                  responder is NSTextView
            else { return false }
            // Walk up from this catcher to the nearest hosting view and check
            // the responder sits inside it.
            var ancestor: NSView? = superview
            while let current = ancestor {
                if responder.isDescendant(of: current) { return true }
                if current is NSHostingView<AnyView> { break }
                ancestor = current.superview
            }
            return false
        }

        private static func key(for event: NSEvent) -> ComposerKey? {
            // Modified arrows keep their normal text-editing meaning.
            let interesting: NSEvent.ModifierFlags = [.command, .option, .control]
            switch event.keyCode {
            case 126: return event.modifierFlags.isDisjoint(with: interesting)
                ? .up : nil
            case 125: return event.modifierFlags.isDisjoint(with: interesting)
                ? .down : nil
            case 48: return event.modifierFlags.contains(.shift) ? nil : .tab
            case 53: return .escape
            case 36, 76:
                return event.modifierFlags.contains(.shift) ? nil : .enter
            default: return nil
            }
        }
    }
}

/// The `@`/`/` menu, rendered above the composer text.
struct ComposerSuggestionList: View {
    @ObservedObject var model: ComposerCompletionModel
    @Environment(\.shadcnTheme) private var theme
    var palette: ShadcnPalette
    var onAccept: (ComposerCompletion.Suggestion) -> Void

    /// Rows drawn before the menu starts scrolling.
    ///
    /// `ComposerCompletion.rank` returns up to 12 suggestions, and this list
    /// lives in `AIPromptInput`'s *header* slot — inside the composer, which is
    /// `.fixedSize(vertical:)` and has the highest layout priority in the
    /// panel. Twelve rows adds ~300pt to the composer's ideal height; in a
    /// sidebar-height pane there isn't 300pt to give, the panel's `VStack`
    /// overflows, and the top bar / roster chips get pushed up over the pane's
    /// own chrome. That overflow is what reads as "corruption" while the `@`
    /// or `/` menu is open. Capping the drawn height keeps the composer inside
    /// the space the panel actually has.
    private static let maxVisibleRows = 5
    /// One `row(_:isSelected:)`: an `sm` line box plus 2 × `Space.x1`.
    private static let rowHeight: CGFloat = 26

    private var listHeight: CGFloat {
        CGFloat(min(model.suggestions.count, Self.maxVisibleRows)) * Self.rowHeight
    }

    var body: some View {
        if model.isOpen {
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(model.suggestions.enumerated()), id: \.element.id) {
                            index, suggestion in
                            row(suggestion, isSelected: index == model.selectedIndex)
                        }
                    }
                }
                .scrollIndicators(.never)
                // Fixed rather than `maxHeight`: a `ScrollView` takes whatever
                // height it is offered, so an upper bound alone still lets it
                // claim the full 12-row ideal from the fixed-size composer.
                .frame(height: listHeight)
                .onChange(of: model.selectedIndex) { _, index in
                    guard model.suggestions.indices.contains(index) else { return }
                    withAnimation(.easeOut(duration: 0.1)) {
                        proxy.scrollTo(model.suggestions[index].id, anchor: .center)
                    }
                }
            }
            .padding(Space.x1)
            .background(
                RoundedRectangle(cornerRadius: theme.radius.md, style: .continuous)
                    .fill(palette.popover)
                    .overlay(
                        RoundedRectangle(
                            cornerRadius: theme.radius.md, style: .continuous)
                            .strokeBorder(palette.border, lineWidth: 1))
            )
            .padding(.horizontal, Space.x2)
            .padding(.bottom, Space.x1)
            .transition(.opacity)
        }
    }

    private func row(
        _ suggestion: ComposerCompletion.Suggestion, isSelected: Bool
    ) -> some View {
        HStack(spacing: Space.x2) {
            Image(systemName: suggestion.kind.symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(
                    isSelected ? palette.accentForeground : palette.mutedForeground)
                .frame(width: 14)
            if suggestion.kind == .agent {
                // Same language as the roster chips: a live dot for agents
                // that will answer, a hollow one for disabled members.
                Image(systemName: suggestion.isEnabled ? "circle.fill" : "circle")
                    .font(.system(size: 6, weight: .bold))
                    .foregroundStyle(
                        suggestion.isEnabled ? Color.green : palette.mutedForeground)
                    .frame(width: 8)
                    .accessibilityLabel(suggestion.isEnabled ? "enabled" : "disabled")
            }
            Text(suggestion.label)
                .font(theme.typography.sans(theme.typography.sm))
                .foregroundStyle(
                    isSelected ? palette.accentForeground : palette.popoverForeground)
                .lineLimit(1)
            if let detail = suggestion.detail, !detail.isEmpty {
                Text(detail)
                    .font(theme.typography.sans(theme.typography.xs))
                    .foregroundStyle(
                        (isSelected
                            ? palette.accentForeground
                            : palette.mutedForeground).opacity(0.75))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Space.x2)
        .padding(.vertical, Space.x1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: theme.radius.sm, style: .continuous)
                .fill(isSelected ? palette.accent : .clear)
        )
        .opacity(suggestion.isEnabled ? 1 : 0.55)
        .contentShape(Rectangle())
        .onTapGesture { onAccept(suggestion) }
        .onHover { if $0 { model.select(suggestion) } }
    }
}
