import ShadcnUI
import SwiftUI

/// One item of the Chat-scoped plan shown in the composer's todo drawer.
///
/// The three states are the ones the pane-header checklist already models
/// (`PaneTodo.done` / `PaneTodo.active`) and the ones the `infinitty_todos`
/// MCP tool already speaks (`completed` / `in_progress` / `pending`), so the
/// drawer round-trips with both without inventing a fourth vocabulary.
///
/// Naming note: the MCP schema calls the *not started* state "pending". The
/// drawer follows the user-facing sense instead — "Pending" is the item an
/// agent is carrying right now — and maps it to `in_progress` at the boundary.
struct ChatTodo: Identifiable, Equatable, Sendable {
    enum Status: String, Equatable, CaseIterable, Sendable {
        /// Nothing has picked this up.
        case notStarted
        /// Assigned to an agent and in flight.
        case pending
        case done

        /// Order the drawer's control cycles through on each click.
        var next: Status {
            switch self {
            case .notStarted: .pending
            case .pending: .done
            case .done: .notStarted
            }
        }

        var label: String {
            switch self {
            case .notStarted: "Queued"
            case .pending: "In progress"
            case .done: "Done"
            }
        }

        init?(canonicalValue: String) {
            switch canonicalValue.lowercased() {
            case "pending": self = .notStarted
            case "in_progress": self = .pending
            case "completed": self = .done
            default: return nil
            }
        }

        var canonicalValue: String {
            switch self {
            case .notStarted: "pending"
            case .pending: "in_progress"
            case .done: "completed"
            }
        }

        /// Matches `PaneTodoListView`'s glyphs so the drawer and the pane-header
        /// popover read as the same list.
        var symbol: String {
            switch self {
            case .notStarted: "circle"
            case .pending: "circle.inset.filled"
            case .done: "checkmark.circle.fill"
            }
        }
    }

    let id: String
    var text: String
    var status: Status
    /// Agent alias carrying this item, without the `@`. Set when the item is
    /// moved to `.pending`, cleared when it goes back to `.notStarted`.
    var assignee: String?

    init(id: String, text: String, status: Status = .notStarted, assignee: String? = nil) {
        self.id = id
        self.text = text
        self.status = status
        self.assignee = assignee
    }
}

struct ChatTodoPlanSummary: Equatable {
    let done: Int
    let active: Int
    let queued: Int

    init(todos: [ChatTodo]) {
        done = todos.filter { $0.status == .done }.count
        active = todos.filter { $0.status == .pending }.count
        queued = todos.filter { $0.status == .notStarted }.count
    }

    var total: Int { done + active + queued }

    var compactLabel: String {
        [
            active > 0 ? "\(active) active" : nil,
            "\(done)/\(total) done",
            queued > 0 ? "\(queued) queued" : nil,
        ].compactMap { $0 }.joined(separator: " · ")
    }

    var accessibilityLabel: String {
        "Plan, \(done) of \(total) done, \(active) in progress, \(queued) queued"
    }
}

extension ChatTodo {
    /// Adopts a list published through the existing pane/MCP path. Identity is
    /// positional because `PaneTodo` carries none — the agent republishes the
    /// whole list on every change, so a stable index is the only key there is.
    init(_ todo: PaneTodo, index: Int) {
        self.init(
            id: "todo-\(index)",
            text: todo.text,
            status: todo.done ? .done : (todo.active ? .pending : .notStarted))
    }

    var paneTodo: PaneTodo {
        PaneTodo(text: text, done: status == .done, active: status == .pending)
    }
}

/// Picks which agent a newly-pending item goes to.
///
/// Least-busy wins, where "busy" is the number of `.pending` items already
/// assigned to that agent. Ties prefer an agent other than the one that just
/// held this item, which is what makes re-pending an item *re-assign* it
/// rather than hand it straight back.
enum ChatTodoAssignment {
    static func nextAssignee(
        agents: [String], todos: [ChatTodo], current: String?
    ) -> String? {
        guard !agents.isEmpty else { return nil }
        var load: [String: Int] = [:]
        for todo in todos where todo.status == .pending {
            guard let assignee = todo.assignee else { continue }
            load[assignee, default: 0] += 1
        }
        // `agents` order is the roster order, so a full tie is stable and the
        // list does not reshuffle under the user between clicks.
        let ranked = agents.enumerated().min { lhs, rhs in
            let lhsLoad = load[lhs.element] ?? 0
            let rhsLoad = load[rhs.element] ?? 0
            if lhsLoad != rhsLoad { return lhsLoad < rhsLoad }
            let lhsIsCurrent = lhs.element == current
            let rhsIsCurrent = rhs.element == current
            if lhsIsCurrent != rhsIsCurrent { return !lhsIsCurrent }
            return lhs.offset < rhs.offset
        }
        return ranked?.element
    }
}

/// The collapsed "Plan" bar and the list that slides up out of it, docked
/// directly above the composer.
struct ChatTodoDrawer: View {
    @ObservedObject var runState: AssistantRunPresentationState
    /// Roster aliases eligible to take an item, in roster order.
    var agents: [String]

    @Environment(\.shadcnPalette) private var palette
    @Environment(\.shadcnTheme) private var theme

    /// Rows drawn before the list scrolls.
    ///
    /// The composer below is `.fixedSize(vertical:)` at the panel's highest
    /// layout priority, so anything docked here competes with it for a fixed
    /// pane height. An uncapped list reproduces the overflow that pushed the
    /// panel's top bar up over the pane chrome — same failure the `@`/`/`
    /// completion menu had. Cap it and scroll.
    private static let maxVisibleRows = 6
    private static let rowHeight: CGFloat = 28

    private var listHeight: CGFloat {
        CGFloat(min(runState.todos.count, Self.maxVisibleRows)) * Self.rowHeight
    }

    private var planSummary: ChatTodoPlanSummary { ChatTodoPlanSummary(todos: runState.todos) }

    var body: some View {
        // The bar is the plan, so it only exists when there is one. The
        // composer keeps an always-visible "Add to todo list" control, which
        // is the discoverable way in; an empty card here only spent composer
        // height on a button that could not add anything (`addTodo("")` is a
        // no-op).
        if !runState.todos.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                summaryBar
                if runState.todosExpanded {
                    ShadcnSeparator()
                    list
                }
            }
            .background(
                RoundedRectangle(cornerRadius: theme.radius.md, style: .continuous)
                    .fill(palette.card)
            )
            .shadcnBorder(palette.border, cornerRadius: theme.radius.md)
            .padding(.horizontal, Space.x4)
            .padding(.bottom, Space.x1)
        }
    }

    private var summaryBar: some View {
        Button {
            withAnimation(.easeOut(duration: 0.16)) {
                runState.todosExpanded.toggle()
            }
        } label: {
            HStack(spacing: Space.x2) {
                ShadcnIconView(ShadcnIcon.listTodo, size: 13)
                    .foregroundStyle(palette.mutedForeground)
                Text("Plan")
                    .font(theme.typography.sans(theme.typography.xs, weight: .medium))
                    .foregroundStyle(palette.foreground)
                Text(planSummary.compactLabel)
                    .font(theme.typography.sans(theme.typography.xs))
                    .foregroundStyle(palette.mutedForeground)
                Spacer(minLength: Space.x2)
                ShadcnIconView(
                    runState.todosExpanded
                        ? ShadcnIcon.chevronDown : ShadcnIcon.chevronUp,
                    size: 9)
                    .foregroundStyle(palette.mutedForeground.opacity(0.75))
            }
            .padding(.horizontal, Space.x2)
            .frame(height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.shadcnBare)
        .accessibilityLabel(planSummary.accessibilityLabel)
        .accessibilityHint(
            runState.todosExpanded ? "Collapse the plan" : "Expand the plan")
    }

    private var list: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(runState.todos) { todo in
                    row(todo)
                }
            }
        }
        .scrollIndicators(.never)
        // Fixed, not `maxHeight`: a ScrollView claims whatever height it is
        // offered, so an upper bound alone still lets it take the full list.
        .frame(height: listHeight)
    }

    private func row(_ todo: ChatTodo) -> some View {
        Button {
            runState.advanceTodo(todo.id, agents: agents)
        } label: {
            HStack(spacing: Space.x2) {
                Image(systemName: todo.status.symbol)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(statusTint(todo.status))
                    .frame(width: 14)
                Text(todo.text)
                    .font(theme.typography.sans(theme.typography.xs))
                    .foregroundStyle(
                        todo.status == .done
                            ? palette.mutedForeground
                            : palette.foreground)
                    .strikethrough(todo.status == .done, color: palette.mutedForeground)
                    .lineLimit(1)
                Spacer(minLength: Space.x2)
                if let assignee = todo.assignee, todo.status == .pending {
                    Text("@\(assignee)")
                        .font(theme.typography.sans(theme.typography.xs))
                        .foregroundStyle(palette.primary)
                        .lineLimit(1)
                }
                Text(todo.status.label)
                    .font(theme.typography.sans(theme.typography.xs, weight: .medium))
                    .foregroundStyle(statusTint(todo.status))
                    .lineLimit(1)
            }
            .padding(.horizontal, Space.x2)
            .frame(height: Self.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.shadcnBare)
        .accessibilityLabel(todo.text)
        .accessibilityValue(
            todo.assignee.map { "\(todo.status.label), assigned to \($0)" }
                ?? todo.status.label)
        .accessibilityHint("Change to \(todo.status.next.label)")
        .help("\(todo.status.label) — click for \(todo.status.next.label)")
    }

    private func statusTint(_ status: ChatTodo.Status) -> Color {
        switch status {
        case .notStarted: palette.mutedForeground.opacity(0.6)
        case .pending: palette.primary
        case .done: palette.chart2
        }
    }
}
