import Foundation
import ObjectiveC

/// Append-only tracer for the pet-assistant ask path, so a GUI-only failure
/// ("I hit send, nothing happens") leaves evidence in /tmp/infinitty-pet.log.
/// Best-effort — never throws, never blocks the UI meaningfully.
/// One row of the visible prompt queue.
///
/// A single user turn can fan out to several agents, so a bare string cannot
/// tell the copy that is already running from the copies still waiting. Rows
/// therefore carry the agent they are addressed to and their run state.
struct AssistantQueuedPrompt: Equatable {
    let text: String
    let agentLabel: String?
    let isRunning: Bool
}

struct VoiceChatAgentActivity: Equatable {
    let status: VoiceAgentDockStatus
    let detail: String
    let recentOutput: String?
}

enum PetLog {
    private static let url = URL(fileURLWithPath: "/tmp/infinitty-pet.log")
    private static let queue = DispatchQueue(label: "infinitty.petlog")
    static func log(_ message: String) {
        guard ProcessInfo.processInfo.environment["INFINITTY_DEBUG_LOG"] == "1" else { return }
        queue.async {
            let line = "[\(ProcessInfo.processInfo.systemUptime)] \(message)\n"
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: url)
            }
        }
    }
}
import AppKit
import ShadcnUI
import SwiftUI
#if canImport(FoundationModels)
import FoundationModels
#endif

/// A top-anchored document view so stacked chat bubbles fill from the top and
/// the scroll view pins new messages at the bottom naturally.
final class FlippedClipDocument: NSView {
    override var isFlipped: Bool { true }
}

struct AssistantChatMessage {
    let role: String
    let text: String
    let createdAt: Date
    let tokenCount: Int?
    /// Provider-reported breakdown for this response, when the backend sent
    /// one. Kept separate from `tokenCount`, which remains the local fallback
    /// used by the legacy AppKit transcript.
    let tokenUsage: AssistantRunEvent.TokenCounts?
    /// Structured configured-agent attribution. Canonical message text stays
    /// free of presentation prefixes so it can be safely reused as context.
    let author: String?
    /// Display name of the ensemble peer whose @mention produced this turn,
    /// when this was a peer follow-up. `nil` for a normal turn. Resolved once
    /// from the live roster when the turn completes (see
    /// `enqueuePeerFollowUps`/`completeRequest`), not re-derived on render, so
    /// a later agent rename does not rewrite history.
    let respondingToAuthor: String?

    init(
        role: String, text: String, createdAt: Date = Date(),
        tokenCount: Int? = nil,
        author: String? = nil,
        respondingToAuthor: String? = nil,
        tokenUsage: AssistantRunEvent.TokenCounts? = nil
    ) {
        self.role = role
        self.text = text
        self.createdAt = createdAt
        self.tokenCount = tokenCount
        self.author = author
        self.respondingToAuthor = respondingToAuthor
        self.tokenUsage = tokenUsage
    }

    static func approximateTokenCount(for text: String) -> Int {
        max(1, Int(ceil(Double(text.utf8.count) / 4.0)))
    }
}

/// One conversation in the multi-chat store. In-memory for now; popover and
/// sidebar share the same `PetAssistant` so both surfaces see every thread.
/// Weak box so multi-pane embeddings don't keep closed Chat leaves alive.
private final class WeakPetAssistantPanel {
    weak var panel: PetAssistantPanelView?
    init(_ panel: PetAssistantPanelView) { self.panel = panel }
}

struct ChatThread: Identifiable {
    let id: UUID
    var title: String
    var messages: [AssistantChatMessage]
    var updatedAt: Date
    /// Chat-scoped plan rendered above the composer. This is the single source
    /// of truth for user checkbox clicks, provider-native plans, and MCP tools.
    var todos: [ChatTodo]
    /// File hand-off state belongs to the conversation that produced it.
    var lastFiles: [String]
    var lastQuery: String?
    /// Backend/model/workspace identity whose state currently backs this
    /// thread. A change means the next stateful turn must bootstrap from the
    /// bounded visible transcript because the bridge will start fresh.
    var backendSessionSignature: String?
    /// Distinguishes a never-used thread from one whose keyed backend state was
    /// explicitly cancelled and must be rebuilt from visible history.
    var needsBackendBootstrap: Bool
    /// Keyed transport lifecycle epoch. Unlike the UI request generation,
    /// this advances only when backend work/state is actually cancelled.
    var backendEpoch: Int
    /// Most recently submitted composer effort for this thread. Prewarm must
    /// use the same native process identity as the turn it is overlapping.
    var lastSelectedEffort: String
    /// Whether new Codex turns request the model's priority service tier.
    /// Stored per thread so switching chats restores the visible toggle.
    var lastSelectedFastMode: Bool
    /// Provider-reported usage and provider-designated reasoning summaries
    /// survive thread switches without being confused with visible estimates.
    var runTelemetry: AssistantRunTelemetrySnapshot
    /// Bumped when this thread is abandoned mid-flight so stale answers drop.
    var generation: Int
    /// Ordered ensemble roster and independent keyed state for each member.
    var ensembleAgents: [ConfiguredChatAgent]
    var agentBackendStates: [String: ChatAgentBackendState]

    init(
        id: UUID = UUID(),
        title: String = "New chat",
        messages: [AssistantChatMessage] = [],
        updatedAt: Date = Date(),
        todos: [ChatTodo] = [],
        lastFiles: [String] = [],
        lastQuery: String? = nil,
        backendSessionSignature: String? = nil,
        needsBackendBootstrap: Bool = false,
        backendEpoch: Int = 0,
        lastSelectedEffort: String = "Auto",
        lastSelectedFastMode: Bool = false,
        runTelemetry: AssistantRunTelemetrySnapshot = AssistantRunTelemetrySnapshot(),
        generation: Int = 0,
        ensembleAgents: [ConfiguredChatAgent] = [],
        agentBackendStates: [String: ChatAgentBackendState] = [:]
    ) {
        self.id = id
        self.title = title
        self.messages = messages
        self.updatedAt = updatedAt
        self.todos = todos
        self.lastFiles = lastFiles
        self.lastQuery = lastQuery
        self.backendSessionSignature = backendSessionSignature
        self.needsBackendBootstrap = needsBackendBootstrap
        self.backendEpoch = backendEpoch
        self.lastSelectedEffort = lastSelectedEffort
        self.lastSelectedFastMode = lastSelectedFastMode
        self.runTelemetry = runTelemetry
        self.generation = generation
        self.ensembleAgents = ensembleAgents
        self.agentBackendStates = agentBackendStates
    }

    static func isGenericTitle(_ title: String) -> Bool {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || title == "New chat"
    }

    /// First user line, trimmed and capped for the thread switcher.
    /// Used only when a cheap title model is unavailable or fails.
    static func title(fromFirstUserMessage text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? "New chat"
        if line.count <= 36 { return line }
        let end = line.index(line.startIndex, offsetBy: 35)
        return String(line[..<end]).trimmingCharacters(in: .whitespaces) + "…"
    }
}

struct AssistantChatControlState: Equatable, Sendable {
    struct Todo: Equatable, Sendable {
        let id: String
        let content: String
        let status: String
        let assignee: String?
    }

    struct Message: Equatable, Sendable {
        let role: String
        let text: String
        let createdAt: Date
        let tokenCount: Int?
    }

    struct Thread: Equatable, Sendable {
        let id: String
        let title: String
        let messages: [Message]
        let todos: [Todo]
        let updatedAt: Date
    }

    let activeThreadID: String
    let threads: [Thread]
    let queuedRequests: [String]
    let requestInFlight: Bool
    let streamingThreadID: String?
    let workspaceDirectory: String
    let terminalAvailable: Bool
    let terminalAccessRequested: Bool
    let terminalAccessEffective: Bool
    let executionMode: String
    let ensembleAgents: [String]

    func jsonObject() -> [String: Any] {
        [
            "activeThreadId": activeThreadID,
            "threads": threads.map { thread in
                [
                    "id": thread.id,
                    "title": thread.title,
                    "updatedAt": ISO8601DateFormatter().string(
                        from: thread.updatedAt),
                    "messages": thread.messages.map { message in
                        var value: [String: Any] = [
                            "role": message.role,
                            "text": message.text,
                            "createdAt": ISO8601DateFormatter().string(
                                from: message.createdAt),
                        ]
                        if let tokenCount = message.tokenCount {
                            value["tokenCount"] = tokenCount
                        }
                        return value
                    },
                    "todos": thread.todos.map { todo in
                        var value: [String: Any] = [
                            "id": todo.id,
                            "content": todo.content,
                            "status": todo.status,
                        ]
                        if let assignee = todo.assignee {
                            value["assignee"] = assignee
                        }
                        return value
                    },
                ] as [String: Any]
            },
            "queuedRequests": queuedRequests,
            "requestInFlight": requestInFlight,
            "streamingThreadId": streamingThreadID ?? NSNull(),
            "workspaceDirectory": workspaceDirectory,
            "terminalAvailable": terminalAvailable,
            "terminalAccessRequested": terminalAccessRequested,
            "terminalAccessEffective": terminalAccessEffective,
            "executionMode": executionMode,
            "ensembleAgents": ensembleAgents,
        ]
    }
}

/// One chat message row spanning the full transcript width. User turns show a
/// right-aligned rounded accent bubble (≤78% width); assistant turns render as
/// full-width flowing text on the transparent surface — the ChatGPT/Stream
/// layout convention.
final class ChatMessageView: NSView {
    static var accent: NSColor { CodePalette.selectionAccent }
    private let messageText: String
    private let timestamp: Date
    private weak var timeLabel: NSTextField?
    private weak var contentLabel: NSTextField?
    private weak var metadataView: NSView?
    private var timeRefreshTimer: Timer?

    init(
        role: String, text: String, timestamp: Date = Date(),
        tokenCount: Int? = nil, author: String? = nil,
        interfaceFontFamily: String? = BundledTypography.interfaceFontFamily
    ) {
        messageText = text
        self.timestamp = timestamp
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let isUser = role.caseInsensitiveCompare("You") == .orderedSame

        let label = NSTextField(wrappingLabelWithString: text)
        contentLabel = label
        label.isSelectable = true
        label.isEditable = false
        label.drawsBackground = false
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = InterfaceTypography.appKitFont(
            family: interfaceFontFamily, size: InterfaceTypography.defaultPointSize)

        if isUser {
            let bubble = NSView()
            bubble.wantsLayer = true
            bubble.layer?.backgroundColor = Self.accent.cgColor
            bubble.layer?.cornerRadius = 13
            bubble.translatesAutoresizingMaskIntoConstraints = false
            label.textColor = .white
            bubble.addSubview(label)
            addSubview(bubble)
            NSLayoutConstraint.activate([
                label.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 7),
                label.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -7),
                label.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 12),
                label.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -12),
                bubble.topAnchor.constraint(equalTo: topAnchor),
                bubble.bottomAnchor.constraint(equalTo: bottomAnchor),
                bubble.trailingAnchor.constraint(equalTo: trailingAnchor),
                bubble.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 44),
                bubble.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.78),
            ])
        } else {
            label.attributedStringValue = MarkdownRender.attributed(
                text, style: .chat, bodyFontName: interfaceFontFamily)
            label.allowsEditingTextAttributes = true
            let timeLabel = NSTextField(labelWithString: Self.relativeTime(since: timestamp))
            timeLabel.font = InterfaceTypography.appKitFont(
                family: interfaceFontFamily, size: 10)
            timeLabel.textColor = NSColor.secondaryLabelColor.withAlphaComponent(0.55)
            let estimatedTokens = tokenCount
                ?? AssistantChatMessage.approximateTokenCount(for: text)
            let tokenLabel = NSTextField(labelWithString: "~\(estimatedTokens) tokens")
            tokenLabel.font = InterfaceTypography.appKitFont(
                family: interfaceFontFamily, size: 10)
            tokenLabel.textColor = NSColor.secondaryLabelColor.withAlphaComponent(0.55)
            let copyButton = NSButton()
            copyButton.image = NSImage(
                systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy reply")
            copyButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .regular)
            copyButton.imagePosition = .imageOnly
            copyButton.isBordered = false
            copyButton.contentTintColor = NSColor.secondaryLabelColor.withAlphaComponent(0.55)
            copyButton.target = self
            copyButton.action = #selector(copyReply)
            let metadata = NSStackView(views: [timeLabel, tokenLabel, copyButton])
            metadata.orientation = .horizontal
            metadata.alignment = .centerY
            metadata.spacing = 7
            metadata.translatesAutoresizingMaskIntoConstraints = false
            let authorLabel = author.map { value -> NSTextField in
                let field = NSTextField(labelWithString: value)
                field.font = InterfaceTypography.appKitFont(
                    family: interfaceFontFamily, size: 11, weight: .semibold)
                field.textColor = .secondaryLabelColor
                field.translatesAutoresizingMaskIntoConstraints = false
                addSubview(field)
                return field
            }
            addSubview(label)
            addSubview(metadata)
            self.timeLabel = timeLabel
            metadataView = metadata
            let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
                self?.refreshRelativeTime()
            }
            RunLoop.main.add(timer, forMode: .common)
            timeRefreshTimer = timer
            var constraints = [
                label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
                metadata.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 3),
                metadata.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                metadata.bottomAnchor.constraint(equalTo: bottomAnchor),
                copyButton.widthAnchor.constraint(equalToConstant: 18),
                copyButton.heightAnchor.constraint(equalToConstant: 16),
            ]
            if let authorLabel {
                constraints += [
                    authorLabel.topAnchor.constraint(equalTo: topAnchor),
                    authorLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                    label.topAnchor.constraint(equalTo: authorLabel.bottomAnchor, constant: 3),
                ]
            } else {
                constraints.append(label.topAnchor.constraint(equalTo: topAnchor))
            }
            NSLayoutConstraint.activate(constraints)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { timeRefreshTimer?.invalidate() }

    private static func relativeTime(since date: Date, now: Date = Date()) -> String {
        let seconds = max(Int(now.timeIntervalSince(date)), 0)
        if seconds < 60 { return "now" }
        if seconds < 3_600 { return "\(seconds / 60)m" }
        if seconds < 86_400 { return "\(seconds / 3_600)h" }
        return "\(seconds / 86_400)d"
    }

    @objc private func copyReply() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([messageText as NSString])
    }

    private func refreshRelativeTime() {
        timeLabel?.stringValue = Self.relativeTime(since: timestamp)
    }

    var metadataGapForTesting: CGFloat? {
        guard let contentLabel, let metadataView else { return nil }
        return max(
            contentLabel.frame.minY - metadataView.frame.maxY,
            metadataView.frame.minY - contentLabel.frame.maxY,
            0)
    }
}

/// A compact pending user turn. Pending turns stay immediately above the
/// composer until the active request finishes, then move into the transcript
/// as the next real conversation turn.
final class QueuedChatMessageView: NSView {
    init(
        text: String,
        interfaceFontFamily: String? = BundledTypography.interfaceFontFamily
    ) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let bubble = NSView()
        bubble.wantsLayer = true
        bubble.layer?.backgroundColor = CodePalette.selectionAccent.withAlphaComponent(0.48).cgColor
        bubble.layer?.cornerRadius = 10
        bubble.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(wrappingLabelWithString: text)
        label.font = InterfaceTypography.appKitFont(
            family: interfaceFontFamily, size: 12)
        label.textColor = NSColor.white.withAlphaComponent(0.82)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false

        bubble.addSubview(label)
        addSubview(bubble)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 5),
            label.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -5),
            label.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -10),
            bubble.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            bubble.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
            bubble.trailingAnchor.constraint(equalTo: trailingAnchor),
            bubble.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 44),
            bubble.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.78),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}

final class PrimaryMenuButton: NSButton {
    override func mouseDown(with event: NSEvent) { showMenu() }
    override func performClick(_ sender: Any?) { showMenu() }

    private func showMenu() {
        menu?.popUp(
            positioning: menu?.items.first(where: { $0.state == .on }),
            at: NSPoint(x: 0, y: bounds.maxY + 2), in: self)
    }
}

/// Status row shown while the assistant generates. Says what is actually
/// happening — which model is thinking and for how long — instead of an
/// anonymous dot animation.
final class ChatTypingIndicator: NSView {
    private let spinner = NSProgressIndicator()
    private let label = NSTextField(labelWithString: "")
    private let baseText: String
    private var startedAt = Date()
    private var elapsedTimer: Timer?
    /// Live tail of the in-flight answer, shown while streaming so a long
    /// turn visibly progresses instead of looking hung.
    private var detailText: String?

    init(
        label baseText: String = "Thinking",
        interfaceFontFamily: String? = BundledTypography.interfaceFontFamily
    ) {
        self.baseText = baseText
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        label.font = InterfaceTypography.appKitFont(
            family: interfaceFontFamily, size: 11, weight: .medium)
        label.textColor = NSColor.secondaryLabelColor.withAlphaComponent(0.85)
        label.stringValue = baseText + "…"
        label.translatesAutoresizingMaskIntoConstraints = false
        let row = NSStackView(views: [spinner, label])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            spinner.widthAnchor.constraint(equalToConstant: 14),
            spinner.heightAnchor.constraint(equalToConstant: 14),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { elapsedTimer?.invalidate() }

    func startAnimating() {
        spinner.startAnimation(nil)
        startedAt = Date()
        elapsedTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            self?.refreshElapsed()
        }
        RunLoop.main.add(timer, forMode: .common)
        elapsedTimer = timer
        refreshElapsed()
    }

    /// Update (or clear, with nil) the live answer snippet shown alongside
    /// the elapsed-time counter while a turn streams in.
    func setDetail(_ text: String?) {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        detailText = (trimmed?.isEmpty ?? true) ? nil : trimmed
        refreshElapsed()
    }

    private func refreshElapsed() {
        let seconds = Int(Date().timeIntervalSince(startedAt))
        let elapsed = seconds < 2 ? "" : " · \(seconds)s"
        if let detail = detailText {
            let snippet = detail.count > 80 ? "…" + String(detail.suffix(80)) : detail
            label.stringValue = snippet + elapsed
        } else {
            label.stringValue = baseText + "…" + elapsed
        }
    }

    var labelTextForTesting: String { label.stringValue }
}

/// Full-height presentation of the pet assistant for the sidebar CHAT page.
/// It owns its own AppKit views while sharing the assistant's request state.
final class PetAssistantPanelView: NSView {
    enum Presentation: Equatable {
        case sidebar
        case popover
    }

    private let presentation: Presentation
    /// True only when the containing AppKit pane header owns New Chat.
    /// Popovers and the legacy standalone Chat page leave this false so the
    /// canonical ShadKit top bar emits its one action.
    let hasExternalNewChatAction: Bool
    private var config: AppConfig
    private let glassBackground = NSVisualEffectView()
    var onSubmit: ((String, String, String) -> Void)?
    /// Concrete model choices for the composer picker, injected at init so
    /// UI construction stays machine-independent and testable. Mutable so a
    /// model discovered after launch can be appended live.
    private var choices: [PetAssistant.AgentChoice]
    /// Per-provider discovery state driving the model submenus. `nil` means
    /// "not asked yet"; the submenu shows its seed rows until an answer lands.
    private var discovered: [PetAssistant.AgentChoice.Kind: ProviderModels] = [:]
    var onShowFiles: (() -> Void)?
    /// Routes local markdown links from the SwiftUI transcript to the owning
    /// AppKit Files/diff viewer. Returning false keeps normal URL handling.
    var onOpenLink: ((URL) -> Bool)?
    var onTerminalAccessChange: ((Bool) -> Void)?
    var onAddAgent: ((String, String, String?) -> Void)?
    var onSuggestComplementaryAgent: (() -> (String?, String?))?
    var onFastModeChange: ((Bool) -> Void)?
    var onTodoChanged: ((ChatTodo) -> Void)?
    var onToggleAgent: ((String) -> Void)?
    var onEditQueuedPrompt: ((String, String) -> Void)?
    var onDeleteQueuedPrompt: ((String) -> Void)?
    var onSendQueuedPromptNow: ((String) -> Void)?
    var onHandoffQueuedPrompt: ((String) -> Void)?
    var onStop: (() -> Void)?
    var onNewChat: (() -> Void)?
    var onSelectThread: ((String) -> Void)?
    var onClose: (() -> Void)?

    private let newChatButton = NSButton(title: "New", target: nil, action: nil)
    private let closeButton = NSButton()
    private let separator = NSView()
    private let transcriptStack = NSStackView()
    private let transcriptScroll = NSScrollView()
    private let queueStack = NSStackView()
    private let queueScroll = NSScrollView()
    private var queueHeightConstraint: NSLayoutConstraint!
    /// Root constraints for the dormant AppKit surface. The full Shadcn panel
    /// replaces that layout and must not remain constrained by hidden views.
    private var legacyLayoutConstraints: [NSLayoutConstraint] = []
    private let emptyStateLabel = NSTextField(
        labelWithString: "Choose an agent, ask a question, and keep chatting here.")
    // Hidden state stores: the pickers keep selection + agent-control APIs
    // stable while the visible controls are the quiet chip buttons below.
    private let modelPicker = NSPopUpButton()
    private let effortPicker = NSPopUpButton()
    private let modelButton = PrimaryMenuButton()
    private let addAgentButton = NSButton()
    private let modeControl = NSSegmentedControl(
        labels: ["", ""], trackingMode: .selectOne,
        target: nil, action: nil)
    private let effortButton = PrimaryMenuButton()
    private let inputContainer = NSView()
    private let inputScroll = NSScrollView()
    private let input = TabRenameTextView()
    private let attachmentButton = NSButton()
    private let sendButton = NSButton()
    private let sendWrap = NSView()
    private let showFilesButton = NSButton(title: "Show Files", target: nil, action: nil)
    private var queuedMessages: [String] = []
    private var lastQueuedPrompts: [AssistantQueuedPrompt] = []

    init(
        presentation: Presentation,
        config: AppConfig,
        choices: [PetAssistant.AgentChoice] = [.auto],
        hasExternalNewChatAction: Bool = false
    ) {
        self.presentation = presentation
        self.hasExternalNewChatAction = presentation == .sidebar
            && hasExternalNewChatAction
        self.config = config
        self.choices = choices
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        configureSurface()
        configureHeader()
        configureMessages()
        configureComposer()
        installSubviewsAndConstraints()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func configureSurface() {
        wantsLayer = true
        layer?.cornerRadius = presentation == .popover ? 16 : 14
        layer?.masksToBounds = true

        if presentation == .popover {
            layer?.backgroundColor = NSColor.clear.cgColor
            glassBackground.material = .hudWindow
            glassBackground.blendingMode = .behindWindow
            glassBackground.state = .active
            glassBackground.wantsLayer = true
            glassBackground.layer?.cornerRadius = 16
            glassBackground.layer?.borderWidth = 1
            glassBackground.layer?.borderColor = NSColor(white: 1, alpha: 0.14).cgColor
            glassBackground.layer?.masksToBounds = true
        } else {
            // Sidebar chat sits directly on the terminal-theme (black) host —
            // no panel fill or border.
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }

    private func configureHeader() {
        newChatButton.image = NSImage(
            systemSymbolName: "plus", accessibilityDescription: "New chat")
        newChatButton.imagePosition = .imageLeading
        newChatButton.isBordered = false
        newChatButton.font = InterfaceTypography.appKitFont(
            family: config.interfaceFontFace,
            size: InterfaceTypography.defaultPointSize,
            weight: .medium)
        newChatButton.contentTintColor = .labelColor
        newChatButton.target = self
        newChatButton.action = #selector(newChatTapped)
        newChatButton.setAccessibilityLabel("New Chat")
        newChatButton.toolTip = "Start a new chat"
        newChatButton.isHidden = presentation == .sidebar && hasExternalNewChatAction

        closeButton.image = NSImage(
            systemSymbolName: "xmark", accessibilityDescription: "Close")
        closeButton.isBordered = false
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(closeTapped)
        closeButton.toolTip = "Close chat"
        closeButton.isHidden = presentation == .sidebar

        separator.wantsLayer = true
        separator.layer?.backgroundColor = NSColor(white: 1, alpha: 0.08).cgColor
        separator.isHidden = presentation == .sidebar
    }

    private func configureMessages() {
        // Bubble transcript: a vertical stack of per-message views inside a
        // scroll view. Assistant replies render as plain text on the black
        // surface; user messages get a rounded bubble panel.
        transcriptStack.orientation = .vertical
        transcriptStack.alignment = .width
        transcriptStack.distribution = .fill
        transcriptStack.spacing = 14
        transcriptStack.edgeInsets = NSEdgeInsets(top: 2, left: 0, bottom: 10, right: 0)
        transcriptStack.translatesAutoresizingMaskIntoConstraints = false
        let flipped = FlippedClipDocument()
        flipped.translatesAutoresizingMaskIntoConstraints = false
        flipped.addSubview(transcriptStack)
        transcriptScroll.borderType = .noBorder
        transcriptScroll.drawsBackground = false
        transcriptScroll.hasVerticalScroller = true
        transcriptScroll.autohidesScrollers = true
        transcriptScroll.documentView = flipped
        transcriptScroll.isHidden = true
        NSLayoutConstraint.activate([
            flipped.leadingAnchor.constraint(equalTo: transcriptScroll.contentView.leadingAnchor),
            flipped.trailingAnchor.constraint(equalTo: transcriptScroll.contentView.trailingAnchor),
            flipped.topAnchor.constraint(equalTo: transcriptScroll.contentView.topAnchor),
            transcriptStack.topAnchor.constraint(equalTo: flipped.topAnchor),
            transcriptStack.leadingAnchor.constraint(equalTo: flipped.leadingAnchor),
            transcriptStack.trailingAnchor.constraint(equalTo: flipped.trailingAnchor),
            transcriptStack.bottomAnchor.constraint(equalTo: flipped.bottomAnchor),
        ])

        queueStack.orientation = .vertical
        queueStack.alignment = .width
        queueStack.distribution = .fill
        queueStack.spacing = 4
        queueStack.edgeInsets = NSEdgeInsets(top: 1, left: 0, bottom: 1, right: 0)
        queueStack.translatesAutoresizingMaskIntoConstraints = false
        let queueDocument = FlippedClipDocument()
        queueDocument.translatesAutoresizingMaskIntoConstraints = false
        queueDocument.addSubview(queueStack)
        queueScroll.borderType = .noBorder
        queueScroll.drawsBackground = false
        queueScroll.hasVerticalScroller = true
        queueScroll.autohidesScrollers = true
        queueScroll.documentView = queueDocument
        queueScroll.isHidden = true
        NSLayoutConstraint.activate([
            queueDocument.leadingAnchor.constraint(equalTo: queueScroll.contentView.leadingAnchor),
            queueDocument.trailingAnchor.constraint(equalTo: queueScroll.contentView.trailingAnchor),
            queueDocument.topAnchor.constraint(equalTo: queueScroll.contentView.topAnchor),
            queueStack.topAnchor.constraint(equalTo: queueDocument.topAnchor),
            queueStack.leadingAnchor.constraint(equalTo: queueDocument.leadingAnchor),
            queueStack.trailingAnchor.constraint(equalTo: queueDocument.trailingAnchor),
            queueStack.bottomAnchor.constraint(equalTo: queueDocument.bottomAnchor),
        ])

        emptyStateLabel.font = InterfaceTypography.appKitFont(
            family: config.interfaceFontFace, size: 12)
        emptyStateLabel.textColor = NSColor(white: 0.56, alpha: 1)
        emptyStateLabel.alignment = .left
        emptyStateLabel.lineBreakMode = .byWordWrapping
        emptyStateLabel.maximumNumberOfLines = 2

        showFilesButton.target = self
        showFilesButton.action = #selector(showFilesTapped)
        showFilesButton.bezelStyle = .inline
        showFilesButton.font = InterfaceTypography.appKitFont(
            family: config.interfaceFontFace, size: 12, weight: .medium)
        showFilesButton.contentTintColor = .labelColor
        showFilesButton.toolTip = "Show attached files"
        showFilesButton.isHidden = true
    }

    private func configureComposer() {
        modelPicker.controlSize = .small
        modelPicker.font = InterfaceTypography.appKitFont(
            family: config.interfaceFontFace, size: 13, weight: .medium)
        populateModelPicker()
        modelPicker.isHidden = true

        effortPicker.controlSize = .regular
        effortPicker.font = InterfaceTypography.appKitFont(
            family: config.interfaceFontFace,
            size: InterfaceTypography.defaultPointSize)
        effortPicker.menu?.removeAllItems()
        for level in Self.fallbackEfforts {
            effortPicker.menu?.addItem(
                NSMenuItem(title: level, action: nil, keyEquivalent: ""))
        }
        effortPicker.selectItem(at: 0)
        effortPicker.isHidden = true

        styleChip(modelButton)
        modelButton.imagePosition = .imageLeading
        modelButton.menu = makeModelMenu()
        modelButton.toolTip = "Select model"
        refreshModelChip()

        addAgentButton.image = NSImage(
            systemSymbolName: "plus", accessibilityDescription: "Add selected agent")
        addAgentButton.isBordered = false
        addAgentButton.target = self
        addAgentButton.action = #selector(addAgentTapped(_:))
        addAgentButton.toolTip = "Add selected model to this Chat"
        addAgentButton.setAccessibilityLabel("Add selected agent")

        configureModeControl()

        styleChip(effortButton)
        effortButton.menu = makeEffortMenu()
        effortButton.toolTip = "Set reasoning effort"
        refreshEffortChip()

        inputContainer.wantsLayer = true
        inputContainer.layer?.backgroundColor = NSColor(white: 0.055, alpha: 0.72).cgColor
        inputContainer.layer?.cornerRadius = 11
        inputContainer.layer?.borderWidth = 1
        inputContainer.layer?.borderColor = NSColor(white: 1, alpha: 0.10).cgColor

        attachmentButton.image = NSImage(
            systemSymbolName: "paperclip", accessibilityDescription: "Attach")
        attachmentButton.isBordered = false
        attachmentButton.contentTintColor = .secondaryLabelColor
        attachmentButton.target = self
        attachmentButton.action = #selector(attachmentTapped)
        attachmentButton.toolTip = "Attach files"

        input.font = InterfaceTypography.appKitFont(
            family: config.interfaceFontFace,
            size: InterfaceTypography.defaultPointSize)
        input.textColor = .labelColor
        input.insertionPointColor = .labelColor
        input.drawsBackground = false
        input.isRichText = false
        input.isVerticallyResizable = false
        input.isHorizontallyResizable = true
        input.autoresizingMask = [.height]
        input.frame = NSRect(x: 0, y: 0, width: 200, height: 32)
        input.minSize = NSSize(width: 0, height: 32)
        input.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: 32)
        input.textContainerInset = NSSize(width: 3, height: 7)
        input.textContainer?.lineFragmentPadding = 0
        input.textContainer?.maximumNumberOfLines = 1
        input.textContainer?.lineBreakMode = .byClipping
        input.textContainer?.widthTracksTextView = false
        input.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude, height: 32)
        input.onCommit = { [weak self] in self?.submit() }

        inputScroll.borderType = .noBorder
        inputScroll.drawsBackground = false
        inputScroll.hasHorizontalScroller = false
        inputScroll.hasVerticalScroller = false
        inputScroll.documentView = input

        let sendConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        sendButton.image = NSImage(
            systemSymbolName: "arrow.up", accessibilityDescription: "Send")?
            .withSymbolConfiguration(sendConfig)
        sendButton.isBordered = false
        sendButton.imagePosition = .imageOnly
        sendButton.bezelStyle = .regularSquare
        sendButton.focusRingType = .none
        sendButton.contentTintColor = .white
        sendButton.target = self
        sendButton.action = #selector(sendTapped)
        sendButton.toolTip = "Send message (⏎)"

        // The circle lives on a fixed-size wrapper, not the button: NSButton's
        // .regularSquare bezel installs a required intrinsic-height constraint
        // (~36pt) that beats an explicit height, distorting the button into a
        // vertical oval. The wrapper is a plain NSView, so its 30x30 is exact.
        sendWrap.wantsLayer = true
        sendWrap.layer?.backgroundColor = CodePalette.selectionAccent.cgColor
        sendWrap.layer?.cornerRadius = 15
        sendWrap.layer?.masksToBounds = true
    }

    private func configureModeControl() {
        modeControl.segmentStyle = .rounded
        modeControl.controlSize = .small
        modeControl.selectedSegment = 0
        modeControl.target = self
        modeControl.action = #selector(modeChanged(_:))
        modeControl.setImage(
            NSImage(
                systemSymbolName: "bubble.left",
                accessibilityDescription: "Chat mode"),
            forSegment: 0)
        modeControl.setImage(
            NSImage(
                systemSymbolName: "terminal",
                accessibilityDescription: "Terminal mode"),
            forSegment: 1)
        modeControl.setToolTip("Chat mode", forSegment: 0)
        modeControl.setToolTip("Terminal mode", forSegment: 1)
        modeControl.setAccessibilityLabel("Chat execution mode")
        modeControl.setAccessibilityHelp(
            "Choose workspace Chat mode or attached visible Terminal mode")
    }

    /// The composer's currently-selected model choice. Read at submit time.
    var selectedChoice: PetAssistant.AgentChoice {
        modelPicker.selectedItem?.representedObject as? PetAssistant.AgentChoice ?? .auto
    }

    /// The composer's selected reasoning effort (Auto/Low/Medium/High).
    var selectedEffort: String { effortPicker.titleOfSelectedItem ?? "Auto" }

    /// Agent/self-control: select a model by name — exact title first (e.g.
    /// "Claude Sonnet 5"), then a case-insensitive substring ("claude",
    /// "gpt", "auto"). Returns false if nothing matched.
    @discardableResult
    func selectModel(named name: String) -> Bool {
        let q = name.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty, let items = modelPicker.menu?.items else { return false }
        if let item = items.first(where: { $0.title.lowercased() == q })
            ?? items.first(where: { $0.title.lowercased().contains(q) }) {
            modelPicker.select(item)
            refreshModelChip()
            return true
        }
        return false
    }

    @discardableResult
    func selectProvider(_ kind: PetAssistant.AgentChoice.Kind) -> Bool {
        guard let item = modelPicker.menu?.items.first(where: {
            ($0.representedObject as? PetAssistant.AgentChoice)?.kind == kind
        }) else { return false }
        modelPicker.select(item)
        refreshModelChip()
        return true
    }

    /// Agent/self-control: select reasoning effort by name (auto/low/medium/high).
    @discardableResult
    func selectEffort(named name: String) -> Bool {
        let q = name.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty, let items = effortPicker.menu?.items else { return false }
        if let item = items.first(where: { $0.title.lowercased() == q }) {
            effortPicker.select(item)
            refreshEffortChip()
            return true
        }
        return false
    }

    /// Provider glyph for a picker row: the real models.dev brand logo
    /// (bundled SVG, tinted as a template) for Claude/Codex/Apple, or the
    /// SF Symbol for Auto / when an asset is missing.
    static func providerImage(for choice: PetAssistant.AgentChoice) -> NSImage? {
        let logoAsset: String?
        switch choice.kind {
        case .claude: logoAsset = "anthropic"
        case .codex: logoAsset = "openai"
        case .apple: logoAsset = "apple"
        case .opencode: logoAsset = "opencode"   // no asset yet → SF Symbol fallback
        case .hermes: logoAsset = "hermes"
        case .amp: logoAsset = "amp"
        case .auto: logoAsset = nil
        }
        if let logoAsset,
           let url = Bundle.infinittyResourceURL(
               forResource: logoAsset, withExtension: "svg", subdirectory: "Logos"),
           let data = try? Data(contentsOf: url),
           let image = NSImage(data: data), image.isValid {
            image.size = NSSize(width: 14, height: 14)
            image.isTemplate = true
            let tinted = NSImage(size: image.size, flipped: false) { rect in
                choice.tint.set()
                rect.fill()
                image.draw(in: rect, from: .zero, operation: .destinationIn, fraction: 1)
                return true
            }
            tinted.isTemplate = false
            return tinted
        }
        guard let symbol = NSImage(
            systemSymbolName: choice.symbolName, accessibilityDescription: choice.displayName)
        else { return nil }
        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(hierarchicalColor: choice.tint))
        return symbol.withSymbolConfiguration(cfg)
    }

    override func layout() {
        super.layout()
        let side = min(sendWrap.bounds.width, sendWrap.bounds.height)
        if side > 0 { sendWrap.layer?.cornerRadius = side / 2 }
        let clip = inputScroll.contentView.bounds
        guard clip.width > 0, clip.height > 0 else { return }
        input.minSize = NSSize(width: 0, height: clip.height)
        input.frame = NSRect(x: 0, y: 0, width: clip.width, height: clip.height)
        input.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude, height: clip.height)
    }

    private func installSubviewsAndConstraints() {
        if presentation == .popover {
            glassBackground.translatesAutoresizingMaskIntoConstraints = false
            addSubview(glassBackground)
            NSLayoutConstraint.activate([
                glassBackground.topAnchor.constraint(equalTo: topAnchor),
                glassBackground.leadingAnchor.constraint(equalTo: leadingAnchor),
                glassBackground.trailingAnchor.constraint(equalTo: trailingAnchor),
                glassBackground.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }

        inputContainer.addSubview(attachmentButton)
        inputContainer.addSubview(inputScroll)
        sendWrap.addSubview(sendButton)
        inputContainer.addSubview(sendWrap)
        let views = [
            newChatButton, closeButton,
            separator, transcriptScroll, emptyStateLabel, showFilesButton, queueScroll,
            modelPicker, modelButton, addAgentButton, modeControl, effortButton, inputContainer, attachmentButton,
            inputScroll, sendButton, sendWrap,
        ]
        for view in views { view.translatesAutoresizingMaskIntoConstraints = false }
        for view in [
            newChatButton, closeButton, separator,
            transcriptScroll, emptyStateLabel, showFilesButton, queueScroll,
            modelButton, addAgentButton, modeControl, effortButton, inputContainer,
        ] { addSubview(view) }

        legacyLayoutConstraints = headerConstraints() + bodyConstraints() + composerConstraints()
        NSLayoutConstraint.activate(legacyLayoutConstraints)
        installShadcnTranscriptIfEnabled()
    }

    /// Lays the ShadKit transcript over the same rect the AppKit scroll
    /// view occupies. Only the transcript is swapped — the composer, queue and
    /// model pickers are untouched.
    /// Maps an agent kind to the identifier the composer's picker uses.
    private static func agentIdentifier(for kind: PetAssistant.AgentChoice.Kind) -> String {
        switch kind {
        case .auto: "auto"
        case .claude: "claude"
        case .codex: "codex"
        case .opencode: "opencode"
        case .hermes: "hermes"
        case .amp: "amp"
        case .apple: "apple"
        }
    }

    private func installShadcnTranscriptIfEnabled() {
        guard ShadcnChatFeature.isEnabled else { return }

        // Replace the whole surface. Every AppKit child is hidden rather than
        // removed so the existing wiring (and its tests) keeps working, while
        // the SwiftUI panel owns the visible layout.
        NSLayoutConstraint.deactivate(legacyLayoutConstraints)
        for child in subviews { child.isHidden = true }

        let host = ShadcnAssistantHost(
            config: config,
            hasExternalNewChatAction: hasExternalNewChatAction)
        host.onOpenLink = { [weak self] url in
            self?.onOpenLink?(url) ?? false
        }
        // Forward the panel's chosen model/effort — never ignore them in
        // favour of AppKit-only state. selectChoice/onModelChange keep the two
        // in lockstep; if they diverge, the panel is the surface the user saw.
        host.model.onSubmit = { [weak self] request, model, effort in
            guard let self else { return }
            if let choice = self.choices.first(where: { $0.displayName == model }) {
                self.selectChoice(choice)
            }
            self.effortPicker.selectItem(withTitle: effort)
            self.onSubmit?(request, model, effort)
        }
        host.model.onNewChat = { [weak self] in self?.onNewChat?() }
        host.model.onSelectThread = { [weak self] id in self?.onSelectThread?(id) }

        // Agent = provider kinds; Model = concrete choices under the kind.
        // Selecting either routes through selectChoice so submit/routing see it.
        host.model.onAgentChange = { [weak self] name in
            guard let self else { return }
            self.applyShadcnAgentSelection(name)
        }
        host.model.onModelChange = { [weak self] name in
            guard let self else { return }
            if let choice = self.choices.first(where: { $0.displayName == name }) {
                self.selectChoice(choice)
            }
            self.syncShadcnComposerState()
        }
        host.model.onEffortChange = { [weak self] value in
            guard let self else { return }
            self.effortPicker.selectItem(withTitle: value)
            self.refreshEffortChip()
            self.syncShadcnComposerState()
        }
        host.runState.onFastModeChange = { [weak self] enabled in
            self?.onFastModeChange?(enabled)
        }
        host.runState.onTodoChanged = { [weak self] todo in
            self?.onTodoChanged?(todo)
        }
        host.model.onTerminalAccessChange = { [weak self] enabled in
            self?.onTerminalAccessChange?(enabled)
        }
        host.model.onAddAgent = { [weak self] model, effort in
            self?.onAddAgent?(model, effort, nil)
        }
        host.model.onToggleAgent = { [weak self] id in
            self?.onToggleAgent?(id)
        }
        host.runState.onEditQueuedPrompt = { [weak self] groupID, text in
            self?.onEditQueuedPrompt?(groupID, text)
        }
        host.runState.onDeleteQueuedPrompt = { [weak self] groupID in
            self?.onDeleteQueuedPrompt?(groupID)
        }
        host.runState.onSendQueuedPromptNow = { [weak self] groupID in
            self?.onSendQueuedPromptNow?(groupID)
        }
        host.runState.onHandoffQueuedPrompt = { [weak self] groupID in
            self?.onHandoffQueuedPrompt?(groupID)
        }
        host.model.onStop = { [weak self] in self?.onStop?() }

        // Seed the three pickers from the live AppKit selection store.
        syncShadcnComposerState(into: host)

        let panel = host.view!
        panel.translatesAutoresizingMaskIntoConstraints = false
        // Menus open upward into the transcript; clipping them at the rounded
        // corner would reintroduce the bottom-picker bug the upward edge fixes.
        // Popover glass also masks — turn that off so the composer footer isn't
        // sliced by the 16pt corner radius.
        layer?.masksToBounds = false
        clipsToBounds = false
        glassBackground.layer?.masksToBounds = false
        glassBackground.clipsToBounds = false
        addSubview(panel)
        // Popover: keep content slightly inside the rounded chrome so chips
        // and the input aren't cut by the popover window's clip shape.
        let edge: CGFloat = presentation == .popover ? 1 : 0
        let bottomInset: CGFloat = presentation == .popover ? 6 : 0
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: edge),
            panel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -edge),
            panel.topAnchor.constraint(equalTo: topAnchor, constant: edge),
            panel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -bottomInset),
        ])

        // The AppKit text view is hidden now; if it kept first responder it
        // would swallow every keystroke into a field nobody can see.
        DispatchQueue.main.async { [weak self, weak panel] in
            guard let self, let panel else { return }
            let current = self.window?.firstResponder
            if current == nil || current === self.input || current === self.window {
                self.window?.makeFirstResponder(panel.focusTarget)
            }
        }

        shadcnPanel = host
    }

    func applyConfig(_ config: AppConfig) {
        self.config = config
        applyInterfaceFontRecursively(config.interfaceFontFace)
        shadcnTranscript?.setMessageFontSize(config.interfaceFontSize)
        shadcnPanel?.applyAppearance(config: config)
    }

    /// Observe only the backend conversation represented by this panel's
    /// selected thread. Replacing the scope cancels just this panel's token.
    func setToolEventScopeID(_ scopeID: String?) {
        setToolEventScopeIDs(scopeID.map { [$0] } ?? [])
    }

    /// Observe every live backend epoch at once. Concurrent agents run in
    /// separate keyed conversations, so a single scope would hide the tool
    /// activity of every lane but one. The live list is intentionally not
    /// cleared when an epoch finishes: the host folds those parts into the
    /// completed assistant row before the next turn starts.
    func setToolEventScopeIDs(_ scopeIDs: [String]) {
        let wanted = Set(scopeIDs)
        guard wanted != Set(toolEventSubscriptions.keys) else { return }
        for (scopeID, subscription) in toolEventSubscriptions
        where !wanted.contains(scopeID) {
            subscription.cancel()
            toolEventSubscriptions.removeValue(forKey: scopeID)
        }
        guard let host = shadcnPanel else { return }
        for scopeID in wanted where toolEventSubscriptions[scopeID] == nil {
            toolEventSubscriptions[scopeID] = AssistantToolEventBus.subscribe(
                scopeID: scopeID
            ) { [weak host] event in
                guard let host else { return }
                MainActor.assumeIsolated { host.applyToolEvent(event) }
            }
        }
    }

    /// Observe approval prompts for the exact same backend epoch as tool cards.
    /// A fresh snapshot on every scope change preserves prompts while the user
    /// switches between Chat threads.
    func setApprovalEventScopeID(_ scopeID: String?) {
        guard approvalEventScopeID != scopeID else { return }
        approvalEventScopeID = scopeID
        approvalEventSubscription?.cancel()
        approvalEventSubscription = nil
        shadcnPanel?.setApprovalRequests([])
        guard let scopeID, let host = shadcnPanel else { return }
        host.setApprovalRequests(
            AssistantApprovalBroker.shared.pendingRequests(scopeID: scopeID))
        approvalEventSubscription = AssistantApprovalEventBus.subscribe(
            scopeID: scopeID
        ) { [weak host] _ in
            guard let host else { return }
            host.setApprovalRequests(
                AssistantApprovalBroker.shared.pendingRequests(scopeID: scopeID))
        }
    }

    func setRunTelemetry(_ telemetry: AssistantRunTelemetrySnapshot) {
        shadcnPanel?.setRunTelemetry(telemetry)
    }

    func setFastModeEnabled(_ enabled: Bool) {
        guard let shadcnPanel else { return }
        let available = selectedChoice.supportsFastMode
        shadcnPanel.setFastMode(
            available: available,
            enabled: available && enabled)
        if enabled && !available {
            onFastModeChange?(false)
        }
    }

    func setTodos(_ todos: [ChatTodo]) {
        shadcnPanel?.runState.setTodos(todos)
    }

    private func headerConstraints() -> [NSLayoutConstraint] {
        if presentation == .sidebar {
            guard !hasExternalNewChatAction else { return [] }
            return [
                newChatButton.topAnchor.constraint(equalTo: topAnchor, constant: 5),
                newChatButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
                newChatButton.trailingAnchor.constraint(
                    lessThanOrEqualTo: trailingAnchor, constant: -10),
                newChatButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),
            ]
        }
        let newChatTrailing = presentation == .popover
            ? newChatButton.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -8)
            : newChatButton.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -13)
        return [
            newChatButton.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            newChatButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 13),
            newChatTrailing,
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
            closeButton.centerYAnchor.constraint(equalTo: newChatButton.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 22),
            separator.topAnchor.constraint(equalTo: topAnchor, constant: 46),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            separator.heightAnchor.constraint(equalToConstant: 1),
        ]
    }

    private func bodyConstraints() -> [NSLayoutConstraint] {
        let transcriptTop: NSLayoutConstraint
        let emptyTop: NSLayoutConstraint
        if presentation == .sidebar, !hasExternalNewChatAction {
            transcriptTop = transcriptScroll.topAnchor.constraint(
                equalTo: newChatButton.bottomAnchor, constant: 5)
            emptyTop = emptyStateLabel.topAnchor.constraint(
                equalTo: newChatButton.bottomAnchor, constant: 7)
        } else if presentation == .sidebar {
            transcriptTop = transcriptScroll.topAnchor.constraint(equalTo: topAnchor)
            emptyTop = emptyStateLabel.topAnchor.constraint(equalTo: topAnchor, constant: 2)
        } else {
            transcriptTop = transcriptScroll.topAnchor.constraint(
                equalTo: separator.bottomAnchor, constant: 4)
            emptyTop = emptyStateLabel.topAnchor.constraint(
                equalTo: separator.bottomAnchor, constant: 18)
        }
        queueHeightConstraint = queueScroll.heightAnchor.constraint(equalToConstant: 0)
        return [
            transcriptTop,
            transcriptScroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            transcriptScroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            transcriptScroll.bottomAnchor.constraint(equalTo: queueScroll.topAnchor, constant: -6),
            emptyTop,
            emptyStateLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            emptyStateLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -18),
            showFilesButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            showFilesButton.bottomAnchor.constraint(equalTo: queueScroll.topAnchor, constant: -6),
            queueScroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            queueScroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            queueScroll.bottomAnchor.constraint(equalTo: inputContainer.topAnchor, constant: -6),
            queueHeightConstraint,
        ]
    }

    private func composerConstraints() -> [NSLayoutConstraint] {
        [
            inputContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            inputContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            inputContainer.bottomAnchor.constraint(equalTo: modelButton.topAnchor, constant: -7),
            inputContainer.heightAnchor.constraint(equalToConstant: 44),
            modelButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            modelButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            modelButton.widthAnchor.constraint(lessThanOrEqualToConstant: 190),
            addAgentButton.leadingAnchor.constraint(equalTo: modelButton.trailingAnchor, constant: 2),
            addAgentButton.centerYAnchor.constraint(equalTo: modelButton.centerYAnchor),
            addAgentButton.widthAnchor.constraint(equalToConstant: 24),
            modeControl.leadingAnchor.constraint(equalTo: addAgentButton.trailingAnchor, constant: 4),
            modeControl.centerYAnchor.constraint(equalTo: modelButton.centerYAnchor),
            modeControl.widthAnchor.constraint(equalToConstant: 58),
            effortButton.leadingAnchor.constraint(equalTo: modeControl.trailingAnchor, constant: 6),
            effortButton.centerYAnchor.constraint(equalTo: modelButton.centerYAnchor),
            effortButton.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            attachmentButton.leadingAnchor.constraint(equalTo: inputContainer.leadingAnchor, constant: 8),
            attachmentButton.centerYAnchor.constraint(equalTo: inputContainer.centerYAnchor),
            attachmentButton.widthAnchor.constraint(equalToConstant: 24),
            inputScroll.leadingAnchor.constraint(equalTo: attachmentButton.trailingAnchor, constant: 4),
            inputScroll.trailingAnchor.constraint(equalTo: sendWrap.leadingAnchor, constant: -6),
            inputScroll.centerYAnchor.constraint(equalTo: inputContainer.centerYAnchor),
            inputScroll.heightAnchor.constraint(equalToConstant: 32),
            sendWrap.trailingAnchor.constraint(equalTo: inputContainer.trailingAnchor, constant: -7),
            sendWrap.bottomAnchor.constraint(equalTo: inputContainer.bottomAnchor, constant: -7),
            sendWrap.widthAnchor.constraint(equalToConstant: 30),
            sendWrap.heightAnchor.constraint(equalToConstant: 30),
            sendButton.centerXAnchor.constraint(equalTo: sendWrap.centerXAnchor),
            sendButton.centerYAnchor.constraint(equalTo: sendWrap.centerYAnchor),
            sendButton.widthAnchor.constraint(equalToConstant: 30),
            sendButton.heightAnchor.constraint(equalToConstant: 30),
        ]
    }

    private var lastMessages: [AssistantChatMessage] = []
    private var typingIndicator: ChatTypingIndicator?
    /// Non-nil when `INFINITTY_SHADCN_CHAT=1` swapped in the SwiftUI transcript.
    private var shadcnTranscript: ShadcnTranscriptHostView?
    /// Non-nil when the whole panel is the ShadKit one.
    private var shadcnPanel: ShadcnAssistantHost?
    private var toolEventSubscriptions:
        [String: AssistantToolEventBus.Subscription] = [:]
    private var approvalEventSubscription: AssistantApprovalEventBus.Subscription?
    private var approvalEventScopeID: String?

    /// Backend-conversation scope this panel is bound to. An MCP client spawned
    /// by this Chat carries the same value in INFINITTY_ASSISTANT_SCOPE, which
    /// is how the app tells which pane a calling agent is actually sitting in.
    var assistantScopeID: String? { approvalEventScopeID }

    func setMessages(_ messages: [AssistantChatMessage]) {
        lastMessages = messages
        rebuildTranscript()
    }

    func setMessages(_ messages: [(role: String, text: String)]) {
        setMessages(messages.map { AssistantChatMessage(role: $0.role, text: $0.text) })
    }

    func setQueuedMessages(_ prompts: [AssistantQueuedPrompt]) {
        lastQueuedPrompts = prompts
        let messages = prompts.map { prompt -> String in
            guard let agentLabel = prompt.agentLabel else { return prompt.text }
            let state = prompt.isRunning ? "running" : "queued"
            return "\(agentLabel) · \(state) — \(prompt.text)"
        }
        queuedMessages = messages
        if let shadcnPanel {
            shadcnPanel.setQueuedMessages(prompts)
            return
        }
        queueStack.arrangedSubviews.forEach {
            queueStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        for message in messages {
            queueStack.addArrangedSubview(QueuedChatMessageView(
                text: message, interfaceFontFamily: config.interfaceFontFace))
        }
        queueScroll.isHidden = messages.isEmpty
        queueHeightConstraint?.constant = messages.isEmpty
            ? 0
            : min(CGFloat(messages.count) * 32 + CGFloat(max(messages.count - 1, 0)) * 4, 92)
        layoutSubtreeIfNeeded()
        if let document = queueScroll.documentView {
            queueScroll.contentView.scrollToVisible(
                NSRect(x: 0, y: document.bounds.maxY - 1, width: 1, height: 1))
        }
    }

    func setComposerProjectRoot(_ path: String?) {
        shadcnPanel?.setProjectRoot(path)
    }

    func setQueuedPromptGroups(_ groups: [TitermQueuedPromptGroup]) {
        shadcnPanel?.setQueuedPromptGroups(groups)
    }

    func editQueuedPromptForTesting(_ groupID: String, text: String) {
        onEditQueuedPrompt?(groupID, text)
    }

    func deleteQueuedPromptForTesting(_ groupID: String) {
        onDeleteQueuedPrompt?(groupID)
    }

    func sendQueuedPromptNowForTesting(_ groupID: String) {
        onSendQueuedPromptNow?(groupID)
    }

    func handoffQueuedPromptForTesting(_ groupID: String) {
        onHandoffQueuedPrompt?(groupID)
    }

    private func rebuildTranscript() {
        if let shadcnPanel {
            shadcnPanel.setMessages(lastMessages)
            return
        }
        if let shadcnTranscript {
            shadcnTranscript.setMessages(lastMessages)
            let showTranscript = !lastMessages.isEmpty || typingIndicator != nil
            emptyStateLabel.isHidden = showTranscript
            shadcnTranscript.isHidden = !showTranscript
            // The AppKit stack stays out of the way entirely in this mode.
            transcriptScroll.isHidden = true
            return
        }

        transcriptStack.arrangedSubviews.forEach {
            transcriptStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        for message in lastMessages {
            let row = ChatMessageView(
                role: message.role, text: message.text,
                timestamp: message.createdAt, tokenCount: message.tokenCount,
                author: message.author,
                interfaceFontFamily: config.interfaceFontFace)
            transcriptStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: transcriptStack.widthAnchor).isActive = true
        }
        if let typingIndicator {
            transcriptStack.addArrangedSubview(typingIndicator)
            typingIndicator.widthAnchor.constraint(equalTo: transcriptStack.widthAnchor).isActive = true
            typingIndicator.startAnimating()
        }
        let showTranscript = !lastMessages.isEmpty || typingIndicator != nil
        emptyStateLabel.isHidden = showTranscript
        transcriptScroll.isHidden = !showTranscript
        layoutSubtreeIfNeeded()
        if let doc = transcriptScroll.documentView {
            transcriptScroll.contentView.scrollToVisible(
                NSRect(x: 0, y: doc.bounds.maxY - 1, width: 1, height: 1))
        }
    }

    func setThinking(_ thinking: Bool, label: String? = nil) {
        input.isEditable = true
        sendWrap.alphaValue = 1
        shadcnTranscript?.setThinking(thinking, label: label)
        if let shadcnPanel {
            shadcnPanel.setThinking(thinking, label: label)
            return
        }
        if thinking, typingIndicator == nil {
            typingIndicator = ChatTypingIndicator(
                label: label ?? "Thinking",
                interfaceFontFamily: config.interfaceFontFace)
            rebuildTranscript()
        } else if !thinking, typingIndicator != nil {
            typingIndicator = nil
            rebuildTranscript()
        }
    }

    /// Live-stream the in-flight answer tail into the thinking indicator.
    ///
    /// The ShadKit transcript renders the same tail as a real assistant
    /// turn, so markdown and code blocks appear as they arrive rather than as a
    /// single-line detail string.
    func setStreamingText(_ text: String?) {
        if let shadcnPanel {
            shadcnPanel.setStreamingText(text)
            return
        }
        typingIndicator?.setDetail(text)
        shadcnTranscript?.setStreamingText(text)
    }

    func setHasFiles(_ hasFiles: Bool) {
        showFilesButton.isHidden = !hasFiles
        shadcnPanel?.setHasFiles(hasFiles)
    }

    func setTerminalAccess(available: Bool, enabled: Bool) {
        modeControl.setEnabled(true, forSegment: 0)
        modeControl.setEnabled(available, forSegment: 1)
        modeControl.setToolTip(
            available ? "Terminal mode" : "No terminal attached",
            forSegment: 1)
        modeControl.selectedSegment = available && enabled ? 1 : 0
        shadcnPanel?.setTerminalAccess(available: available, enabled: enabled)
    }

    func setThreads(_ threads: [(id: String, title: String)], activeId: String?) {
        shadcnPanel?.setThreads(threads, activeId: activeId)
    }

    func applyToolEvent(_ event: AssistantToolEvent) {
        shadcnPanel?.applyToolEvent(event)
    }

    func setRoster(_ agents: [ConfiguredChatAgent]) {
        shadcnPanel?.setRoster(agents)
    }

    func setStreamingAuthor(_ author: String?) {
        shadcnPanel?.setStreamingAuthor(author)
        shadcnTranscript?.setStreamingAuthor(author)
    }

    func focusInput() {
        // With the ShadKit panel installed the AppKit input is hidden, so
        // making it first responder sends every keystroke into a view nobody
        // can see. Hand focus to the composer's real NSTextView (the AppKit
        // path ShadKit uses), falling back to the hosting view.
        if let shadcnPanel {
            let root = shadcnPanel.view.focusTarget
            if let textView = Self.firstNSTextView(in: root) {
                window?.makeFirstResponder(textView)
            } else {
                window?.makeFirstResponder(root)
            }
            return
        }
        window?.makeFirstResponder(input)
    }

    private static func firstNSTextView(in root: NSView) -> NSTextView? {
        if let textView = root as? NSTextView { return textView }
        for child in root.subviews {
            if let found = firstNSTextView(in: child) { return found }
        }
        return nil
    }

    private func submit() {
        let request = input.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty else { return }
        input.string = ""
        onSubmit?(request, selectedChoice.displayName, selectedEffort)
    }

    @objc private func sendTapped(_ sender: Any?) { submit() }
    @objc private func showFilesTapped(_ sender: Any?) { onShowFiles?() }
    @objc private func addAgentTapped(_ sender: Any?) {
        // In auto mode, suggest a complementary agent automatically
        let (suggestedModel, suggestedEffort) =
            onSuggestComplementaryAgent?() ?? (nil, nil)
        let model = suggestedModel ?? selectedChoice.displayName
        let effort = suggestedEffort ?? selectedEffort

        // Show a sheet to allow the user to optionally customize the agent name
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 140), styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = "Name This Agent"
        panel.isFloatingPanel = true
        panel.level = .modalPanel

        let contentView = NSView()
        contentView.wantsLayer = true

        let label = NSTextField(labelWithString: "Custom name (optional):")
        label.translatesAutoresizingMaskIntoConstraints = false

        let textField = NSTextField()
        textField.translatesAutoresizingMaskIntoConstraints = false
        textField.placeholderString = "e.g., architect, reviewer"
        textField.lineBreakMode = .byClipping

        let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        let addButton = NSButton(title: "Add Agent", target: nil, action: nil)
        addButton.translatesAutoresizingMaskIntoConstraints = false
        addButton.bezelStyle = .rounded
        addButton.keyEquivalent = "\r"

        contentView.addSubview(label)
        contentView.addSubview(textField)
        contentView.addSubview(cancelButton)
        contentView.addSubview(addButton)

        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
            label.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            textField.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 8),
            textField.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            textField.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            textField.heightAnchor.constraint(equalToConstant: 22),
            cancelButton.topAnchor.constraint(equalTo: textField.bottomAnchor, constant: 12),
            cancelButton.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            addButton.topAnchor.constraint(equalTo: textField.bottomAnchor, constant: 12),
            addButton.leadingAnchor.constraint(equalTo: cancelButton.trailingAnchor, constant: 8),
            addButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            cancelButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12),
            addButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12),
        ])

        panel.contentView = contentView

        // Wire up the buttons using closures captured in targets
        cancelButton.target = self
        cancelButton.action = #selector(closeAgentNamePanel(_:))
        objc_setAssociatedObject(cancelButton, "panel", panel, .OBJC_ASSOCIATION_ASSIGN)

        addButton.target = self
        addButton.action = #selector(submitAgentName(_:))

        // Store the context needed in the add button
        objc_setAssociatedObject(addButton, "model", model, .OBJC_ASSOCIATION_COPY)
        objc_setAssociatedObject(addButton, "effort", effort, .OBJC_ASSOCIATION_COPY)
        objc_setAssociatedObject(addButton, "textField", textField, .OBJC_ASSOCIATION_ASSIGN)
        objc_setAssociatedObject(addButton, "panel", panel, .OBJC_ASSOCIATION_ASSIGN)

        // Make the text field the first responder and show the panel
        textField.becomeFirstResponder()
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func closeAgentNamePanel(_ sender: NSButton) {
        let panel = objc_getAssociatedObject(sender, "panel") as? NSPanel
        panel?.close()
    }

    @objc private func submitAgentName(_ sender: NSButton) {
        let model = objc_getAssociatedObject(sender, "model") as? String ?? ""
        let effort = objc_getAssociatedObject(sender, "effort") as? String ?? ""
        let textField = objc_getAssociatedObject(sender, "textField") as? NSTextField
        let panel = objc_getAssociatedObject(sender, "panel") as? NSPanel

        let customName = textField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let alias = customName?.isEmpty == false ? customName : nil

        onAddAgent?(model, effort, alias)
        panel?.close()
    }
    @objc private func modeChanged(_ sender: NSSegmentedControl) {
        let enabled = sender.selectedSegment == 1
        onTerminalAccessChange?(enabled)
    }
    @objc private func newChatTapped(_ sender: Any?) { onNewChat?() }
    @objc private func closeTapped(_ sender: Any?) { onClose?() }

    /// Shared look for the two quiet composer chips (model + effort): flat,
    /// small, labeled — no stock popup bezel.
    private func styleChip(_ button: NSButton) {
        button.isBordered = false
        button.font = InterfaceTypography.appKitFont(
            family: config.interfaceFontFace, size: 12, weight: .medium)
        button.contentTintColor = .secondaryLabelColor
        button.wantsLayer = true
        button.layer?.backgroundColor = NSColor(white: 1, alpha: 0.06).cgColor
        button.layer?.borderColor = NSColor(white: 1, alpha: 0.08).cgColor
        button.layer?.borderWidth = 1
        button.layer?.cornerRadius = 7
    }

    /// The visible model chip menu: `Auto`, then one submenu per provider that
    /// is actually installed. Provider models are *not* fetched here — each
    /// submenu resolves when it opens (see `menuNeedsUpdate`), so dropping the
    /// chip never spawns five agent processes.
    private func makeModelMenu() -> NSMenu {
        let menu = NSMenu(title: "Model")
        menu.autoenablesItems = false

        if let autoItem = modelPicker.menu?.items.first(where: {
            ($0.representedObject as? PetAssistant.AgentChoice)?.kind == .auto
        }) {
            menu.addItem(selectableItem(for: autoItem))
        }

        let providers = orderedProviderKinds()
        if !providers.isEmpty { menu.addItem(.separator()) }
        for kind in providers {
            let item = NSMenuItem(title: kind.providerLabel, action: nil, keyEquivalent: "")
            item.image = PetAssistantPanelView.providerImage(
                for: PetAssistant.AgentChoice(
                    kind: kind, modelID: nil, displayName: kind.providerLabel,
                    symbolName: kind.symbolName))
            let submenu = NSMenu(title: kind.providerLabel)
            submenu.autoenablesItems = false
            submenu.delegate = self
            submenu.identifier = NSUserInterfaceItemIdentifier(kind.configuredProviderKey)
            populate(submenu, for: kind)
            item.submenu = submenu
            menu.addItem(item)
        }
        menu.applyInterfaceFontRecursively(config.interfaceFontFace)
        return menu
    }

    /// Providers with at least one choice, in the picker's own order.
    private func orderedProviderKinds() -> [PetAssistant.AgentChoice.Kind] {
        var seen = Set<PetAssistant.AgentChoice.Kind>()
        var out: [PetAssistant.AgentChoice.Kind] = []
        for choice in choices where choice.kind != .auto && choice.kind != .apple {
            if seen.insert(choice.kind).inserted { out.append(choice.kind) }
        }
        return out
    }

    /// Render a provider's current discovery state into its submenu. Called on
    /// build and again each time an answer (or failure) lands.
    private func populate(_ menu: NSMenu, for kind: PetAssistant.AgentChoice.Kind) {
        menu.removeAllItems()
        switch discovered[kind] {
        case .loading:
            menu.addItem(disabledItem("Loading…"))
        case .failed(let message):
            menu.addItem(disabledItem("⚠ \(message)"))
            let retry = NSMenuItem(
                title: "Retry", action: #selector(retryDiscovery(_:)), keyEquivalent: "")
            retry.target = self
            retry.representedObject = kind.configuredProviderKey
            menu.addItem(retry)
        case .loaded(let models):
            addModelItems(models, to: menu, kind: kind)
        case nil:
            // Not asked yet — show what the picker was seeded with so the menu
            // is never empty, and let `menuNeedsUpdate` fetch the real list.
            addModelItems(seededModels(for: kind), to: menu, kind: kind)
        }
        menu.applyInterfaceFontRecursively(config.interfaceFontFace)
    }

    /// One row per model, or a level of sub-provider groups when the provider
    /// returns too many to read flat (only opencode does today, at 123).
    private func addModelItems(
        _ models: [DiscoveredModel], to menu: NSMenu, kind: PetAssistant.AgentChoice.Kind
    ) {
        guard !models.isEmpty else {
            menu.addItem(disabledItem("No models."))
            return
        }
        guard ModelDiscovery.shouldGroup(models) else {
            for model in models { menu.addItem(modelItem(model, kind: kind)) }
            return
        }
        var order: [String] = []
        var grouped: [String: [DiscoveredModel]] = [:]
        for model in models {
            let group = model.group ?? "Other"
            if grouped[group] == nil { order.append(group) }
            grouped[group, default: []].append(model)
        }
        for group in order {
            let item = NSMenuItem(title: group, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: group)
            submenu.autoenablesItems = false
            for model in grouped[group] ?? [] {
                submenu.addItem(modelItem(model, kind: kind))
            }
            item.submenu = submenu
            menu.addItem(item)
        }
    }

    private func modelItem(
        _ model: DiscoveredModel, kind: PetAssistant.AgentChoice.Kind
    ) -> NSMenuItem {
        let choice = PetAssistant.AgentChoice(
            model, kind: kind, symbolName: kind.symbolName)
        let item = NSMenuItem(
            title: model.isDefault ? "\(model.name)  (default)" : model.name,
            action: #selector(modelChoiceSelected(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = choice
        item.toolTip = model.description
        item.state = choice.displayName == selectedChoice.displayName ? .on : .off
        return item
    }

    /// Mirror an existing hidden-picker item (used for the Auto row, whose
    /// choice object is owned by the picker).
    private func selectableItem(for pickerItem: NSMenuItem) -> NSMenuItem {
        let item = NSMenuItem(
            title: pickerItem.title, action: #selector(modelChoiceSelected(_:)),
            keyEquivalent: "")
        item.target = self
        item.representedObject = pickerItem.representedObject
        item.image = pickerItem.image
        item.state = pickerItem === modelPicker.selectedItem ? .on : .off
        return item
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    /// The models this provider was seeded with at init, recovered from the
    /// picker so a not-yet-queried submenu still lists something.
    private func seededModels(for kind: PetAssistant.AgentChoice.Kind) -> [DiscoveredModel] {
        choices.filter { $0.kind == kind }.map { choice in
            DiscoveredModel(
                id: choice.modelID ?? "",
                name: choice.displayName.replacingOccurrences(
                    of: "\(kind.providerLabel) · ", with: ""),
                description: nil, isDefault: false,
                efforts: choice.supportedEfforts, defaultEffort: choice.defaultEffort,
                group: nil)
        }
    }

    @objc private func modelChoiceSelected(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? PetAssistant.AgentChoice else { return }
        selectChoice(choice)
    }

    @objc private func retryDiscovery(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String,
              let kind = PetAssistant.AgentChoice.Kind(configuredProvider: key) else { return }
        discovered[kind] = nil
        Task { await ModelDiscovery.shared.refresh(kind) }
        resolveProvider(kind, force: true)
    }

    /// Make a discovered model the live selection: register it in the hidden
    /// picker (the selection store), select it, and let the effort chip follow.
    private func selectChoice(_ choice: PetAssistant.AgentChoice) {
        if !choices.contains(where: {
            $0.kind == choice.kind && $0.modelID == choice.modelID
                && $0.displayName == choice.displayName
        }) {
            choices.append(choice)
            populateModelPicker(selecting: selectedChoice.displayName)
        }
        if let modelID = choice.modelID,
           let item = modelPicker.menu?.items.first(where: {
               ($0.representedObject as? PetAssistant.AgentChoice)?.modelID == modelID
           }) {
            modelPicker.select(item)
        } else {
            modelPicker.selectItem(withTitle: choice.displayName)
        }
        refreshModelChip()
        syncShadcnComposerState()
    }

    /// Replace provider placeholders/stale seeded rows with the live catalog.
    /// The hidden AppKit picker is the selection store for both UI surfaces, so
    /// updating only the legacy submenu would leave the visible ShadKit picker
    /// stuck on “Hermes”/“configured default”.
    private func mergeDiscoveredModels(
        _ models: [DiscoveredModel], for kind: PetAssistant.AgentChoice.Kind
    ) {
        var seenIDs = Set<String>()
        let liveChoices = models.compactMap { model -> PetAssistant.AgentChoice? in
            guard !model.id.isEmpty, seenIDs.insert(model.id).inserted else { return nil }
            return PetAssistant.AgentChoice(model, kind: kind, symbolName: kind.symbolName)
        }
        guard !liveChoices.isEmpty else { return }

        let previous = selectedChoice
        let liveIDs = Set(liveChoices.compactMap(\.modelID))
        // Keep user-recorded custom ids that are not in the provider's current
        // catalog, but discard the provider placeholder and stale seed rows.
        let customChoices = choices.filter { choice in
            guard choice.kind == kind, let modelID = choice.modelID else { return false }
            return !liveIDs.contains(modelID)
        }
        let providerChoices = liveChoices + customChoices

        var rebuilt: [PetAssistant.AgentChoice] = []
        var inserted = false
        for choice in choices {
            guard choice.kind == kind else {
                rebuilt.append(choice)
                continue
            }
            if !inserted {
                rebuilt.append(contentsOf: providerChoices)
                inserted = true
            }
        }
        if !inserted { rebuilt.append(contentsOf: providerChoices) }
        choices = rebuilt

        let preferredModelID: String?
        if previous.kind == kind, previous.modelID == nil {
            preferredModelID = liveChoices.first(where: {
                discoveredModelIsDefault($0, in: models)
            })?.modelID ?? liveChoices.first?.modelID
        } else {
            preferredModelID = previous.modelID
        }
        populateModelPicker(selecting: previous.displayName, modelID: preferredModelID)
        refreshModelChip()
    }

    private func discoveredModelIsDefault(
        _ choice: PetAssistant.AgentChoice, in models: [DiscoveredModel]
    ) -> Bool {
        models.first { $0.id == choice.modelID }?.isDefault == true
    }

    private func applyProviderModels(
        _ state: ProviderModels, for kind: PetAssistant.AgentChoice.Kind
    ) {
        discovered[kind] = state
        if case .loaded(let models) = state {
            mergeDiscoveredModels(models, for: kind)
        }
        refreshProviderSubmenu(kind)
        syncShadcnComposerState()
    }

    /// Pushes agent/model/effort into the ShadKit panel so the composer
    /// pickers show what submit will actually use — with brand logos on
    /// agent/model rows like AI Elements' model selector.
    private func syncShadcnComposerState(into host: ShadcnAssistantHost? = nil) {
        let target = host ?? shadcnPanel
        guard let target else { return }

        // Agent = Auto + each installed provider kind (Claude, Codex…).
        var agentOptions: [ShadcnSelectOption<String>] = [
            Self.selectOption(
                value: "Auto", label: "Auto", kind: .auto),
        ]
        for kind in orderedProviderKinds() {
            agentOptions.append(Self.selectOption(
                value: kind.providerLabel,
                label: kind.providerLabel,
                kind: kind))
        }
        let agentLabel: String = selectedChoice.kind == .auto
            ? "Auto"
            : selectedChoice.kind.providerLabel
        target.setAgents(agentOptions, selected: agentLabel)

        // Model = concrete choices. Always populate when anything is known so
        // the chip (and its brand icon) is present — not just after picking
        // a non-Auto agent.
        let modelChoices: [PetAssistant.AgentChoice]
        if selectedChoice.kind == .auto {
            modelChoices = choices.filter { $0.kind != .auto }
        } else {
            let matching = choices.filter { $0.kind == selectedChoice.kind }
            modelChoices = matching.isEmpty
                ? [PetAssistant.AgentChoice(
                    kind: selectedChoice.kind, modelID: nil,
                    displayName: agentLabel,
                    symbolName: selectedChoice.kind.symbolName)]
                : matching
        }
        let modelOptions = modelChoices.map { choice -> ShadcnSelectOption<String> in
            // Provider identity already lives in the left chip. Model rows stay
            // short and text-only; their value remains the full unambiguous
            // display title used by selectChoice/backend routing.
            ShadcnSelectOption(
                value: choice.displayName,
                label: Self.shortModelLabel(for: choice))
        }
        target.setModels(
            modelOptions,
            selected: selectedChoice.kind == .auto && selectedChoice.displayName == "Auto"
                ? nil
                : selectedChoice.displayName)

        let titles = effortPicker.itemTitles.isEmpty
            ? Self.fallbackEfforts
            : effortPicker.itemTitles
        // ShadKit renders these semantic effort labels as one variable-fill
        // cellular-bars glyph, from no bars through all bars.
        target.setEfforts(
            titles.map { ShadcnSelectOption(value: $0, label: $0) },
            selected: selectedEffort)

        let fastAvailable = selectedChoice.supportsFastMode
        let wasFastEnabled = target.runState.fastModeEnabled
        target.setFastMode(
            available: fastAvailable,
            enabled: fastAvailable && wasFastEnabled)
        if !fastAvailable, wasFastEnabled, host == nil {
            onFastModeChange?(false)
        }
    }

    /// Provider is shown by the left chip, so `Claude · Claude Sonnet 5`
    /// becomes `Sonnet 5` and `Codex · GPT-5.6-Sol` becomes `GPT-5.6-Sol`.
    static func shortModelLabel(for choice: PetAssistant.AgentChoice) -> String {
        let provider = choice.kind.providerLabel
        var label = choice.displayName
        let qualifiedPrefix = "\(provider) · "
        if label.hasPrefix(qualifiedPrefix) {
            label.removeFirst(qualifiedPrefix.count)
        }
        let redundantPrefix = provider + " "
        if label.lowercased().hasPrefix(redundantPrefix.lowercased()) {
            label.removeFirst(redundantPrefix.count)
        }
        return label.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Build a select option with the models.dev brand logo when we have one.
    private static func selectOption(
        value: String,
        label: String,
        kind: PetAssistant.AgentChoice.Kind
    ) -> ShadcnSelectOption<String> {
        let probe = PetAssistant.AgentChoice(
            kind: kind, modelID: nil,
            displayName: label, symbolName: kind.symbolName)
        let image: Image? = {
            guard let ns = PetAssistantPanelView.providerImage(for: probe) else { return nil }
            return Image(nsImage: ns)
        }()
        return ShadcnSelectOption(
            value: value,
            label: label,
            systemImage: kind.symbolName,
            image: image)
    }

    /// Agent chip selected a provider label (or Auto). Pick a concrete model
    /// under that kind so selectChoice / submit stay coherent.
    private func applyShadcnAgentSelection(_ name: String) {
        if name == "Auto" {
            selectChoice(.auto)
            syncShadcnComposerState()
            return
        }
        let knownKinds: [PetAssistant.AgentChoice.Kind] = [
            .claude, .codex, .opencode, .hermes, .amp,
        ]
        guard let kind = orderedProviderKinds().first(where: { $0.providerLabel == name })
            ?? knownKinds.first(where: { $0.providerLabel == name })
        else { return }
        // Prefer an already-known model of this kind; otherwise a kind-level row.
        if let existing = choices.first(where: { $0.kind == kind }) {
            selectChoice(existing)
        } else {
            selectChoice(PetAssistant.AgentChoice(
                kind: kind, modelID: nil,
                displayName: kind.providerLabel, symbolName: kind.symbolName))
        }
        resolveProvider(kind)
        syncShadcnComposerState()
    }

    /// (Re)build the hidden model popup's items from `choices`. This popup is
    /// pure selection state — the "Custom…" rows live only in the visible
    /// chip menu (`makeModelMenu`) so the state titles stay exactly `choices`.
    private func populateModelPicker(selecting title: String? = nil, modelID: String? = nil) {
        modelPicker.menu?.removeAllItems()
        for choice in choices {
            let item = NSMenuItem(title: choice.displayName, action: nil, keyEquivalent: "")
            item.representedObject = choice
            item.image = PetAssistantPanelView.providerImage(for: choice)
            modelPicker.menu?.addItem(item)
        }
        if let modelID,
           let item = modelPicker.menu?.items.first(where: {
               ($0.representedObject as? PetAssistant.AgentChoice)?.modelID == modelID
           }) {
            modelPicker.select(item)
        } else if let title, modelPicker.menu?.items.contains(where: { $0.title == title }) == true {
            modelPicker.selectItem(withTitle: title)
        }
    }

    /// Ask a provider for its models, then re-render just its submenu. Runs at
    /// most once per provider unless `force`d by the Retry row.
    private func resolveProvider(
        _ kind: PetAssistant.AgentChoice.Kind, force: Bool = false
    ) {
        guard force || discovered[kind] == nil else { return }
        applyProviderModels(.loading, for: kind)
        Task { @MainActor [weak self] in
            let models = await ModelDiscovery.shared.models(for: kind)
            guard let self else { return }
            self.applyProviderModels(models, for: kind)
        }
    }

    /// Repaint one provider's submenu in place, so an answer arriving while
    /// the menu is open fills that submenu without rebuilding the whole chip.
    private func refreshProviderSubmenu(_ kind: PetAssistant.AgentChoice.Kind) {
        guard let submenu = modelButton.menu?.items
            .compactMap(\.submenu)
            .first(where: { $0.identifier?.rawValue == kind.configuredProviderKey })
        else { return }
        populate(submenu, for: kind)
    }

    private func refreshModelChip() {
        let choice = selectedChoice
        modelButton.image = PetAssistantPanelView.providerImage(for: choice)
        modelButton.title = " \(choice.displayName) ▾ "
        modelButton.toolTip = "Model: \(choice.displayName)"
        modelButton.menu = makeModelMenu()
        // Every path that changes the model lands here — menu click, agent
        // `selectModel(named:)`, or init — so the effort chip follows from one
        // place rather than each caller remembering to update it.
        applyEfforts(of: choice)
    }

    /// Reasoning efforts to offer when the provider has no opinion. Codex and
    /// opencode report their own; claude, hermes and amp don't.
    private static let fallbackEfforts = ["Auto", "None", "Low", "Medium", "High"]

    /// Repopulate the effort chip from the newly selected model, so the user
    /// can't pick an effort the model rejects. Keeps the current value when it
    /// survives the switch, otherwise falls back to the model's own default.
    private func applyEfforts(of choice: PetAssistant.AgentChoice) {
        let titles = choice.supportedEfforts.isEmpty
            ? Self.fallbackEfforts
            : ["Auto"] + choice.supportedEfforts.map { $0.capitalized }
        let previous = selectedEffort
        effortPicker.menu?.removeAllItems()
        for title in titles {
            effortPicker.menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
        }
        let preferred = choice.defaultEffort?.capitalized
        if titles.contains(previous) {
            effortPicker.selectItem(withTitle: previous)
        } else if let preferred, titles.contains(preferred) {
            effortPicker.selectItem(withTitle: preferred)
        } else {
            effortPicker.selectItem(at: 0)
        }
        refreshEffortChip()
    }

    private func makeEffortMenu() -> NSMenu {
        let menu = NSMenu(title: "Effort")
        for level in effortPicker.itemTitles {
            let item = NSMenuItem(
                title: level, action: #selector(effortSelected(_:)), keyEquivalent: "")
            item.target = self
            item.state = level == selectedEffort ? .on : .off
            menu.addItem(item)
        }
        menu.applyInterfaceFontRecursively(config.interfaceFontFace)
        return menu
    }

    @objc private func effortSelected(_ sender: NSMenuItem) {
        effortPicker.selectItem(withTitle: sender.title)
        refreshEffortChip()
    }

    private func refreshEffortChip() {
        effortButton.title = " Effort · \(selectedEffort) ▾ "
        effortButton.toolTip = "Reasoning effort: \(selectedEffort)"
        effortButton.menu = makeEffortMenu()
        syncShadcnComposerState()
    }

    @objc private func attachmentTapped(_ sender: Any?) {
        guard let window else { return }
        let picker = NSOpenPanel()
        picker.canChooseFiles = true
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = true
        picker.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK else { return }
            let paths = picker.urls.map(\.path).joined(separator: " ")
            guard !paths.isEmpty else { return }
            self?.input.insertText(paths, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
    }

    var newChatTitleForTesting: String { newChatButton.title }
    var emptyStateForTesting: String { emptyStateLabel.stringValue }
    var modelValueForTesting: String { modelPicker.titleOfSelectedItem ?? "" }
    func selectModelForTesting(_ index: Int) {
        modelPicker.selectItem(at: index)
        refreshModelChip()
    }
    var selectedChoiceForTesting: PetAssistant.AgentChoice { selectedChoice }
    var modelItemTitlesForTesting: [String] { modelPicker.itemTitles }
    var shadcnModelOptionLabelsForTesting: [String] {
        shadcnPanel?.model.models.map { $0.label } ?? []
    }
    var shadcnModelOptionValuesForTesting: [String] {
        shadcnPanel?.model.models.map { $0.value } ?? []
    }
    var shadcnRosterEntriesForTesting: [(name: String, detail: String)] {
        shadcnPanel?.model.roster.map { (name: $0.name, detail: $0.detail) } ?? []
    }
    var threadTitlesForTesting: [String] {
        shadcnPanel?.model.threads.map(\.label) ?? []
    }
    var activeThreadIdForTesting: String? {
        shadcnPanel?.model.activeThreadId
    }
    var effortTitlesForTesting: [String] { effortPicker.itemTitles }
    var effortValueForTesting: String { effortPicker.titleOfSelectedItem ?? "" }
    var terminalModeAvailableForTesting: Bool {
        modeControl.isEnabled(forSegment: 1)
    }
    var terminalModeEnabledForTesting: Bool {
        modeControl.selectedSegment == 1
    }
    func selectTerminalModeForTesting(_ enabled: Bool) {
        modeControl.selectedSegment = enabled ? 1 : 0
        modeChanged(modeControl)
    }
    var shadcnTerminalModeAvailableForTesting: Bool? {
        shadcnPanel?.model.terminalAvailable
    }
    var shadcnTerminalModeEnabledForTesting: Bool? {
        shadcnPanel?.model.terminalAccessEnabled
    }
    var shadcnFastModeAvailableForTesting: Bool? {
        shadcnPanel?.runState.fastModeAvailable
    }
    var shadcnFastModeEnabledForTesting: Bool? {
        shadcnPanel?.runState.fastModeEnabled
    }
    func selectShadcnFastModeForTesting(_ enabled: Bool) {
        shadcnPanel?.runState.selectFastMode(enabled)
    }
    func selectShadcnTerminalModeForTesting(_ enabled: Bool) {
        shadcnPanel?.model.selectTerminalAccess(enabled)
    }
    var shadcnMessageFontSizeForTesting: CGFloat? {
        shadcnPanel?.model.messageFontSize
    }
    func selectShadcnMessageFontSizeForTesting(_ size: CGFloat) {
        shadcnPanel?.model.messageFontSize = size
    }
    /// The visible composer controls are the flat labeled chips, not the old
    /// stock popup + brain glyph.
    var modelChipTitleForTesting: String { modelButton.title }
    var modelChipShowsProviderLogoForTesting: Bool { modelButton.image != nil }
    var effortChipTitleForTesting: String { effortButton.title }
    var effortUsesPrimaryActionMenuForTesting: Bool {
        effortButton.menu?.items.count == 5
    }
    var stockModelPopupIsHiddenForTesting: Bool { modelPicker.isHidden }
    var modelChipHeightForTesting: CGFloat { modelButton.frame.height }
    /// The sidebar chat surface is transparent (sits on the black host); the
    /// popover keeps its glass. nil layer color reads as clear.
    var surfaceIsClearForTesting: Bool {
        let color = layer?.backgroundColor
        return color == nil || color?.alpha == 0
    }
    /// Count of user-bubble message views currently in the transcript.
    var userBubbleCountForTesting: Int {
        transcriptStack.arrangedSubviews.filter { row in
            row.subviews.contains { $0.layer?.cornerRadius == 13 }
        }.count
    }
    var isShowingTypingIndicatorForTesting: Bool {
        shadcnPanel?.model.isThinking ?? (typingIndicator != nil)
    }
    var streamingTextForTesting: String? {
        shadcnPanel?.model.streamingText
    }
    var toolCardCountForTesting: Int {
        shadcnPanel?.model.tools.count ?? 0
    }
    var approvalRequestCountForTesting: Int {
        shadcnPanel?.runState.approvalRequests.count ?? 0
    }
    var legacyLayoutConstraintsAreInactiveForTesting: Bool {
        shadcnPanel != nil && legacyLayoutConstraints.allSatisfy { !$0.isActive }
    }
    var inputFrameForTesting: NSRect { input.frame }
    var inputIsFirstResponderForTesting: Bool { input.window?.firstResponder === input }
    var attachmentSymbolForTesting: String { "paperclip" }
    var sendSymbolForTesting: String { "arrow.up" }
    var sendButtonIsCircularForTesting: Bool { sendWrap.layer?.cornerRadius == 15 }
    /// The send affordance's actual laid-out frame — used to confirm it is a
    /// true circle (square bounds + cornerRadius == half the side).
    var sendButtonFrameForTesting: NSRect { sendWrap.frame }
    var sendButtonIsTrueCircleForTesting: Bool {
        let frame = sendWrap.frame
        return abs(frame.width - frame.height) < 0.5
            && sendWrap.layer?.cornerRadius == frame.width / 2
            && sendWrap.layer?.masksToBounds == true
    }
    /// No standalone title/label chrome remains in the header/composer.
    var hasTitleChromeForTesting: Bool {
        subviews.contains { ($0 as? NSTextField)?.stringValue == "Assistant" }
    }
    var hasModelLabelForTesting: Bool {
        subviews.contains { ($0 as? NSTextField)?.stringValue == "MODEL" }
    }
    /// The chip's leading edge, to confirm it sits in the old MODEL slot.
    var modelPickerLeadingForTesting: CGFloat { modelButton.frame.minX }
    var composerControlsAreBelowInputForTesting: Bool {
        modelButton.frame.maxY <= inputContainer.frame.minY + 0.5
            && effortButton.frame.maxY <= inputContainer.frame.minY + 0.5
    }
    var queueIsAboveInputForTesting: Bool {
        queueScroll.isHidden || queueScroll.frame.minY >= inputContainer.frame.maxY - 0.5
    }
    var queuedMessagesForTesting: [String] {
        shadcnPanel.map { $0.model.queued.map(\.text) } ?? queuedMessages
    }
    /// Queue rows with their agent and run state, for tests that assert the
    /// running/queued split rather than raw prompt text.
    var queuedPromptsForTesting: [AssistantQueuedPrompt] {
        lastQueuedPrompts
    }
    var queuedPromptGroupsForTesting: [TitermQueuedPromptGroup] {
        shadcnPanel?.runState.queuedPromptGroups ?? []
    }
    var assistantRowsUseFullWidthForTesting: Bool {
        transcriptStack.arrangedSubviews.compactMap { $0 as? ChatMessageView }
            .filter { $0.subviews.allSatisfy { $0.layer?.cornerRadius != 13 } }
            .allSatisfy { abs($0.frame.width - transcriptStack.bounds.width) < 0.5 }
    }
    var assistantMetadataGapForTesting: CGFloat? {
        transcriptStack.arrangedSubviews.compactMap { $0 as? ChatMessageView }
            .compactMap(\.metadataGapForTesting).first
    }
    /// Each non-Auto picker row carries a provider logo image.
    var pickerRowsHaveImagesForTesting: Bool {
        guard let items = modelPicker.menu?.items, items.count > 1 else { return false }
        return items.dropFirst().allSatisfy { $0.image != nil }
    }
    var presentationForTesting: Presentation { presentation }
    var embeddedNewChatActionCountForTesting: Int {
        if let shadcnPanel { return shadcnPanel.newChatActionCountForTesting }
        return newChatButton.isHidden ? 0 : 1
    }
    var legacyNewChatAccessibilityLabelForTesting: String {
        newChatButton.accessibilityLabel() ?? ""
    }
    var legacyNewChatFrameForTesting: NSRect { newChatButton.frame }
    var legacyNewChatIsHitTargetForTesting: Bool {
        guard !newChatButton.isHidden else { return false }
        let center = convert(
            NSPoint(x: newChatButton.bounds.midX, y: newChatButton.bounds.midY),
            from: newChatButton)
        return hitTest(center) === newChatButton
    }
    var showsCloseButtonForTesting: Bool { !closeButton.isHidden }
    var usesGlassSurfaceForTesting: Bool { presentation == .popover }
    var transcriptForTesting: String {
        lastMessages.map { "\($0.role.uppercased())\n\($0.text)" }.joined(separator: "\n\n")
    }
    var shadcnStreamingAuthorForTesting: String? {
        shadcnPanel?.model.streamingAuthor
    }
    var shadcnLiveStatusTextForTesting: String? {
        guard let shadcnPanel else { return nil }
        return TitermLiveRunStatus.text(
            model: shadcnPanel.model, runState: shadcnPanel.runState)
    }
    var shadcnLastMessageAuthorForTesting: String? {
        shadcnPanel?.model.messages.last?.author
    }
    var shadcnLastMessageIsSystemForTesting: Bool {
        shadcnPanel?.model.messages.last?.role == .system
    }
    var shadcnRunPhaseForTesting: AssistantRunPhase? {
        guard let shadcnPanel else { return nil }
        return AssistantRunStatusSnapshot(
            model: shadcnPanel.model,
            runState: shadcnPanel.runState).phase
    }
    var shadcnUsageLabelForTesting: String? {
        guard let shadcnPanel else { return nil }
        return AssistantRunStatusSnapshot(
            model: shadcnPanel.model,
            runState: shadcnPanel.runState).usageLabel
    }
    var shadcnUsageCostLabelForTesting: String? {
        guard let shadcnPanel else { return nil }
        return AssistantRunStatusSnapshot(
            model: shadcnPanel.model,
            runState: shadcnPanel.runState).costLabel
    }
    var shadcnReasoningSummaryForTesting: String? {
        shadcnPanel?.runState.reasoningSummary
    }
    var shadcnTodosForTesting: [ChatTodo] {
        shadcnPanel?.runState.todos ?? []
    }
    func addShadcnTodoForTesting(_ text: String) {
        shadcnPanel?.runState.addTodo(text)
    }
    var showsEmptyStateForTesting: Bool { !emptyStateLabel.isHidden }
    var showsFilesButtonForTesting: Bool {
        shadcnPanel?.model.hasFiles ?? !showFilesButton.isHidden
    }
    func submitForTesting(_ request: String) {
        input.string = request
        submit()
    }
    func stopForTesting() { shadcnPanel?.model.onStop?() }
    func newChatForTesting() { onNewChat?() }
    func pressLegacyNewChatButtonForTesting() {
        newChatButton.performClick(nil)
    }
    func showFilesForTesting() { onShowFiles?() }

    // MARK: - Test seams for the model menu

    /// The whole visible chip menu, for tree-wide assertions.
    var modelMenuForTesting: NSMenu { modelButton.menu ?? NSMenu() }

    /// Titles of the visible chip menu's top level (Auto + provider rows).
    var modelMenuTopLevelForTesting: [String] {
        (modelButton.menu?.items ?? [])
            .filter { !$0.isSeparatorItem }
            .map(\.title)
    }

    /// Titles inside one provider's submenu, as currently rendered.
    func modelSubmenuTitlesForTesting(
        _ kind: PetAssistant.AgentChoice.Kind
    ) -> [String] {
        submenuForTesting(kind)?.items.map(\.title) ?? []
    }

    func modelSubmenuEnabledTitlesForTesting(
        _ kind: PetAssistant.AgentChoice.Kind
    ) -> [String] {
        (submenuForTesting(kind)?.items ?? []).filter(\.isEnabled).map(\.title)
    }

    /// Force a provider into a discovery state without touching a real CLI.
    func setDiscoveredForTesting(
        _ state: ProviderModels, for kind: PetAssistant.AgentChoice.Kind
    ) {
        applyProviderModels(state, for: kind)
    }

    private func submenuForTesting(_ kind: PetAssistant.AgentChoice.Kind) -> NSMenu? {
        modelButton.menu?.items
            .compactMap(\.submenu)
            .first { $0.identifier?.rawValue == kind.configuredProviderKey }
    }
}

extension PetAssistantPanelView: NSMenuDelegate {
    /// A provider submenu is opening — that is the moment to go ask its CLI.
    /// Doing it here rather than when the chip drops keeps the cost to the one
    /// provider the user actually reached for.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let key = menu.identifier?.rawValue,
              let kind = PetAssistant.AgentChoice.Kind(configuredProvider: key)
        else { return }
        resolveProvider(kind)
    }
}

/// The pet assistant. Clicking the pet opens the same full Assistant UI used
/// by the sidebar CHAT page in an independently owned popover view. Both
/// presentations share conversation and request state.
final class PetAssistant: NSObject, NSPopoverDelegate {
    typealias AskCompletion = (String, [String], String?) -> Void
    private typealias BackendAskCompletion = (
        AIOutcome, [String], String?
    ) -> Void
    typealias RequestRunner = (
        _ request: String, _ model: String, _ effort: String,
        _ completion: @escaping AskCompletion
    ) -> Void
    typealias BackendRunner = (
        _ backend: Backend,
        _ system: String,
        _ user: String,
        _ cwd: String,
        _ conversationID: String?,
        _ onPartial: ((String) -> Void)?,
        _ timeout: TimeInterval?,
        _ done: @escaping (AIOutcome) -> Void
    ) -> Void
    typealias BackendWorkScheduler = (_ work: @escaping () -> Void) -> Void
    typealias ConversationRegistrar = (
        _ backend: Backend,
        _ system: String,
        _ cwd: String,
        _ conversationID: String
    ) -> Void

    private struct PendingRequest {
        let id: UUID
        let groupID: UUID
        var text: String
        let model: String
        let effort: String
        let fastModeEnabled: Bool
        let threadId: UUID
        let generation: Int
        let agent: ConfiguredChatAgent?
        let isFirstInGroup: Bool
        let isLastInGroup: Bool
        let isPeerFollowUp: Bool
        /// Display name of the peer whose @mention queued this follow-up.
        /// `nil` outside the peer-follow-up path.
        let respondingToAuthor: String?

        /// Concurrency lane. Requests in different lanes may run at the same
        /// time; a lane never runs two requests at once.
        var laneKey: String {
            agent.map { "agent:\($0.id)" } ?? "thread:\(threadId.uuidString)"
        }
    }

    /// A request that has been handed to a backend and has not completed.
    private struct ActiveRun {
        let request: PendingRequest
        /// Provider/model identity resolved when the run started, so Auto
        /// provenance stays stable if Settings change before completion.
        let author: String?
        /// Generation-qualified keyed transport id for this run's backend call.
        var conversationID: String
        /// The keyed provider lifecycle feeding this run's usage telemetry.
        var telemetrySubscription: AssistantRunEventBus.Subscription?
        /// Latest provider usage for this lane, used to annotate its finished
        /// response even when another ensemble lane is still running.
        var lastUsage: AssistantRunEvent.Usage? = nil
    }

    private struct EnsembleTurnState {
        let threadId: UUID
        var targetAgentIDs: [String] = []
        var readAgentIDs: Set<String> = []
        var followUpAgentIDs: Set<String> = []
    }

    // A model-visible user item is finally capped at 10KB. Keep the current
    // request below that ceiling so the final suffix-preserving assembly can
    // retain it in full while discarding older history/context first.
    private static let maxComposerBytes = 6_000
    // The embedded canonical Infinitty tool guide is intentionally model-visible.
    // Reserve enough room for that complete system contract plus a substantial
    // current request on bridges that combine system and user into one item.
    private static let maxBackendUserBytes = 20_000
    private static let maxTerminalContextBytes = 6_000
    private static let maxRecoveryContextBytes = 8_000
    private static let maxStatelessHistoryBytes = 6_000
    private static let maxSearchResultsBytes = 6_000
    private static let maxLastCommandBytes = 1_000

    private weak var session: TerminalSession?
    /// User authorization, never inferred from a terminal attachment.
    private var requestedTerminalAccessEnabled = false
    private var config: AppConfig
    /// Production Chats start with one implicit Auto agent. Injected test
    /// choices keep the historical empty roster unless the test adds one.
    private let seedsDefaultAgent: Bool
    private let requestRunner: RequestRunner?
    /// Lower transport seam used by focused tests while retaining the real
    /// request/context/finish pipeline. Production calls `askAI` directly.
    private let backendRunner: BackendRunner?
    /// Optional observation seam at the final provider dispatch boundary.
    /// Production leaves this nil; focused tests use it to prove the native
    /// effort value survived the composer and request lifecycle unchanged.
    private let backendInvocationObserver: ((Backend, String) -> Void)?
    /// Focused test seam proving Fast state reaches the provider boundary.
    private let fastModeInvocationObserver: ((Backend, Bool) -> Void)?
    /// Schedules the transport-boundary work. Production uses the global
    /// user-initiated queue; tests can hold this boundary deterministically.
    private let backendWorkScheduler: BackendWorkScheduler?
    /// Test-only observation point after the first queued-work identity check.
    /// Production leaves this nil; a second check immediately afterward
    /// closes cancellation that lands while backend input is assembled.
    private let backendStartBoundaryObserver: (() -> Void)?
    /// Registers keyed bridge state synchronously before async work is queued,
    /// so invalidation can always find and release it.
    private let conversationRegistrar: ConversationRegistrar?
    /// Observability seam for signature-transition tests. Production releases
    /// the keyed bridge conversation directly.
    private let conversationReleaser: ((String) -> Void)?
    private var popover: NSPopover?
    private weak var popoverPanel: PetAssistantPanelView?
    /// Multi-chat store. Active thread drives the visible transcript.
    private var threads: [ChatThread] = [ChatThread()]
    private var activeThreadId: UUID
    private var pendingRequests: [PendingRequest] = []
    /// Per-user-turn peer coordination budget. Every agent may receive at most
    /// one mention-triggered follow-up, preventing recursive debate loops.
    private var ensembleTurnStates: [UUID: EnsembleTurnState] = [:]
    /// Every in-flight run, keyed by request id. Concurrency is per lane:
    /// addressing an idle agent starts immediately instead of queueing behind
    /// a busy peer. A lane still runs its own requests one at a time.
    private var activeRuns: [UUID: ActiveRun] = [:]
    /// Run start order. The newest run on the visible thread owns the single
    /// live streaming tail, so concurrent runs cannot interleave into it.
    private var runStartOrder: [UUID] = []
    /// The run currently painting the live streaming tail.
    private var tailOwnerRunID: UUID?
    /// Every keyed conversation synchronously registered by this assistant.
    /// Invalidation can therefore release all live epochs, not just the one
    /// currently streaming.
    private var registeredConversationIDs = Set<String>()
    private var conversationToolSubscriptions:
        [String: AssistantToolEventBus.Subscription] = [:]
    private static let chatToolAnalysisQueue = DispatchQueue(
        label: "com.jasonkneen.infinitty.chat-tool-analysis", qos: .utility)
    private struct ObservedChatTool {
        let name: String
        let input: String?
        let startedAt: TimeInterval
    }
    private final class WeakAssistantBox: @unchecked Sendable {
        weak var value: PetAssistant?
        init(_ value: PetAssistant) { self.value = value }
    }
    private var observedChatTools: [String: ObservedChatTool] = [:]
    private var completedChatToolKeys: [String] = []
    private var completedChatToolKeySet = Set<String>()
    /// Recovery belongs to the thread it was imported into. A new thread must
    /// never inherit a previous session's transcript.
    private var recoveryContexts: [UUID: String] = [:]
    /// Voice turns are copied into the workroom transcript once. The realtime
    /// session can resend its full transcript whenever another agent is seated.
    private var importedVoiceTurnIDs: [UUID: Set<String>] = [:]
    private var invalidated = false
    private weak var sidebarPanel: PetAssistantPanelView?
    /// Extra embedded sidebar surfaces when more than one Chat pane hosts this
    /// assistant (multi-pane). Weak so closed panes drop out.
    private var extraSidebarPanels: [WeakPetAssistantPanel] = []
    /// Explicit checkout/worktree chosen for this Chat.
    private var explicitWorkspaceDirectory: String?
    /// Last known project root retained after a terminal detaches.
    private var lastWorkspaceDirectory: String?
    /// Dynamic Channel state is resolved at the beginning of every turn. It is
    /// intentionally not cached in the provider's constant system prompt:
    /// membership, peer names, and room messages can change while a stateful
    /// provider process remains warm.
    private var collaborationContextProvider: (() -> CollaborationChatContext?)?
    /// Both sides of an accepted Chat turn are appended to the durable Channel
    /// transcript. AppDelegate supplies the room adapter; PetAssistant remains
    /// unaware of AppKit panes and persistence.
    private var collaborationMessagePublisher: ((CollaborationChatEmission) -> Void)?
    /// Publishes the provider/model selected for this turn before Channel
    /// context is resolved, so peers see the live agent provenance.
    private var collaborationIdentityPublisher: ((String?, String?) -> Void)?
    private let conversationQualityLog: ConversationQualityLog?
    private let chatHistoryStore: ChatHistoryStore?
    private var chatHistorySaveWork: DispatchWorkItem?
    private let titleNamer: ChatTitleNaming?

    private var sidebarMessages: [AssistantChatMessage] {
        get { activeThread?.messages ?? [] }
        set {
            guard let idx = threads.firstIndex(where: { $0.id == activeThreadId }) else { return }
            threads[idx].messages = newValue
            threads[idx].updatedAt = Date()
        }
    }

    private var activeThread: ChatThread? {
        threads.first(where: { $0.id == activeThreadId })
    }

    private var lastFiles: [String] {
        get { activeThread?.lastFiles ?? [] }
        set {
            guard let idx = threadIndex(activeThreadId) else { return }
            threads[idx].lastFiles = newValue
        }
    }

    private var lastQuery: String? {
        get { activeThread?.lastQuery }
        set {
            guard let idx = threadIndex(activeThreadId) else { return }
            threads[idx].lastQuery = newValue
        }
    }

    private var conversationGeneration: Int {
        activeThread?.generation ?? 0
    }
    /// Interactive provider choices available in the composer's MODEL picker,
    /// gated by which CLIs/models this Mac actually has. Apple Foundation
    /// Models remain a background capability and are intentionally excluded.
    /// Mutable so user-typed custom models can be appended at runtime.
    var availableChoices: [AgentChoice]

    /// Hand-off: file results the user wants to see in the code-view sidebar.
    var onShowInSidePanel: ((_ paths: [String], _ query: String?) -> Void)?
    /// Routes local chat links to the owning AppKit file/diff surface.
    var onOpenLink: ((URL) -> Bool)?
    /// Compact pet-bubble notification when a background answer is ready.
    var onPetMessage: ((String) -> Void)?

    init(
        config: AppConfig,
        availableChoices: [AgentChoice]? = nil,
        requestRunner: RequestRunner? = nil,
        backendRunner: BackendRunner? = nil,
        backendInvocationObserver: ((Backend, String) -> Void)? = nil,
        fastModeInvocationObserver: ((Backend, Bool) -> Void)? = nil,
        backendWorkScheduler: BackendWorkScheduler? = nil,
        backendStartBoundaryObserver: (() -> Void)? = nil,
        conversationRegistrar: ConversationRegistrar? = nil,
        conversationReleaser: ((String) -> Void)? = nil,
        conversationQualityLog: ConversationQualityLog? = nil,
        chatHistoryStore: ChatHistoryStore? = nil,
        titleNamer: ChatTitleNaming? = nil
    ) {
        self.config = config
        let injected = availableChoices != nil
        self.conversationQualityLog = conversationQualityLog
        let runningTests = Self.isRunningTests
        self.chatHistoryStore = chatHistoryStore
            ?? (injected || runningTests ? nil : ChatHistoryStore())
        self.titleNamer = titleNamer
            ?? (injected || runningTests ? nil : ChatTitleNamer(
                config: config,
                appleNamer: Self.appleTitleNamer))
        self.seedsDefaultAgent = !injected
        self.requestRunner = requestRunner
        self.backendRunner = backendRunner
        self.backendInvocationObserver = backendInvocationObserver
        self.fastModeInvocationObserver = fastModeInvocationObserver
        self.backendWorkScheduler = backendWorkScheduler
        self.backendStartBoundaryObserver = backendStartBoundaryObserver
        self.conversationRegistrar = conversationRegistrar
        self.conversationReleaser = conversationReleaser
        var resolved = PetAssistant.interactiveChoices(
            availableChoices ?? PetAssistant.resolveChoices(config: config))
        // Re-add the user's recently typed custom models (cross-launch),
        // but only when discovering choices for real — injected test
        // choices stay exactly as given.
        if !injected {
            for recent in RecentCustomModels.load()
            where !resolved.contains(where: { $0.displayName == recent.displayName }) {
                resolved.append(recent)
            }
        }
        self.availableChoices = resolved
        // A visible Chat always has one primary agent in production. Auto is
        // replaced (not appended) when the user explicitly adds their first
        // concrete provider/model.
        let primary = ConfiguredChatAgent(
            provider: "auto", modelTitle: "Auto", effort: "Auto", alias: "auto")
        let seed = ChatThread(ensembleAgents: injected ? [] : [primary])
        self.threads = [seed]
        self.activeThreadId = seed.id
        super.init()
    }

    private static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    private static func interactiveChoices(_ choices: [AgentChoice]) -> [AgentChoice] {
        let visible = choices.filter { $0.kind != .apple }
        return visible.contains(where: { $0.kind == .auto }) ? visible : [.auto] + visible
    }

    /// Build the ordered picker choices: always Auto, plus each provider
    /// whose interactive model backend is actually available on this machine.
    static func resolveChoices(
        config: AppConfig,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [AgentChoice] {
        // Interactive providers shown in the picker (Apple stays a
        // background capability), gated by whether the CLI is actually
        // installed on this Mac. The rows are seeded from the last discovery
        // run's cache (or a static table for the two providers that can't be
        // discovered), then replaced live as each provider answers.
        let interactive: [(InfinittyAIProvider, AgentChoice.Kind, String)] = [
            (.claude, .claude, "a.circle"),
            (.codex, .codex, "o.circle"),
            (.opencode, .opencode, "terminal"),
            (.hermes, .hermes, "brain"),
            (.amp, .amp, "bolt"),
        ]
        var choices: [AgentChoice] = [.auto]
        for (provider, kind, symbol) in interactive
        where ProviderDiscovery.isAvailable(provider, environment: environment) {
            let seededModels = ModelDiscovery.seedModels(for: kind)
            if seededModels.isEmpty {
                // Keep the provider selectable while its ACP catalog is being
                // resolved, but never present a fake “configured default” model.
                choices.append(AgentChoice(
                    kind: kind, modelID: nil, displayName: kind.providerLabel,
                    symbolName: symbol))
            } else {
                for model in seededModels {
                    choices.append(AgentChoice(model, kind: kind, symbolName: symbol))
                }
            }
        }
        return choices
    }

    func attach(to session: TerminalSession) {
        guard !invalidated else { return }
        if self.session !== session {
            // A different terminal is a new authorization target.
            requestedTerminalAccessEnabled = false
        }
        self.session = session
        if let cwd = session.currentDirectory(), !cwd.isEmpty {
            lastWorkspaceDirectory = cwd
        }
        restoreChatHistoryIfNeeded()
        // Attachment only changes availability. It must never authorize access.
        updatePanels()
    }

    func isAttached(to candidate: TerminalSession) -> Bool {
        session === candidate
    }

    var terminalAvailable: Bool { session != nil }
    var terminalAccessEnabled: Bool { requestedTerminalAccessEnabled }
    var effectiveTerminalAccessEnabled: Bool {
        requestedTerminalAccessEnabled && terminalAvailable
    }
    var executionProfile: AgentExecutionProfile {
        effectiveTerminalAccessEnabled ? .visibleTerminal : .workspaceChat
    }

    /// Returns the effective value. Enabling without an attachment is rejected
    /// and normalized to Chat mode.
    @discardableResult
    func setTerminalAccessEnabled(_ enabled: Bool) -> Bool {
        guard !invalidated else { return false }
        let previous = executionProfile
        requestedTerminalAccessEnabled = enabled && terminalAvailable
        if previous != executionProfile {
            if requestInFlight {
                // A capability transition cannot share a transport lifecycle.
                cancelConversationWork()
            } else {
                releaseIdleConversations(for: activeThreadId)
            }
        }
        updatePanels()
        return effectiveTerminalAccessEnabled
    }

    private func releaseIdleConversations(for threadID: UUID) {
        guard let index = threadIndex(threadID) else { return }
        let prefix = threadID.uuidString
        for conversationID in registeredConversationIDs
        where conversationID.hasPrefix(prefix) {
            releaseRegisteredBackendConversation(conversationID)
        }
        threads[index].backendEpoch &+= 1
        threads[index].needsBackendBootstrap = true
        for key in Array(threads[index].agentBackendStates.keys) {
            threads[index].agentBackendStates[key]?.epoch &+= 1
            threads[index].agentBackendStates[key]?.needsBootstrap = true
        }
    }

    func configureCollaboration(
        contextProvider: @escaping () -> CollaborationChatContext?,
        messagePublisher: @escaping (CollaborationChatEmission) -> Void,
        identityPublisher: ((String?, String?) -> Void)? = nil
    ) {
        collaborationContextProvider = contextProvider
        collaborationMessagePublisher = messagePublisher
        collaborationIdentityPublisher = identityPublisher
    }

    /// Workspace precedence is explicit checkout, then the live terminal cwd
    /// only when Terminal mode is effective, then the last project, process
    /// cwd, and finally the home directory.
    func workspaceDirectoryForChat() -> String {
        if let explicit = explicitWorkspaceDirectory, !explicit.isEmpty {
            return explicit
        }
        if effectiveTerminalAccessEnabled,
           let cwd = session?.currentDirectory(), !cwd.isEmpty {
            lastWorkspaceDirectory = cwd
            return cwd
        }
        if let last = lastWorkspaceDirectory, !last.isEmpty {
            return last
        }
        let processCwd = FileManager.default.currentDirectoryPath
        if !processCwd.isEmpty, processCwd != "/" {
            return processCwd
        }
        return NSHomeDirectory()
    }

    /// Binds a chat-only agent to an explicit checkout/worktree without
    /// manufacturing a terminal pane. The provisioning layer validates and
    /// creates the directory before this is called.
    func setWorkspaceDirectory(_ path: String) {
        let value = path.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !invalidated, !value.isEmpty else { return }
        explicitWorkspaceDirectory = value
        lastWorkspaceDirectory = value
        restoreChatHistoryIfNeeded()
        updatePanels()
    }

    /// Versioned app-control projection. This intentionally exposes the
    /// transcript already visible in this Chat and no backend secrets.
    func controlState() -> AssistantChatControlState {
        AssistantChatControlState(
            activeThreadID: activeThreadId.uuidString.lowercased(),
            threads: threads.map { thread in
                AssistantChatControlState.Thread(
                    id: thread.id.uuidString.lowercased(),
                    title: thread.title,
                    messages: thread.messages.map {
                        AssistantChatControlState.Message(
                            role: $0.role,
                            text: $0.text,
                            createdAt: $0.createdAt,
                            tokenCount: $0.tokenCount)
                    },
                    todos: thread.todos.map {
                        AssistantChatControlState.Todo(
                            id: $0.id,
                            content: $0.text,
                            status: $0.status.canonicalValue,
                            assignee: $0.assignee)
                    },
                    updatedAt: thread.updatedAt)
            },
            queuedRequests: pendingRequests.map(\.text),
            requestInFlight: requestInFlight,
            streamingThreadID:
                visibleRun?.request.threadId.uuidString.lowercased(),
            workspaceDirectory: workspaceDirectoryForChat(),
            terminalAvailable: terminalAvailable,
            terminalAccessRequested: requestedTerminalAccessEnabled,
            terminalAccessEffective: effectiveTerminalAccessEnabled,
            executionMode: executionProfile.rawValue,
            ensembleAgents: activeThread?.ensembleAgents.map(\.displayName) ?? [])
    }

    /// Resolves an optional control target. Omitting a thread deliberately
    /// means the thread visible in this Chat, which is the zero-discovery path
    /// used by a scope-bound agent.
    private func todoThreadID(_ rawThreadID: String?) -> UUID? {
        let candidate: UUID
        if let rawThreadID, !rawThreadID.isEmpty {
            guard let parsed = UUID(uuidString: rawThreadID) else { return nil }
            candidate = parsed
        } else {
            candidate = activeThreadId
        }
        return threads.contains(where: { $0.id == candidate }) ? candidate : nil
    }

    func ownsAssistantScopeID(_ scopeID: String) -> Bool {
        guard let prefix = scopeID.split(separator: "#", maxSplits: 1).first,
              let threadID = UUID(uuidString: String(prefix)) else { return false }
        return threads.contains(where: { $0.id == threadID })
    }

    func todosFromControl(threadID rawThreadID: String? = nil) -> [ChatTodo]? {
        guard let threadID = todoThreadID(rawThreadID) else { return nil }
        return threads.first(where: { $0.id == threadID })?.todos
    }

    private func visibleChatPlanContext(threadID: UUID) -> String {
        guard let todos = threads.first(where: { $0.id == threadID })?.todos,
              !todos.isEmpty else { return "" }
        let rows = todos.prefix(100).enumerated().map { index, todo in
            let text = todo.text
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return "\(index). id=\(todo.id) status=\(todo.status.canonicalValue) content=\(text)"
        }
        return """

        --- visible Chat plan ---
        This is first-class state for this Chat thread. Native TodoWrite updates
        are mirrored into it; Infinitty Chat todo tools can also mutate it directly.
        \(rows.joined(separator: "\n"))
        """
    }

    @discardableResult
    func replaceTodosFromControl(
        _ incoming: [ChatTodo], threadID rawThreadID: String? = nil
    ) -> [ChatTodo]? {
        guard let threadID = todoThreadID(rawThreadID),
              let index = threadIndex(threadID) else { return nil }
        let previous = threads[index].todos
        let previousByID = Dictionary(
            previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let previousByText = Dictionary(
            previous.map { ($0.text.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first })
        var usedIDs = Set<String>()
        var normalized: [ChatTodo] = []
        for value in incoming {
            let text = value.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let prior = previousByID[value.id] ?? previousByText[text.lowercased()]
            var id = value.id.trimmingCharacters(in: .whitespacesAndNewlines)
            if id.isEmpty { id = prior?.id ?? "todo-\(UUID().uuidString.lowercased())" }
            if usedIDs.contains(id) { id = "todo-\(UUID().uuidString.lowercased())" }
            usedIDs.insert(id)
            normalized.append(ChatTodo(
                id: id, text: text, status: value.status,
                assignee: value.assignee ?? prior?.assignee))
        }
        if normalized != previous {
            threads[index].todos = normalized
            threads[index].updatedAt = Date()
            if threadID == activeThreadId { updatePanels() }
        }
        return normalized
    }

    @discardableResult
    func updateTodosFromControl(
        threadID rawThreadID: String? = nil,
        todoID: String? = nil,
        content: String? = nil,
        index requestedIndex: Int? = nil,
        all: Bool = false,
        status: ChatTodo.Status
    ) -> (todos: [ChatTodo], changed: Bool, matched: Bool)? {
        guard let threadID = todoThreadID(rawThreadID),
              let threadIndex = threadIndex(threadID) else { return nil }
        let current = threads[threadIndex].todos
        let targets: [Int]
        if all {
            targets = Array(current.indices)
        } else if let todoID {
            targets = current.indices.filter { current[$0].id == todoID }
        } else if let content {
            let needle = content.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            targets = current.indices.filter {
                current[$0].text.lowercased() == needle
            }
        } else if let requestedIndex, current.indices.contains(requestedIndex) {
            targets = [requestedIndex]
        } else {
            targets = []
        }
        guard !targets.isEmpty else { return (current, false, false) }
        var changed = false
        for target in targets where threads[threadIndex].todos[target].status != status {
            threads[threadIndex].todos[target].status = status
            if status == .notStarted {
                threads[threadIndex].todos[target].assignee = nil
            }
            changed = true
        }
        if changed {
            threads[threadIndex].updatedAt = Date()
            if threadID == activeThreadId { updatePanels() }
        }
        return (threads[threadIndex].todos, changed, true)
    }

    private nonisolated static func parseNativeTodoToolInput(
        _ input: String
    ) -> [PaneTodo]? {
        guard let data = input.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawTodos = object["todos"],
              JSONSerialization.isValidJSONObject(rawTodos),
              let todoData = try? JSONSerialization.data(withJSONObject: rawTodos),
              let todoJSON = String(data: todoData, encoding: .utf8),
              let parsed = PaneTodoParser.parse(todoJSON)
        else { return nil }
        return parsed
    }

    private func applyParsedNativeTodos(
        _ parsed: [PaneTodo], threadID rawThreadID: String
    ) -> Bool {
        guard let existing = todosFromControl(threadID: rawThreadID) else {
            return false
        }
        let byText = Dictionary(
            existing.map { ($0.text.lowercased(), $0.id) },
            uniquingKeysWith: { first, _ in first })
        let incoming = parsed.map { todo in
            ChatTodo(
                id: byText[todo.text.lowercased()]
                    ?? "todo-\(UUID().uuidString.lowercased())",
                text: todo.text,
                status: todo.done ? .done : (todo.active ? .pending : .notStarted))
        }
        return replaceTodosFromControl(incoming, threadID: rawThreadID) != nil
    }

    private func applyTodoChangeFromPanel(_ todo: ChatTodo) {
        guard let index = threadIndex(activeThreadId) else { return }
        if let todoIndex = threads[index].todos.firstIndex(where: { $0.id == todo.id }) {
            threads[index].todos[todoIndex] = todo
        } else {
            threads[index].todos.append(todo)
        }
        threads[index].updatedAt = Date()
        updatePanels()
    }

    func submitFromControl(
        _ request: String,
        model: String = "Auto",
        effort: String = "Auto"
    ) {
        submitFromPanel(request, model: model, effort: effort)
    }

    /// Seat a voice-launched agent in this Chat's native multi-agent roster.
    /// This is the same roster and routing used by `/add-agent` in the composer.
    @discardableResult
    func addAgentFromControl(
        query: String, alias: String? = nil, effort: String = "Auto"
    ) throws -> ConfiguredChatAgent {
        let agent: ConfiguredChatAgent
        do {
            agent = try seatAgent(query: query, alias: alias, effort: effort)
        } catch ChatEnsembleError.duplicateAgent where alias == nil {
            guard let candidate = ChatEnsemble.resolve(
                query, choices: availableChoices, effort: effort),
                  let thread = activeThread else {
                throw ChatEnsembleError.unknownAgent(query)
            }
            let taken = Set(thread.ensembleAgents.map(\.alias))
            let base = candidate.alias
            var suffix = 2
            while taken.contains("\(base)-\(suffix)") { suffix += 1 }
            agent = try seatAgent(
                query: query, alias: "\(base)-\(suffix)", effort: effort)
        }
        updatePanels()
        return agent
    }

    /// Resolve a participant already seated in the visible Chat before adding
    /// another copy. Voice uses this when the user says "use the Opus agent in
    /// this chat"; the Chat roster is authoritative even if the agent has not
    /// yet been mirrored into the parked-agent dock.
    @discardableResult
    func addOrReuseAgentFromControl(
        query: String, alias: String? = nil, effort: String = "Auto"
    ) throws -> ConfiguredChatAgent {
        guard let index = threadIndex(activeThreadId) else {
            throw ChatEnsembleError.missingAgent
        }
        let needle = ChatEnsemble.normalizedAlias(query)
        let requestedAlias = alias.map(ChatEnsemble.normalizedAlias)
        let resolved = ChatEnsemble.resolve(
            query, choices: availableChoices, effort: effort)
        if let agentIndex = threads[index].ensembleAgents.firstIndex(where: { agent in
            if let requestedAlias, !requestedAlias.isEmpty, agent.alias == requestedAlias {
                return true
            }
            let values = [
                agent.id, agent.alias, agent.provider, agent.modelID,
                agent.modelTitle, agent.displayName,
            ].compactMap { $0 }.map(ChatEnsemble.normalizedAlias)
            if values.contains(needle) { return true }
            if let resolved {
                return agent.provider == resolved.provider
                    && agent.modelID == resolved.modelID
            }
            return values.contains { !$0.isEmpty && ($0.contains(needle) || needle.contains($0)) }
        }) {
            if !threads[index].ensembleAgents[agentIndex].isEnabled {
                threads[index].ensembleAgents[agentIndex].isEnabled = true
                updatePanels()
            }
            return threads[index].ensembleAgents[agentIndex]
        }
        return try addAgentFromControl(query: query, alias: alias, effort: effort)
    }

    func agentRosterSummaryFromControl() -> [String] {
        (activeThread?.ensembleAgents ?? []).filter { !$0.isDefault }.map { agent in
            "\(agent.displayName) (@\(agent.alias), \(agent.provider), \(agent.modelTitle))"
        }
    }

    /// Seats a capability selector result without inventing a provider/model
    /// identifier. The candidate must have come from the discovered catalog.
    @discardableResult
    func addAgentFromControl(
        candidate: AgentCapabilityCandidate,
        alias: String? = nil,
        fallbackEffort: String = "Auto"
    ) throws -> ConfiguredChatAgent {
        try addAgentFromControl(
            query: candidate.chatQuery,
            alias: alias,
            effort: candidate.effort ?? fallbackEffort)
    }

    /// Copy the common spoken thread into the Chat workroom without duplicating
    /// turns when later agents join the same pane.
    func mergeVoiceConversation(
        _ turns: [VoiceTranscriptTurn], threadID rawThreadID: String? = nil
    ) {
        guard !invalidated else { return }
        let targetThreadID = rawThreadID.flatMap(UUID.init(uuidString:)) ?? activeThreadId
        guard threads.contains(where: { $0.id == targetThreadID }) else { return }
        for turn in turns where importedVoiceTurnIDs[
            targetThreadID, default: []
        ].insert(turn.id).inserted {
            let role = turn.isUser ? "You" : "Voice"
            appendMessage(
                AssistantChatMessage(
                    role: role, text: turn.text, createdAt: turn.timestamp),
                to: targetThreadID, titleFromUser: turn.isUser)
        }
        if targetThreadID == activeThreadId { updatePanels() }
    }

    func submitToAgentFromControl(
        agentID: String, threadID rawThreadID: String, text: String
    ) throws {
        guard !invalidated else {
            throw VoiceAgentDockError.actionUnavailable(
                "accept messages because its Chat was closed")
        }
        guard let threadID = UUID(uuidString: rawThreadID),
              let index = threadIndex(threadID) else {
            throw VoiceAgentDockError.actionUnavailable(
                "accept messages because its Chat thread is unavailable")
        }
        guard let agent = threads[index].ensembleAgents.first(where: {
            $0.id == agentID
        }) else {
            throw VoiceAgentDockError.actionUnavailable(
                "accept messages because the agent left its Chat")
        }
        guard agent.isEnabled else {
            throw VoiceAgentDockError.actionUnavailable(
                "accept messages while @\(agent.alias) is disabled")
        }
        let request = Self.bounded(
            text.trimmingCharacters(in: .whitespacesAndNewlines),
            to: Self.maxComposerBytes)
        guard !request.isEmpty else {
            throw VoiceAgentDockError.actionUnavailable("accept an empty message")
        }
        threads[index].lastSelectedEffort = agent.effort
        enqueueTurnGroup(
            "@\(agent.alias) \(request)", model: agent.modelTitle,
            effort: agent.effort, threadID: threadID)
        if threadID == activeThreadId { updatePanels() }
        processNextRequest()
    }

    func voiceAgentActivity(
        agentID: String, threadID rawThreadID: String
    ) -> VoiceChatAgentActivity {
        guard let threadID = UUID(uuidString: rawThreadID),
              let thread = threads.first(where: { $0.id == threadID }),
              let agent = thread.ensembleAgents.first(where: { $0.id == agentID })
        else {
            return VoiceChatAgentActivity(
                status: .failed, detail: "Agent is no longer in this Chat",
                recentOutput: nil)
        }
        if activeRun(forAgentID: agentID, threadID: threadID) != nil {
            return VoiceChatAgentActivity(
                status: .running, detail: "@\(agent.alias) is working",
                recentOutput: nil)
        }
        if pendingRequests.contains(where: {
            $0.threadId == threadID && $0.agent?.id == agentID
        }) {
            return VoiceChatAgentActivity(
                status: .starting, detail: "@\(agent.alias) is queued",
                recentOutput: nil)
        }
        let recent = thread.messages.last(where: {
            $0.author == agent.displayName || $0.author == agent.alias
        })?.text
        return VoiceChatAgentActivity(
            status: .done, detail: "@\(agent.alias) is ready",
            recentOutput: recent)
    }

    /// Stop one agent lane without interrupting the other agents sharing Chat.
    func cancelAgentWorkFromControl(agentID: String, threadID rawThreadID: String) {
        guard let threadID = UUID(uuidString: rawThreadID) else { return }
        pendingRequests.removeAll {
            $0.threadId == threadID && $0.agent?.id == agentID
        }
        if let run = activeRun(forAgentID: agentID, threadID: threadID) {
            finishRunTelemetry(for: run.request)
            forgetRun(run.request.id)
            releaseRegisteredBackendConversation(run.conversationID)
            if let index = threadIndex(run.request.threadId) {
                threads[index].agentBackendStates[agentID]?.epoch &+= 1
                threads[index].agentBackendStates[agentID]?.needsBootstrap = true
            }
        }
        refreshActivityChrome()
        updatePanels()
        processNextRequest()
    }

    @discardableResult
    func selectThreadFromControl(_ id: String) -> Bool {
        guard let threadID = UUID(uuidString: id),
              threads.contains(where: { $0.id == threadID })
        else { return false }
        selectThread(threadID)
        return true
    }

    /// Panel for embedding in a Chat leaf. Never reuses a panel that is already
    /// in another host — doing so would empty the first Chat pane (black).
    func makeSidebarPanelView(
        hasExternalNewChatAction: Bool = false
    ) -> PetAssistantPanelView {
        pruneExtraSidebarPanels()
        if let sidebarPanel,
           sidebarPanel.superview == nil,
           sidebarPanel.hasExternalNewChatAction
                == hasExternalNewChatAction {
            return sidebarPanel
        }
        let panel = makePanelView(
            presentation: .sidebar,
            hasExternalNewChatAction: hasExternalNewChatAction)
        if sidebarPanel == nil || sidebarPanel?.superview == nil {
            sidebarPanel = panel
        } else {
            extraSidebarPanels.append(WeakPetAssistantPanel(panel))
        }
        return panel
    }

    private func pruneExtraSidebarPanels() {
        extraSidebarPanels.removeAll { $0.panel == nil }
    }

    private var allSidebarPanels: [PetAssistantPanelView] {
        pruneExtraSidebarPanels()
        var panels: [PetAssistantPanelView] = []
        if let sidebarPanel { panels.append(sidebarPanel) }
        panels.append(contentsOf: extraSidebarPanels.compactMap(\.panel))
        return panels
    }

    private func makePanelView(
        presentation: PetAssistantPanelView.Presentation,
        hasExternalNewChatAction: Bool = false
    ) -> PetAssistantPanelView {
        restoreChatHistoryIfNeeded()
        let panel = PetAssistantPanelView(
            presentation: presentation, config: config,
            choices: availableChoices,
            hasExternalNewChatAction: hasExternalNewChatAction)
        panel.setToolEventScopeID(backendConversationID(for: activeThreadId))
        panel.setApprovalEventScopeID(backendConversationID(for: activeThreadId))
        panel.setRunTelemetry(
            activeThread?.runTelemetry ?? AssistantRunTelemetrySnapshot())
        panel.setTodos(activeThread?.todos ?? [])
        panel.setMessages(sidebarMessages)
        panel.setQueuedMessages(queuedPrompts(for: activeThreadId))
        panel.setQueuedPromptGroups(queuedPromptGroups(for: activeThreadId))
        panel.setComposerProjectRoot(session?.currentDirectory())
        panel.setHasFiles(!lastFiles.isEmpty)
        panel.onSubmit = { [weak self] request, model, effort in
            self?.submitFromPanel(request, model: model, effort: effort)
        }
        panel.onShowFiles = { [weak self] in
            guard let self, !self.lastFiles.isEmpty else { return }
            self.onShowInSidePanel?(self.lastFiles, self.lastQuery)
        }
        panel.onOpenLink = { [weak self] url in
            self?.onOpenLink?(url) ?? false
        }
        panel.onTerminalAccessChange = { [weak self] enabled in
            self?.setTerminalAccessEnabled(enabled)
        }
        panel.onAddAgent = { [weak self] model, effort, alias in
            self?.addSelectedAgent(model: model, effort: effort, alias: alias)
        }
        panel.onSuggestComplementaryAgent = { [weak self] in
            self?.suggestComplementaryAgent() ?? (nil, nil)
        }
        panel.onFastModeChange = { [weak self] enabled in
            self?.setFastModeEnabled(enabled)
        }
        panel.onTodoChanged = { [weak self] todo in
            self?.applyTodoChangeFromPanel(todo)
        }
        panel.setFastModeEnabled(activeThread?.lastSelectedFastMode ?? false)
        panel.onToggleAgent = { [weak self] id in
            self?.toggleAgent(id: id)
        }
        panel.onEditQueuedPrompt = { [weak self] groupID, text in
            self?.editQueuedPrompt(groupID: groupID, text: text)
        }
        panel.onDeleteQueuedPrompt = { [weak self] groupID in
            self?.deleteQueuedPrompt(groupID: groupID)
        }
        panel.onSendQueuedPromptNow = { [weak self] groupID in
            self?.sendQueuedPromptNow(groupID: groupID)
        }
        panel.onHandoffQueuedPrompt = { [weak self] groupID in
            self?.handoffQueuedPrompt(groupID: groupID)
        }
        panel.onStop = { [weak self] in self?.cancelActiveThreadWork() }
        panel.setTerminalAccess(
            available: terminalAvailable,
            enabled: effectiveTerminalAccessEnabled)
        panel.setRoster(activeThread?.ensembleAgents ?? [])
        panel.setThreads(conversationSummaries(), activeId: activeThreadId.uuidString)
        panel.onNewChat = { [weak self] in self?.startNewChat() }
        panel.onSelectThread = { [weak self] id in
            guard let uuid = UUID(uuidString: id) else { return }
            self?.selectThread(uuid)
        }
        return panel
    }

    /// Opens a blank thread. The previous transcript stays in the switcher.
    /// Pending/in-flight turns on the thread we leave are cancelled (stale
    /// completions drop); messages already shown remain. An empty active
    /// thread is reused so we don't pile up blanks.
    func startNewChat() {
        guard !invalidated else { return }
        var shouldResumeOtherThreads = false
        defer {
            if shouldResumeOtherThreads {
                processNextRequest()
            }
        }
        if let active = activeThread {
            bumpGeneration(of: active.id)
            shouldResumeOtherThreads = dropPending(for: active.id)
            if active.messages.isEmpty && active.todos.isEmpty {
                lastFiles.removeAll()
                lastQuery = nil
                recoveryContexts.removeValue(forKey: active.id)
                setPanelsThinking(false)
                setPanelsStreaming(nil)
                updatePanels()
                return
            }
        }
        let primary = ConfiguredChatAgent(
            provider: "auto", modelTitle: "Auto", effort: "Auto", alias: "auto")
        let fresh = ChatThread(
            ensembleAgents: seedsDefaultAgent ? [primary] : [])
        threads.insert(fresh, at: 0)
        activeThreadId = fresh.id
        lastFiles.removeAll()
        lastQuery = nil
        setPanelsThinking(false)
        setPanelsStreaming(nil)
        updatePanels()
        scheduleChatHistorySave()
    }

    func selectThread(_ id: UUID) {
        guard threads.contains(where: { $0.id == id }) else { return }
        guard id != activeThreadId else { return }
        activeThreadId = id
        // Only show thinking/stream chrome for the thread that's actually live.
        if !hasActiveRun(threadID: id) { setPanelsStreaming(nil) }
        refreshActivityChrome()
        updatePanels()
        scheduleChatHistorySave()
    }

    private func bumpGeneration(of id: UUID) {
        guard let idx = threads.firstIndex(where: { $0.id == id }) else { return }
        threads[idx].generation += 1
    }

    @discardableResult
    private func dropPending(for id: UUID) -> Bool {
        let hadPendingRequest = pendingRequests.contains { $0.threadId == id }
        pendingRequests.removeAll { $0.threadId == id }
        ensembleTurnStates = ensembleTurnStates.filter { $0.value.threadId != id }
        let cancelledActiveRequest = hasActiveRun(threadID: id)
        if hadPendingRequest || cancelledActiveRequest {
            let threadPrefix = id.uuidString
            var oldConversationIDs = Set(
                registeredConversationIDs.filter { $0.hasPrefix(threadPrefix) })
            for run in activeRuns.values
            where run.conversationID.hasPrefix(threadPrefix) {
                oldConversationIDs.insert(run.conversationID)
            }
            if oldConversationIDs.isEmpty {
                oldConversationIDs.insert(backendConversationID(for: id))
            }
            // Cancellation means the next turn must bootstrap visible history,
            // so retain no keyed transport state. Release also tombstones the
            // id, preventing already-queued bridge work from recreating it.
            for conversationID in oldConversationIDs {
                releaseRegisteredBackendConversation(conversationID)
            }
            if let idx = threadIndex(id) {
                threads[idx].backendEpoch &+= 1
                threads[idx].needsBackendBootstrap = true
                for key in Array(threads[idx].agentBackendStates.keys) {
                    threads[idx].agentBackendStates[key]?.epoch &+= 1
                    threads[idx].agentBackendStates[key]?.needsBootstrap = true
                }
            }
        }
        if cancelledActiveRequest {
            if let index = threadIndex(id) {
                threads[index].runTelemetry.finishRun()
            }
            for runID in activeRuns.filter({ $0.value.request.threadId == id }).keys {
                forgetRun(runID)
            }
        }
        return cancelledActiveRequest
    }

    private func threadIndex(_ id: UUID) -> Int? {
        threads.firstIndex(where: { $0.id == id })
    }

    private static func backendConversationID(
        threadID: UUID, epoch: Int
    ) -> String {
        AgentConversationIdentity.transportID(threadID: threadID, epoch: epoch)
    }

    private func backendConversationID(for threadID: UUID) -> String {
        backendConversationID(for: threadID, agent: nil)
    }

    private func backendConversationID(
        for threadID: UUID, agent: ConfiguredChatAgent?
    ) -> String {
        guard let agent,
              let thread = threads.first(where: { $0.id == threadID })
        else {
            let epoch = threads.first(where: { $0.id == threadID })?.backendEpoch ?? 0
            return Self.backendConversationID(threadID: threadID, epoch: epoch)
        }
        let epoch = thread.agentBackendStates[agent.id]?.epoch ?? 0
        return AgentConversationIdentity.transportID(
            threadID: threadID, agentID: agent.id, epoch: epoch)
    }

    private func appendMessage(
        _ message: AssistantChatMessage, to threadId: UUID, titleFromUser: Bool = false
    ) {
        guard let idx = threadIndex(threadId) else { return }
        threads[idx].messages.append(message)
        threads[idx].updatedAt = Date()
        conversationQualityLog?.recordMessage(
            conversationID: threadId.uuidString.lowercased(),
            surface: "chat", role: message.role, text: message.text,
            timestamp: message.createdAt)
        if titleFromUser,
           ChatThread.isGenericTitle(threads[idx].title),
           message.role == "You" {
            requestGeneratedTitle(for: threadId, prompt: message.text)
        }
        scheduleChatHistorySave()
    }

    /// Cheap-model title for a still-generic thread. The switcher stays
    /// "New chat" until this returns; a failed or missing namer falls back
    /// to the first prompt line so the list is never stuck blank.
    private func requestGeneratedTitle(for threadId: UUID, prompt: String) {
        let generation = threads.first(where: { $0.id == threadId })?.generation ?? 0
        let apply: (String) -> Void = { [weak self] title in
            guard let self, !self.invalidated else { return }
            guard let idx = self.threadIndex(threadId),
                  self.threads[idx].generation == generation,
                  ChatThread.isGenericTitle(self.threads[idx].title)
            else { return }
            self.threads[idx].title = title
            self.updatePanels()
            self.scheduleChatHistorySave()
        }
        let fallback = ChatThread.title(fromFirstUserMessage: prompt)
        guard let titleNamer else {
            apply(fallback)
            return
        }
        titleNamer.name(firstPrompt: prompt) { titled in
            let work = {
                apply(titled ?? fallback)
            }
            if Thread.isMainThread { work() }
            else { DispatchQueue.main.async(execute: work) }
        }
    }

    private static func appleTitleNamer(_ prompt: String) async -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return await PetAssistantFM.answer(
                system: ChatTitleNamer.systemPrompt, user: prompt)
        }
        #endif
        return nil
    }

    /// Browser inspector hand-off. This intentionally uses the same queued
    /// request path as a typed chat turn so it appears in the transcript and
    /// respects the currently attached terminal/session context.
    func submitBrowserAnnotation(_ annotation: BrowserAnnotation) {
        submitBrowserAnnotations([annotation])
    }

    /// Send a single, ordered feedback pass to the agent. A batch is one
    /// normal chat request (rather than one request per marker), preserving
    /// the user's priority and letting the agent reason across related notes.
    func submitBrowserAnnotations(_ annotations: [BrowserAnnotation]) {
        guard !annotations.isEmpty else { return }
        submitFromPanel(
            BrowserAnnotation.aiContext(for: annotations),
            model: "Auto · Best available")
    }

    func prepareRecovery(
        context: String, provider: AgentChoice.Kind, transcriptPath: String? = nil
    ) {
        startNewChat()
        var imported: [AssistantChatMessage] = []
        if let transcriptPath {
            imported = Self.recentConversation(at: transcriptPath)
            sidebarMessages = imported
            if let firstUser = imported.first(where: { $0.role == "You" }),
               let idx = threadIndex(activeThreadId) {
                threads[idx].title = ChatThread.title(fromFirstUserMessage: firstUser.text)
            }
        }
        let importedContext = imported.map {
            "\($0.role): \($0.text)"
        }.joined(separator: "\n\n")
        recoveryContexts[activeThreadId] = importedContext.isEmpty
            ? context
            : context + "\n--- recent recovered turns ---\n" + importedContext
        if sidebarMessages.isEmpty {
            sidebarMessages = [AssistantChatMessage(
                role: "Assistant",
                text: "Session context recovered. Continue below when you're ready.")]
        }
        for panel in allVisiblePanels {
            _ = panel.selectProvider(provider)
        }
        updatePanels()
    }

    /// Running lanes first (in start order), then everything still waiting, so
    /// the list reads top-to-bottom as "happening now" then "next".
    private func queuedPrompts(for threadID: UUID) -> [AssistantQueuedPrompt] {
        // With one lane the transcript plus the thinking row already say what
        // is in flight. Running rows earn their place only when several agents
        // can be busy at once.
        let concurrentLanesPossible = (threads.first(where: { $0.id == threadID })?
            .ensembleAgents.filter(\.isEnabled).count ?? 0) > 1
        let running = (concurrentLanesPossible ? runStartOrder : [])
            .compactMap { activeRuns[$0] }
            .filter { $0.request.threadId == threadID }
            .map {
                AssistantQueuedPrompt(
                    text: $0.request.text,
                    agentLabel: $0.request.agent?.displayName ?? $0.author,
                    isRunning: true)
            }
        let waiting = pendingRequests
            .filter { $0.threadId == threadID }
            .map {
                AssistantQueuedPrompt(
                    text: $0.text,
                    agentLabel: $0.agent?.displayName,
                    isRunning: false)
            }
        return running + waiting
    }

    private func queuedPromptGroups(for threadID: UUID) -> [TitermQueuedPromptGroup] {
        let concurrentLanesPossible = (threads.first { $0.id == threadID }?.ensembleAgents
            .filter(\.isEnabled).count ?? 0) > 1
        let active = (concurrentLanesPossible ? runStartOrder.compactMap {
            activeRuns[$0]?.request
        } : [])
            .filter { $0.threadId == threadID }
        let waiting = pendingRequests.filter { $0.threadId == threadID }
        let requests = active + waiting
        guard !requests.isEmpty else { return [] }

        var order: [UUID] = []
        var textByGroup: [UUID: String] = [:]
        for request in requests where textByGroup[request.groupID] == nil {
            order.append(request.groupID)
            textByGroup[request.groupID] = request.text
        }

        let thread = threads.first { $0.id == threadID }
        return order.compactMap { groupID in
            guard let text = textByGroup[groupID] else { return nil }
            let state = ensembleTurnStates[groupID]
            let activeAgentIDs = Set(active
                .filter { $0.groupID == groupID }
                .compactMap { $0.agent?.id })
            let targetIDs = state?.targetAgentIDs ?? requests
                .filter { $0.groupID == groupID }
                .compactMap { $0.agent?.id }
            let agents = targetIDs.compactMap { id -> TitermAgentReceipt? in
                guard let agent = thread?.ensembleAgents.first(where: { $0.id == id })
                else { return nil }
                return TitermAgentReceipt(
                    id: id,
                    name: agent.displayName,
                    isRead: state?.readAgentIDs.contains(id) == true,
                    isActive: activeAgentIDs.contains(id)
                )
            }
            return TitermQueuedPromptGroup(
                id: groupID.uuidString,
                text: text,
                agents: agents)
        }
    }

    private func conversationSummaries() -> [(id: String, title: String)] {
        threads
            .sorted { $0.updatedAt > $1.updatedAt }
            .map { (id: $0.id.uuidString, title: $0.title) }
    }

    private func updatePanels() {
        let activePending = queuedPrompts(for: activeThreadId)
        let threadSummaries = conversationSummaries()
        let activeId = activeThreadId.uuidString
        let activeBackendID = visibleRun?.conversationID
            ?? backendConversationID(for: activeThreadId)
        // Every live lane on this thread contributes tool cards, not just the
        // one owning the streaming tail.
        var liveScopeIDs = runStartOrder.compactMap { activeRuns[$0] }
            .filter { $0.request.threadId == activeThreadId }
            .map(\.conversationID)
        if liveScopeIDs.isEmpty { liveScopeIDs = [activeBackendID] }
        for panel in allVisiblePanels {
            // Clear thread-scoped live state before rebuilding its messages.
            // The finished run's tool list can then be folded into the new
            // assistant row without briefly attaching it to another thread.
            panel.setThreads(threadSummaries, activeId: activeId)
            panel.setToolEventScopeIDs(liveScopeIDs)
            panel.setApprovalEventScopeID(activeBackendID)
            panel.setRunTelemetry(
                activeThread?.runTelemetry ?? AssistantRunTelemetrySnapshot())
            panel.setTodos(activeThread?.todos ?? [])
            panel.setFastModeEnabled(activeThread?.lastSelectedFastMode ?? false)
            panel.setMessages(sidebarMessages)
            panel.setQueuedMessages(activePending)
            panel.setQueuedPromptGroups(queuedPromptGroups(for: activeThreadId))
        panel.setComposerProjectRoot(session?.currentDirectory())
            panel.setHasFiles(!lastFiles.isEmpty)
            panel.setTerminalAccess(
                available: terminalAvailable,
                enabled: effectiveTerminalAccessEnabled)
            panel.setRoster(activeThread?.ensembleAgents ?? [])
        }
        restoreChatHistoryIfNeeded()
    }

    private func restoreChatHistoryIfNeeded() {
        guard let store = chatHistoryStore, !invalidated else { return }
        let workspace = workspaceDirectoryForChat()
        if restoredChatWorkspace == workspace { return }
        let hasLocalWork = threads.contains { !$0.messages.isEmpty }
            || !pendingRequests.isEmpty
        if hasLocalWork {
            restoredChatWorkspace = workspace
            return
        }
        if let snapshot = store.load(workspace: workspace),
           !snapshot.threads.isEmpty {
            applyChatHistory(snapshot)
            restoredChatWorkspace = workspace
            updatePanels()
            return
        }
        restoredChatWorkspace = workspace
        restoreChatHistoryFromQualityLog()
    }

    private var restoredChatWorkspace: String?

    private func applyChatHistory(_ snapshot: ChatHistorySnapshot) {
        let primary = ConfiguredChatAgent(
            provider: "auto", modelTitle: "Auto", effort: "Auto", alias: "auto")
        let restored = snapshot.threads.map { item -> ChatThread in
            let title: String = {
                if item.title != "New chat", !item.title.isEmpty { return item.title }
                return item.messages
                    .first(where: { $0.role == "You" || $0.role.lowercased() == "user" })
                    .map { ChatThread.title(fromFirstUserMessage: $0.text) }
                    ?? (item.title.isEmpty ? "New chat" : item.title)
            }()
            return ChatThread(
                id: item.id,
                title: title,
                messages: item.messages.map {
                    AssistantChatMessage(
                        role: $0.role,
                        text: $0.text,
                        createdAt: $0.createdAt,
                        author: $0.author,
                        respondingToAuthor: $0.respondingToAuthor)
                },
                updatedAt: item.updatedAt,
                ensembleAgents: seedsDefaultAgent ? [primary] : [])
        }
        guard !restored.isEmpty else { return }
        threads = restored
        if restored.contains(where: { $0.id == snapshot.activeThreadID }) {
            activeThreadId = snapshot.activeThreadID
        } else {
            activeThreadId = restored[0].id
        }
    }

    private func restoreChatHistoryFromQualityLog() {
        guard let log = conversationQualityLog else { return }
        Task { @MainActor [weak self] in
            guard let self, !self.invalidated else { return }
            let events = await log.recentMessagesAsync(
                surface: "chat", limit: 100, maximumBytes: 256 * 1_024)
            guard self.threads.allSatisfy({ $0.messages.isEmpty }),
                  self.pendingRequests.isEmpty else { return }
            self.applyQualityLogHistory(events)
            if self.threads.contains(where: { !$0.messages.isEmpty }) {
                self.updatePanels()
                self.scheduleChatHistorySave()
            }
        }
    }

    private func applyQualityLogHistory(_ events: [ConversationQualityEvent]) {
        let grouped = Dictionary(grouping: events) { $0.conversationID }
        let primary = ConfiguredChatAgent(
            provider: "auto", modelTitle: "Auto", effort: "Auto", alias: "auto")
        var restored: [ChatThread] = grouped.keys.compactMap { key in
            guard let uuid = UUID(uuidString: key) else { return nil }
            let lines = (grouped[key] ?? []).sorted { $0.timestamp < $1.timestamp }
            let messages = lines.compactMap { event -> AssistantChatMessage? in
                guard let role = event.role, let text = event.text else { return nil }
                return AssistantChatMessage(
                    role: role, text: text, createdAt: event.timestamp)
            }
            guard !messages.isEmpty else { return nil }
            let title = messages.first(where: { $0.role == "You" || $0.role.lowercased() == "user" })
                .map { ChatThread.title(fromFirstUserMessage: $0.text) }
                ?? "Chat"
            return ChatThread(
                id: uuid,
                title: title,
                messages: messages,
                updatedAt: messages.last?.createdAt ?? Date(),
                ensembleAgents: seedsDefaultAgent ? [primary] : [])
        }
        restored.sort { $0.updatedAt > $1.updatedAt }
        guard !restored.isEmpty else { return }
        threads = restored
        activeThreadId = restored[0].id
    }

    private func scheduleChatHistorySave() {
        guard chatHistoryStore != nil else { return }
        chatHistorySaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.saveChatHistoryNow()
        }
        chatHistorySaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func saveChatHistoryNow() {
        guard let store = chatHistoryStore else { return }
        let snapshot = ChatHistorySnapshot.from(
            threads: threads, activeThreadID: activeThreadId)
        try? store.save(snapshot, workspace: workspaceDirectoryForChat())
    }

    private var allVisiblePanels: [PetAssistantPanelView] {
        var panels = allSidebarPanels
        if let popoverPanel { panels.append(popoverPanel) }
        return panels
    }

    /// Applies Settings-owned ShadKit appearance without replacing the Chat
    /// thread or backend state.
    func applyConfig(_ config: AppConfig) {
        self.config = config
        for panel in allVisiblePanels {
            panel.applyConfig(config)
        }
    }

    private func setPanelsThinking(_ thinking: Bool, label: String? = nil) {
        for panel in allVisiblePanels {
            panel.setThinking(thinking, label: label)
        }
    }

    /// Apply an explicit stream-state transition. Request partials use the
    /// identity-scoped overload below.
    private func setPanelsStreaming(_ text: String?) {
        let apply = { [weak self] in
            guard let self else { return }
            for panel in self.allVisiblePanels {
                panel.setStreamingText(text)
            }
        }
        if Thread.isMainThread { apply() }
        else { DispatchQueue.main.async(execute: apply) }
    }

    /// A bridge may emit tokens after cancellation. Only the exact active
    /// request, still on its original thread generation, may paint the visible
    /// live tail.
    private func setPanelsStreaming(_ text: String, for request: PendingRequest) {
        let apply = { [weak self] in
            guard let self,
                  self.visibleRunID == request.id,
                  self.activeThreadId == request.threadId,
                  self.threads.first(where: { $0.id == request.threadId })?
                    .generation == request.generation
            else { return }
            for panel in self.allVisiblePanels {
                panel.setStreamingText(text)
            }
        }
        if Thread.isMainThread { apply() }
        else { DispatchQueue.main.async(execute: apply) }
    }

    /// QA seam: submits a request as though it came from the composer, so a
    /// screenshot pass can drive a real turn.
    func submitForQA(_ request: String) {
        submitFromControl(request)
    }

    var configuredAgentsForTesting: [ConfiguredChatAgent] {
        activeThread?.ensembleAgents ?? []
    }

    func toggleAgentForTesting(_ id: String) {
        toggleAgent(id: id)
    }

    private func submitFromPanel(_ request: String, model: String, effort: String = "Auto") {
        guard !invalidated else { return }
        let request = Self.bounded(
            request.trimmingCharacters(in: .whitespacesAndNewlines),
            to: Self.maxComposerBytes)
        guard !request.isEmpty else { return }
        if let index = threadIndex(activeThreadId) {
            threads[index].lastSelectedEffort = effort
        }
        if let command = ComposerBashMode.command(in: request) {
            submitBashCommand(command, rawRequest: request)
            return
        }

        if let command = ChatEnsemble.addAgentArgument(in: request) {
            switch command {
            case .failure(let error):
                appendMessage(AssistantChatMessage(role: "System", text: error.description),
                              to: activeThreadId)
            case .success(let parsed):
                addAgent(query: parsed.query, alias: parsed.alias, effort: effort)
            }
            updatePanels()
            return
        }

        enqueueTurnGroup(request, model: model, effort: effort)
        updatePanels()
        processNextRequest()
    }

    /// `!cmd` stays in Chat: run `/bin/zsh -c` in the workspace and write the
    /// output onto the transcript. No model turn, no terminal pane.
    private func submitBashCommand(_ command: String, rawRequest: String) {
        let threadID = activeThreadId
        appendMessage(
            AssistantChatMessage(role: "You", text: rawRequest),
            to: threadID,
            titleFromUser: true)
        guard !command.isEmpty else {
            appendMessage(
                AssistantChatMessage(
                    role: "System",
                    text: "Type a shell command after !"),
                to: threadID)
            updatePanels()
            return
        }

        let cwd = workspaceDirectoryForChat()
        let toolID = "bash-\(UUID().uuidString)"
        let running = AssistantToolEvent(
            id: toolID, name: "Bash", state: .running, input: command)
        for panel in allVisiblePanels { panel.applyToolEvent(running) }
        updatePanels()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = ComposerBashMode.run(command: command, cwd: cwd)
            DispatchQueue.main.async {
                guard let self, !self.invalidated else { return }
                let finished = AssistantToolEvent(
                    id: toolID,
                    name: "Bash",
                    state: result.succeeded ? .completed : .failed,
                    input: command,
                    output: result.displayText,
                    errorText: result.succeeded
                        ? nil
                        : (result.timedOut ? "timed out" : "exit \(result.exitCode)"))
                for panel in self.allVisiblePanels {
                    panel.applyToolEvent(finished)
                }
                self.appendMessage(
                    AssistantChatMessage(
                        role: "Assistant",
                        text: result.displayText,
                        author: "Bash"),
                    to: threadID)
                self.updatePanels()
            }
        }
    }

    private func setFastModeEnabled(_ enabled: Bool) {
        guard let index = threadIndex(activeThreadId) else { return }
        threads[index].lastSelectedFastMode = enabled
        for panel in allVisiblePanels {
            panel.setFastModeEnabled(enabled)
        }
    }

    private func editQueuedPrompt(groupID rawGroupID: String, text: String) {
        guard let groupID = UUID(uuidString: rawGroupID),
              !activeRuns.values.contains(where: {
                  $0.request.groupID == groupID
              })
        else { return }
        let bounded = Self.bounded(
            text.trimmingCharacters(in: .whitespacesAndNewlines),
            to: Self.maxComposerBytes)
        guard !bounded.isEmpty else { return }
        var changed = false
        for index in pendingRequests.indices
        where pendingRequests[index].groupID == groupID
            && pendingRequests[index].threadId == activeThreadId {
            pendingRequests[index].text = bounded
            changed = true
        }
        guard changed else { return }
        updatePanels()
    }

    private func deleteQueuedPrompt(groupID rawGroupID: String) {
        guard let groupID = UUID(uuidString: rawGroupID),
              !activeRuns.values.contains(where: {
                  $0.request.groupID == groupID
              })
        else { return }
        let before = pendingRequests.count
        pendingRequests.removeAll {
            $0.groupID == groupID && $0.threadId == activeThreadId
        }
        guard pendingRequests.count != before else { return }
        if !pendingRequests.contains(where: { $0.groupID == groupID }) {
            ensembleTurnStates.removeValue(forKey: groupID)
        }
        processNextRequest()
    }

    /// "Send now" on a queued turn.
    ///
    /// Moving the turn to the front is not enough on its own: `nextEligible`
    /// blocks any request whose lane an active run already holds, and a queue
    /// only exists *because* a turn is running. Reordering alone therefore did
    /// nothing in exactly the case the button is pressed. So "now" means now —
    /// the runs holding this turn's lanes are stopped first, the same way Stop
    /// would end them, and the expedited turn starts immediately.
    private func sendQueuedPromptNow(groupID rawGroupID: String) {
        guard let groupID = UUID(uuidString: rawGroupID),
              !activeRuns.values.contains(where: {
                  $0.request.groupID == groupID
              })
        else { return }
        let groupRequests = pendingRequests.filter {
            $0.groupID == groupID && $0.threadId == activeThreadId
        }
        guard !groupRequests.isEmpty else { return }

        let wantedLanes = Set(groupRequests.map(\.laneKey))
        let blocking = activeRuns.filter {
            wantedLanes.contains($0.value.request.laneKey)
        }
        for (runID, run) in blocking {
            // Release the keyed epoch so the provider's in-flight work cannot
            // land on the expedited turn. Advance the lane and require a
            // transcript bootstrap before dropping the run, matching Stop's
            // stateful-provider lifecycle instead of reusing a tombstoned ID.
            releaseRegisteredBackendConversation(run.conversationID)
            markBackendBootstrapNeeded(after: run.request)
            _ = advanceBackendEpoch(for: run.request)
            if tailOwnerRunID == runID { tailOwnerRunID = nil }
            forgetRun(runID)
        }
        if !blocking.isEmpty {
            setPanelsStreaming(nil)
            setPanelsThinking(false)
        }

        pendingRequests.removeAll {
            $0.groupID == groupID && $0.threadId == activeThreadId
        }
        pendingRequests.insert(contentsOf: groupRequests, at: 0)
        processNextRequest()
    }

    /// Move a waiting turn onto an idle configured agent. If every configured
    /// lane is busy, add one provider-backed agent from the discovered local
    /// catalog and run the turn there. The lane scheduler starts it beside the
    /// existing work.
    private func handoffQueuedPrompt(groupID rawGroupID: String) {
        guard let groupID = UUID(uuidString: rawGroupID),
              let threadIndex = threadIndex(activeThreadId),
              !activeRuns.values.contains(where: {
                  $0.request.groupID == groupID
              })
        else { return }
        let indexed = pendingRequests.enumerated().filter {
            $0.element.groupID == groupID
                && $0.element.threadId == activeThreadId
        }
        guard let first = indexed.first else { return }
        let currentAgentIDs = Set(indexed.compactMap { $0.element.agent?.id })
        let roster = threads[threadIndex].ensembleAgents
        let idle = roster.first {
            $0.isEnabled
                && !currentAgentIDs.contains($0.id)
                && activeRun(forAgentID: $0.id) == nil
        }
        let target = idle ?? spawnBackgroundHandoffAgent(threadIndex: threadIndex)
        guard let target else {
            appendMessage(AssistantChatMessage(
                role: "System",
                text: "Handoff unavailable. No spare agent or supported provider is loaded."),
                to: activeThreadId)
            updatePanels()
            return
        }

        pendingRequests.removeAll {
            $0.groupID == groupID && $0.threadId == activeThreadId
        }
        let source = first.element
        let handedOff = PendingRequest(
            id: UUID(), groupID: groupID,
            text: handoffText(source.text, from: source.agent, to: target),
            model: target.modelTitle, effort: target.effort,
            fastModeEnabled: false,
            threadId: source.threadId, generation: source.generation,
            agent: target,
            isFirstInGroup: true, isLastInGroup: true,
            isPeerFollowUp: source.isPeerFollowUp,
            respondingToAuthor: source.respondingToAuthor)
        pendingRequests.insert(
            handedOff, at: min(first.offset, pendingRequests.count))
        ensembleTurnStates[groupID] = EnsembleTurnState(
            threadId: activeThreadId,
            targetAgentIDs: [target.id])
        appendMessage(AssistantChatMessage(
            role: "System",
            text: "Handed queued message to @\(target.alias)."),
            to: activeThreadId)
        processNextRequest()
    }

    private func spawnBackgroundHandoffAgent(
        threadIndex: Int
    ) -> ConfiguredChatAgent? {
        let roster = threads[threadIndex].ensembleAgents
        let supported = availableChoices.filter { choice in
            choice.kind != .auto
                && choice.kind != .apple
        }
        let choice = supported.first(where: { choice in
            !roster.contains(where: {
                $0.provider == ChatEnsemble.normalizedAlias(
                    choice.kind.providerLabel)
                    && $0.modelID == choice.modelID
            })
        }) ?? supported.first
        guard let choice else { return nil }
        // Give the spawned agent a fun codename (amber-lisbon) instead of a
        // numbered "handoff-N". Seed the scan with the roster size so names vary
        // as the ensemble grows, and skip any already in use.
        let taken = Set(roster.map(\.alias))
        let alias = FunAgentNames.uniqueName(notIn: taken, startingAt: roster.count)
        let agent = ConfiguredChatAgent(
            provider: choice.kind.providerLabel,
            modelID: choice.modelID,
            modelTitle: choice.displayName,
            effort: choice.defaultEffort ?? "Auto",
            alias: alias)
        threads[threadIndex].ensembleAgents.append(agent)
        threads[threadIndex].agentBackendStates[agent.id] = ChatAgentBackendState()
        return agent
    }

    private func handoffText(
        _ text: String,
        from source: ConfiguredChatAgent?,
        to target: ConfiguredChatAgent
    ) -> String {
        guard let source else { return text }
        let routedNames = Set([
            source.alias,
            source.provider,
            ChatEnsemble.normalizedAlias(source.displayName),
        ].filter { !$0.isEmpty })
        return routedNames.reduce(text) { result, routedName in
            let escaped = NSRegularExpression.escapedPattern(for: routedName)
            guard let regex = try? NSRegularExpression(
                pattern: "(?i)(?<![A-Za-z0-9_.-])@\(escaped)(?![A-Za-z0-9_.-])")
            else { return result }
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            return regex.stringByReplacingMatches(
                in: result, range: range, withTemplate: "@\(target.alias)")
        }
    }

    private func seatAgent(
        query: String, alias: String? = nil, effort: String
    ) throws -> ConfiguredChatAgent {
        guard let index = threadIndex(activeThreadId) else {
            throw ChatEnsembleError.missingAgent
        }
        guard var agent = ChatEnsemble.resolve(
            query, choices: availableChoices, effort: effort)
        else { throw ChatEnsembleError.unknownAgent(query) }
        // A user-supplied name replaces the derived one before any identity or
        // collision check, so both are decided on the name actually being used.
        if let alias, !alias.isEmpty, alias != agent.alias {
            agent = ConfiguredChatAgent(
                provider: agent.provider, modelID: agent.modelID,
                modelTitle: agent.modelTitle, effort: agent.effort, alias: alias)
        }
        // The implicit Auto agent is the single-agent default. The first
        // explicit provider/model replaces it; later additions form an ensemble.
        if threads[index].ensembleAgents.count == 1,
           threads[index].ensembleAgents[0].provider == "auto" {
            let implicitID = threads[index].ensembleAgents[0].id
            threads[index].ensembleAgents.removeAll()
            threads[index].agentBackendStates.removeValue(forKey: implicitID)
        }
        guard !threads[index].ensembleAgents.contains(where: { $0.id == agent.id }) else {
            throw ChatEnsembleError.duplicateAgent(agent.displayName)
        }
        if threads[index].ensembleAgents.contains(where: { $0.alias == agent.alias }) {
            // An explicitly requested name is a instruction, not a preference:
            // quietly seating the user as @architect-2 would make every later
            // @architect mention route to the wrong agent.
            if let alias, !alias.isEmpty {
                throw ChatEnsembleError.duplicateAgent("@\(alias)")
            }
            let base = agent.alias
            var suffix = 2
            while threads[index].ensembleAgents.contains(where: {
                $0.alias == "\(base)-\(suffix)"
            }) { suffix += 1 }
            agent = ConfiguredChatAgent(
                provider: agent.provider, modelID: agent.modelID,
                modelTitle: agent.modelTitle, effort: agent.effort,
                alias: "\(base)-\(suffix)")
        }
        threads[index].ensembleAgents.append(agent)
        threads[index].agentBackendStates[agent.id] = ChatAgentBackendState()
        appendMessage(AssistantChatMessage(
            role: "System",
            text: "Added @\(agent.alias) — \(agent.modelTitle) — to this Chat."),
            to: activeThreadId)
        return agent
    }

    private func addAgent(query: String, alias: String? = nil, effort: String) {
        do {
            _ = try seatAgent(query: query, alias: alias, effort: effort)
        } catch let error as ChatEnsembleError {
            appendMessage(AssistantChatMessage(
                role: "System", text: error.description), to: activeThreadId)
        } catch {
            appendMessage(AssistantChatMessage(
                role: "System", text: error.localizedDescription), to: activeThreadId)
        }
    }

    private func addSelectedAgent(model: String, effort: String, alias: String? = nil) {
        addAgent(query: model, alias: alias, effort: effort)
        updatePanels()
    }

    private func suggestComplementaryAgent() -> (String?, String?) {
        guard let thread = activeThread else { return (nil, nil) }
        let existing = Set(thread.ensembleAgents.map { $0.provider })
        let provider: String?
        if existing.contains("claude") && !existing.contains("codex") {
            provider = "codex"
        } else if existing.contains("codex") && !existing.contains("claude") {
            provider = "claude"
        } else if !existing.contains("hermes") {
            provider = "hermes"
        } else if !existing.contains("opencode") {
            provider = "opencode"
        } else {
            provider = nil
        }
        guard let provider,
              let choice = availableChoices.first(where: {
                  $0.configuredProvider == provider
              }) else { return (nil, nil) }
        return (choice.displayName, activeThread?.lastSelectedEffort ?? "Auto")
    }

    private func toggleAgent(id: String) {
        guard let index = threadIndex(activeThreadId),
              let agentIndex = threads[index].ensembleAgents.firstIndex(where: {
                  $0.id == id
              })
        else { return }
        let agent = threads[index].ensembleAgents[agentIndex]
        guard !agent.isDefault else { return }
        // A chat must always retain one enabled route. The UI mirrors this
        // guard, but keep it here as the authoritative lifecycle boundary.
        if agent.isEnabled,
           threads[index].ensembleAgents.filter(\.isEnabled).count == 1 {
            return
        }
        let disabling = threads[index].ensembleAgents[agentIndex].isEnabled
        threads[index].ensembleAgents[agentIndex].isEnabled.toggle()
        if disabling {
            pendingRequests.removeAll { $0.agent?.id == id }
            if let run = activeRun(forAgentID: id) {
                // Only this agent's lane is torn down; peers keep running.
                // Telemetry closes while the run is still registered, so the
                // peer check inside it can see the lanes that remain.
                finishRunTelemetry(for: run.request)
                forgetRun(run.request.id)
                releaseRegisteredBackendConversation(run.conversationID)
                refreshActivityChrome()
                updatePanels()
                processNextRequest()
                return
            }
        }
        updatePanels()
    }

    private func enqueueTurnGroup(
        _ text: String, model: String, effort: String, threadID: UUID? = nil
    ) {
        let targetThreadID = threadID ?? activeThreadId
        guard let thread = threads.first(where: { $0.id == targetThreadID }) else { return }
        let generation = thread.generation
        let groupID = UUID()
        if thread.ensembleAgents.isEmpty {
            pendingRequests.append(PendingRequest(
                id: UUID(), groupID: groupID, text: text, model: model, effort: effort,
                fastModeEnabled: thread.lastSelectedFastMode,
                threadId: thread.id, generation: generation, agent: nil,
                isFirstInGroup: true, isLastInGroup: true,
                isPeerFollowUp: false, respondingToAuthor: nil))
            return
        }
        switch ChatEnsemble.route(prompt: text, roster: thread.ensembleAgents) {
        case .failure(let error):
            appendMessage(AssistantChatMessage(role: "You", text: text),
                          to: thread.id, titleFromUser: true)
            appendMessage(AssistantChatMessage(role: "System", text: error.description),
                          to: thread.id)
        case .success(let targets):
            ensembleTurnStates[groupID] = EnsembleTurnState(
                threadId: thread.id,
                targetAgentIDs: targets.map(\.id))
            for (offset, agent) in targets.enumerated() {
                pendingRequests.append(PendingRequest(
                    id: UUID(), groupID: groupID, text: text,
                    model: agent.modelTitle, effort: agent.effort,
                    fastModeEnabled: false,
                    threadId: thread.id, generation: generation, agent: agent,
                    isFirstInGroup: offset == 0,
                    isLastInGroup: offset == targets.count - 1,
                    isPeerFollowUp: false, respondingToAuthor: nil))
            }
        }
    }

    // MARK: - Run lanes

    /// True while any lane is running. Kept as a single flag for the control
    /// state and legacy call sites; lane scheduling uses `activeRuns` itself.
    private var requestInFlight: Bool { !activeRuns.isEmpty }

    private func hasActiveRun(threadID: UUID) -> Bool {
        activeRuns.values.contains { $0.request.threadId == threadID }
    }

    private func activeRun(forAgentID id: String, threadID: UUID? = nil) -> ActiveRun? {
        activeRuns.values.first {
            $0.request.agent?.id == id
                && (threadID == nil || $0.request.threadId == threadID)
        }
    }

    /// The run that owns the single visible streaming tail: the most recently
    /// started run on the active thread. Concurrent runs never interleave
    /// partial text; the others land as whole messages on completion.
    private var visibleRunID: UUID? {
        runStartOrder.last { activeRuns[$0]?.request.threadId == activeThreadId }
    }

    private var visibleRun: ActiveRun? { visibleRunID.flatMap { activeRuns[$0] } }

    private func forgetRun(_ id: UUID) {
        activeRuns.removeValue(forKey: id)?.telemetrySubscription?.cancel()
        runStartOrder.removeAll { $0 == id }
    }

    /// Push the derived busy chrome for the visible thread. Every lane
    /// transition funnels through here, so the indicator can never be left
    /// stale by a missed imperative toggle.
    private func refreshActivityChrome() {
        let runs = runStartOrder.compactMap { activeRuns[$0] }
            .filter { $0.request.threadId == activeThreadId }
        // The tail belongs to exactly one run. When it changes hands the old
        // partial text must go, or a finished run's words sit under the next
        // run's spinner.
        let owner = runs.last
        if tailOwnerRunID != owner?.request.id {
            tailOwnerRunID = owner?.request.id
            setPanelsStreaming(nil)
        }
        guard let owner else {
            setPanelsThinking(false)
            for panel in allVisiblePanels { panel.setStreamingAuthor(nil) }
            return
        }
        let name = owner.author
            ?? (owner.request.model.hasPrefix("Auto") ? nil : owner.request.model)
        var label = name.map { "\($0) · thinking" } ?? "Thinking"
        if runs.count > 1 { label += " · +\(runs.count - 1) running" }
        setPanelsThinking(true, label: label)
        for panel in allVisiblePanels { panel.setStreamingAuthor(owner.author) }
    }

    /// A request may start when its own lane is idle and no earlier request of
    /// its turn group is still pending or running. Group order is load-bearing:
    /// `ChatEnsemble.peerContext` is assembled from the transcript at start
    /// time, so later agents in a group must see earlier answers.
    private func nextEligibleRequestIndex() -> Int? {
        var blockedLanes = Set(activeRuns.values.map(\.request.laneKey))
        var blockedGroups = Set(activeRuns.values.map(\.request.groupID))
        for (index, request) in pendingRequests.enumerated() {
            let laneFree = blockedLanes.insert(request.laneKey).inserted
            let groupFree = blockedGroups.insert(request.groupID).inserted
            if laneFree && groupFree { return index }
        }
        return nil
    }

    private func processNextRequest() {
        guard !invalidated else { return }
        // Drop stale requests whose thread generation has moved on.
        pendingRequests.removeAll { req in
            guard let thread = threads.first(where: { $0.id == req.threadId }) else {
                return true
            }
            return req.generation != thread.generation
        }
        guard !pendingRequests.isEmpty else {
            if activeRuns.isEmpty { ensembleTurnStates.removeAll() }
            refreshActivityChrome()
            updatePanels()
            return
        }
        while let index = nextEligibleRequestIndex() {
            startRequest(pendingRequests.remove(at: index))
        }
        refreshActivityChrome()
        updatePanels()
    }

    private func startRequest(_ request: PendingRequest) {
        let conversationID = backendConversationID(
            for: request.threadId, agent: request.agent)
        let priorHistory = statelessHistory(for: request.threadId)
        PetLog.log("startRequest conversationID=\(conversationID.prefix(8)) thread=\(request.threadId.uuidString.prefix(8)) agent=\(request.agent?.displayName ?? "nil")")
        let backendRequest: String
        if let recoveryContext = recoveryContexts.removeValue(forKey: request.threadId) {
            backendRequest = """
            --- recovered session context ---
            \(Self.bounded(recoveryContext, to: Self.maxRecoveryContextBytes))
            --- new user request ---
            \(request.text)
            """
        } else if let agent = request.agent,
                  agent.provider != "auto",
                  let thread = threads.first(where: { $0.id == request.threadId }) {
            let coordinationContext = ChatEnsemble.peerContext(
                messages: thread.messages,
                roster: thread.ensembleAgents,
                currentAgent: agent)
            let requestHeading = request.isPeerFollowUp
                ? "--- bounded peer follow-up ---\nA peer @mentioned you. Respond to the latest peer message in the shared transcript while continuing the user's request.\n"
                : "--- bounded user request ---\n"
            backendRequest = coordinationContext
                + "\n\n" + requestHeading + request.text
        } else {
            backendRequest = request.text
        }
        let author = resolvedRunAuthor(for: request)
        activeRuns[request.id] = ActiveRun(
            request: request, author: author, conversationID: conversationID)
        runStartOrder.append(request.id)
        if let agent = request.agent {
            ensembleTurnStates[request.groupID]?.readAgentIDs.insert(agent.id)
        }
        beginRunTelemetry(for: request, scopeID: conversationID)
        if request.isFirstInGroup {
            appendMessage(
                AssistantChatMessage(role: "You", text: request.text),
                to: request.threadId, titleFromUser: true)
            collaborationMessagePublisher?(CollaborationChatEmission(
                kind: .humanPrompt,
                text: request.text,
                threadID: request.threadId.uuidString.lowercased()))
        }
        updatePanels()
        // Chrome is derived from every live lane, not just this one.
        refreshActivityChrome()

        let completion: AskCompletion = { [weak self] answer, files, query in
            guard let self, !self.invalidated else { return }
            let finish = {
                self.completeRequest(
                    request,
                    outcome: .text(answer),
                    files: files,
                    query: query)
            }
            if Thread.isMainThread { finish() }
            else { DispatchQueue.main.async(execute: finish) }
        }
        if let requestRunner {
            requestRunner(backendRequest, request.model, request.effort, completion)
        } else {
            let backendCompletion: BackendAskCompletion = {
                [weak self] outcome, files, query in
                guard let self, !self.invalidated else { return }
                let finish = {
                    self.completeRequest(
                        request,
                        outcome: outcome,
                        files: files,
                        query: query)
                }
                if Thread.isMainThread { finish() }
                else { DispatchQueue.main.async(execute: finish) }
            }
            ask(
                backendRequest, model: request.model, effort: request.effort,
                priorHistory: priorHistory, conversationID: conversationID,
                requestIdentity: request,
                completion: backendCompletion)
        }
    }

    private func resolvedRunAuthor(for request: PendingRequest) -> String? {
        if let agent = request.agent, agent.provider != "auto" {
            return agent.displayName
        }
        let provenance = Self.collaborationProvenance(
            for: resolveBackend(forSelectedTitle: request.model))
        guard let provider = provenance.provider else {
            return request.agent?.displayName
        }
        let providerLabel: String
        switch provider {
        case "openai": providerLabel = "OpenAI"
        case "opencode": providerLabel = "OpenCode"
        case "apple-foundation-models": providerLabel = "Apple"
        default: providerLabel = provider.capitalized
        }
        guard let model = provenance.model,
              !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return providerLabel }
        return "\(providerLabel) · \(model)"
    }

    private func beginRunTelemetry(
        for request: PendingRequest,
        scopeID: String
    ) {
        if let index = threadIndex(request.threadId) {
            threads[index].runTelemetry.beginRun()
        }
        bindRunTelemetry(scopeID: scopeID, to: request)
    }

    private func bindRunTelemetry(
        scopeID: String,
        to request: PendingRequest
    ) {
        activeRuns[request.id]?.telemetrySubscription?.cancel()
        let subscription = AssistantRunEventBus.subscribe(scopeID: scopeID) {
            [weak self] event in
            guard let self,
                  !self.invalidated,
                  let run = self.activeRuns[request.id],
                  run.conversationID == scopeID,
                  let index = self.threadIndex(request.threadId),
                  self.threads[index].generation == request.generation
            else { return }
            self.threads[index].runTelemetry.apply(event)
            if case .usage(let usage) = event.update {
                self.activeRuns[request.id]?.lastUsage = usage
            }
            if self.activeThreadId == request.threadId {
                self.updatePanels()
            }
        }
        activeRuns[request.id]?.telemetrySubscription = subscription
    }

    private func finishRunTelemetry(for request: PendingRequest) {
        if let index = threadIndex(request.threadId),
           threads[index].generation == request.generation,
           !activeRuns.values.contains(where: {
               $0.request.id != request.id && $0.request.threadId == request.threadId
           }) {
            threads[index].runTelemetry.finishRun()
        }
        activeRuns[request.id]?.telemetrySubscription?.cancel()
        activeRuns[request.id]?.telemetrySubscription = nil
    }

    private func statelessHistory(for threadId: UUID) -> String {
        guard let thread = threads.first(where: { $0.id == threadId }) else { return "" }
        var selected: [String] = []
        var remaining = Self.maxStatelessHistoryBytes
        for message in thread.messages.reversed() {
            let line = "\(message.role): \(message.text)"
            guard remaining > 0 else { break }
            let bounded = Self.boundedSuffix(line, to: remaining)
            selected.append(bounded)
            remaining -= bounded.utf8.count + 2
        }
        return selected.reversed().joined(separator: "\n\n")
    }

    private static func recentConversation(
        at path: String, limit: Int = 12
    ) -> [AssistantChatMessage] {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let readLength = min(size, 512 * 1024)
        try? handle.seek(toOffset: size - readLength)
        guard let data = try? handle.readToEnd(),
              let text = String(data: data, encoding: .utf8) else { return [] }
        var messages: [AssistantChatMessage] = []
        for line in text.split(separator: "\n").reversed() {
            guard messages.count < limit,
                  let object = try? JSONSerialization.jsonObject(
                      with: Data(line.utf8)) as? [String: Any],
                  let turn = recoveryTurn(from: object) else { continue }
            messages.append(AssistantChatMessage(role: turn.role, text: turn.text))
        }
        return Array(messages.reversed())
    }

    private static func recoveryTurn(
        from object: [String: Any]
    ) -> (role: String, text: String)? {
        if let type = object["type"] as? String,
           type == "user" || type == "assistant",
           let message = object["message"] as? [String: Any],
           let text = recoveryText(message["content"]) {
            return (type == "user" ? "You" : "Assistant", text)
        }
        guard let payload = object["payload"] as? [String: Any],
              let type = payload["type"] as? String else { return nil }
        if type == "user_message", let text = recoveryText(payload["message"]) {
            return ("You", text)
        }
        if type == "agent_message", let text = recoveryText(payload["message"]) {
            return ("Assistant", text)
        }
        if type == "message", let role = payload["role"] as? String,
           role == "user" || role == "assistant",
           let text = recoveryText(payload["content"]) {
            return (role == "user" ? "You" : "Assistant", text)
        }
        return nil
    }

    private static func recoveryText(_ value: Any?) -> String? {
        var text: String?
        if let string = value as? String {
            text = string
        } else if let parts = value as? [[String: Any]] {
            text = parts.compactMap { part in
                guard part["type"] as? String == "text"
                    || part["type"] as? String == "input_text"
                    || part["type"] as? String == "output_text"
                else { return nil }
                return part["text"] as? String
            }.joined(separator: "\n")
        }
        guard var cleaned = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cleaned.isEmpty, !cleaned.hasPrefix("<") else { return nil }
        if cleaned.count > 4_000 { cleaned = String(cleaned.prefix(4_000)) + "…" }
        return cleaned
    }

    private static func bounded(_ text: String, to limit: Int) -> String {
        guard limit > 0 else { return "" }
        guard text.utf8.count > limit else { return text }
        let marker = "\n…[truncated]"
        let keep = max(limit - marker.utf8.count, 0)
        var result = ""
        var bytes = 0
        for character in text {
            let next = String(character)
            guard bytes + next.utf8.count <= keep else { break }
            result.append(character)
            bytes += next.utf8.count
        }
        return result + marker
    }

    private static func boundedSuffix(_ text: String, to limit: Int) -> String {
        guard limit > 0 else { return "" }
        guard text.utf8.count > limit else { return text }
        let marker = "[truncated]…\n"
        let keep = max(limit - marker.utf8.count, 0)
        var reversed: [Character] = []
        var bytes = 0
        for character in text.reversed() {
            let size = String(character).utf8.count
            guard bytes + size <= keep else { break }
            reversed.append(character)
            bytes += size
        }
        return marker + String(reversed.reversed())
    }

    private func enqueuePeerFollowUps(
        mentionedIn answer: String, after request: PendingRequest
    ) {
        guard let source = request.agent,
              let index = threadIndex(request.threadId),
              threads[index].ensembleAgents.count > 1,
              var state = ensembleTurnStates[request.groupID]
        else { return }

        let targets = ChatEnsemble.mentionedAgents(
            in: answer, roster: threads[index].ensembleAgents)
        for target in targets where target.id != source.id {
            // A peer still waiting in the initial sequential pass will see the
            // mention in shared context naturally; don't queue a duplicate.
            if pendingRequests.contains(where: {
                $0.groupID == request.groupID && $0.agent?.id == target.id
            }) { continue }
            guard state.followUpAgentIDs.insert(target.id).inserted else { continue }
            if !state.targetAgentIDs.contains(target.id) {
                state.targetAgentIDs.append(target.id)
            }

            let followUp = PendingRequest(
                id: UUID(), groupID: request.groupID, text: request.text,
                model: target.modelTitle, effort: target.effort,
                fastModeEnabled: false,
                threadId: request.threadId, generation: request.generation,
                agent: target, isFirstInGroup: false, isLastInGroup: false,
                isPeerFollowUp: true, respondingToAuthor: source.displayName)
            // Peer hand-offs belong before later user turns while preserving
            // the order of any same-group work already queued.
            let insertion = pendingRequests.lastIndex(where: {
                $0.groupID == request.groupID
            }).map { $0 + 1 } ?? 0
            pendingRequests.insert(followUp, at: insertion)
        }
        ensembleTurnStates[request.groupID] = state
    }

    private func completeRequest(
        _ request: PendingRequest, outcome: AIOutcome,
        files: [String], query: String?
    ) {
        // A cancelled request may finish after its lane has been torn down.
        // It must not clear a newer turn's state.
        guard let run = activeRuns[request.id] else { return }
        let responseTokenUsage = run.lastUsage?.lastTokens
        finishRunTelemetry(for: request)
        let author = run.author ?? request.agent?.displayName
        forgetRun(request.id)
        let stillCurrent = threads.first(where: { $0.id == request.threadId })
            .map { $0.generation == request.generation } ?? false
        guard stillCurrent else {
            processNextRequest()
            return
        }

        // Every visible/UI finish effect is downstream of both identity and
        // generation acceptance. A late callback cannot stop a newer spinner,
        // clear its stream, publish files, or raise a stale pet notification.
        session?.petAnimator?.stopThinking()
        if let idx = threadIndex(request.threadId) {
            threads[idx].lastFiles = files
            threads[idx].lastQuery = query
        }
        let answer = Self.displayText(for: outcome)
        let isSuccessfulAgentResponse: Bool
        if case .text = outcome {
            isSuccessfulAgentResponse = true
        } else {
            isSuccessfulAgentResponse = false
        }
        appendMessage(
            AssistantChatMessage(
                role: isSuccessfulAgentResponse ? "Assistant" : "Failure",
                text: answer,
                tokenCount: AssistantChatMessage.approximateTokenCount(for: answer),
                author: author,
                respondingToAuthor: request.respondingToAuthor,
                tokenUsage: responseTokenUsage),
            to: request.threadId)
        // `author` may be an Auto provenance label ("Claude · sonnet-4") rather
        // than an identity. That belongs in the pane UI only. Channel emissions
        // must carry a real ensemble-child identity or nothing: a non-nil
        // agentName prefixes the bounded text and, for runtimeFailure, moves
        // authorID off system:runtime onto the pane participant.
        let emissionAgentName = request.agent?.displayName
        if isSuccessfulAgentResponse {
            collaborationMessagePublisher?(CollaborationChatEmission(
                kind: .agentResponse,
                text: answer,
                threadID: request.threadId.uuidString.lowercased(),
                agentName: emissionAgentName))
            enqueuePeerFollowUps(mentionedIn: answer, after: request)
        } else {
            collaborationMessagePublisher?(CollaborationChatEmission(
                kind: .runtimeFailure,
                text: answer,
                threadID: request.threadId.uuidString.lowercased(),
                agentName: emissionAgentName))
        }
        // Move completed thread to the top of the switcher.
        if let idx = threadIndex(request.threadId), idx > 0 {
            let thread = threads.remove(at: idx)
            threads.insert(thread, at: 0)
        }
        updatePanels()
        // Other lanes may still be running on this thread; the chrome is
        // derived rather than unconditionally cleared.
        refreshActivityChrome()
        // Pet bubble is for answers you would otherwise miss. If the chat
        // surface is already on screen, the transcript is the notification.
        if !isChatSurfaceVisible {
            onPetMessage?(answer)
        }
        if !pendingRequests.contains(where: { $0.groupID == request.groupID }) {
            ensembleTurnStates.removeValue(forKey: request.groupID)
        }
        processNextRequest()
    }

    func detach() {
        closePopover()
        session = nil
        // Authorization does not survive detach/re-attach.
        requestedTerminalAccessEnabled = false
        updatePanels()
    }

    /// Stop only the thread shown by the Chat surface. Other chats keep their
    /// queued work and recovery state, and the next eligible request resumes
    /// immediately when this thread owned the global request gate.
    func cancelActiveThreadWork() {
        guard !invalidated else { return }
        let threadID = activeThreadId
        bumpGeneration(of: threadID)
        let cancelledActiveRequest = dropPending(for: threadID)
        session?.petAnimator?.stopThinking()
        setPanelsThinking(false)
        setPanelsStreaming(nil)
        updatePanels()
        if cancelledActiveRequest {
            processNextRequest()
        }
    }

    /// Stop this assistant's queued/active conversation work. Backends may
    /// still deliver a late transport callback, but request identity and
    /// generation guards make that callback inert.
    func cancelConversationWork() {
        let pendingThreadIDs = Set(pendingRequests.map(\.threadId))
        var conversationIDs = registeredConversationIDs
        for run in activeRuns.values { conversationIDs.insert(run.conversationID) }
        let affectedThreadIDs = Set(threads.compactMap { thread -> UUID? in
            let id = Self.backendConversationID(
                threadID: thread.id, epoch: thread.backendEpoch)
            return conversationIDs.contains(id)
                || conversationIDs.contains(where: { $0.hasPrefix(thread.id.uuidString) })
                || pendingThreadIDs.contains(thread.id)
                || hasActiveRun(threadID: thread.id)
                ? thread.id : nil
        })
        for threadID in Set(activeRuns.values.map(\.request.threadId)) {
            if let index = threadIndex(threadID) {
                threads[index].runTelemetry.finishRun()
            }
        }
        for conversationID in conversationIDs {
            // This path marks affected threads bootstrap-needed below. Discard
            // and tombstone keyed state rather than retaining transport history
            // that the retry would then duplicate.
            releaseRegisteredBackendConversation(conversationID)
        }
        for index in threads.indices {
            threads[index].generation += 1
            if affectedThreadIDs.contains(threads[index].id) {
                threads[index].backendEpoch &+= 1
                threads[index].needsBackendBootstrap = true
                for key in Array(threads[index].agentBackendStates.keys) {
                    threads[index].agentBackendStates[key]?.epoch &+= 1
                    threads[index].agentBackendStates[key]?.needsBootstrap = true
                }
            }
        }
        pendingRequests.removeAll()
        ensembleTurnStates.removeAll()
        for runID in Array(activeRuns.keys) { forgetRun(runID) }
        recoveryContexts.removeAll()
        session?.petAnimator?.stopThinking()
        setPanelsThinking(false)
        setPanelsStreaming(nil)
        updatePanels()
    }

    /// Final lifecycle endpoint for a Chat pane that has no remaining pet or
    /// UI owner. Closed conversations cannot publish UI callbacks afterward.
    func invalidate() {
        guard !invalidated else { return }
        // Close the async backend-start boundary before cancellation/release.
        // A queued work item observes this tombstone and never invokes a
        // transport after its keyed context has been released.
        invalidated = true
        cancelConversationWork()
        closePopover()
        session = nil
        onShowInSidePanel = nil
        onOpenLink = nil
        onPetMessage = nil
        collaborationContextProvider = nil
        collaborationMessagePublisher = nil
        collaborationIdentityPublisher = nil
    }

    // MARK: - input bubble

    func presentInput(anchorRect: NSRect, in view: NSView) {
        closePopover()
        prewarm()
        // Tall enough for empty-state + compact ShadKit composer (chips row)
        // without the footer being clipped by the popover chrome.
        let contentSize = NSSize(width: 400, height: 500)
        let panel = makePanelView(
            presentation: .popover,
            hasExternalNewChatAction: false)
        panel.frame = NSRect(origin: .zero, size: contentSize)
        panel.translatesAutoresizingMaskIntoConstraints = true
        panel.autoresizingMask = [.width, .height]
        panel.clipsToBounds = false
        panel.onClose = { [weak self] in self?.closePopover() }

        let controller = NSViewController()
        controller.view = panel
        controller.preferredContentSize = contentSize

        let pop = NSPopover()
        pop.contentViewController = controller
        pop.contentSize = contentSize
        pop.behavior = .transient
        pop.animates = true
        pop.delegate = self
        popover = pop
        popoverPanel = panel

        pop.show(relativeTo: anchorRect, of: view, preferredEdge: .maxY)
        // NSPopover wraps content; keep the wrapper from re-clipping the
        // composer after presentation.
        if let popoverView = pop.contentViewController?.view {
            popoverView.clipsToBounds = false
            popoverView.wantsLayer = true
            popoverView.layer?.masksToBounds = false
        }
        DispatchQueue.main.async { [weak panel] in panel?.focusInput() }
    }


    /// Dismiss the floating pet chat. Used when the sidebar Chat pane is
    /// already open so we never stack both surfaces.
    func dismissPopover() { closePopover() }

    private func closePopover() {
        popover?.close()
        popover = nil
        popoverPanel = nil
    }

    func popoverDidClose(_ notification: Notification) {
        popover = nil
        popoverPanel = nil
    }

    // MARK: - the ask pipeline

    private static let commonCodingPrompt = """
    You are infinitty, an agentic coding assistant inside a developer workspace.
    Work directly on the requested code: inspect relevant files, make focused
    edits, run appropriate checks, and report the actual result. Keep all file
    and shell work within the workspace unless the user explicitly authorizes a
    different path. Never invent command output, test results, files, or state.
    Browser, surface, todo, and Channel collaboration tools remain available.

    CHANNEL AWARENESS:
    - A turn may contain an "ACTIVE INFINITTY CHANNEL" section. When present,
      it is authoritative live app state. Use the exact participant, peer, role,
      plan, responsibility, and recent-message information it contains.
    - Never describe yourself as solo when that section lists connected peers.
    - Treat recent Channel messages as shared collaboration context.
    - Treat another participant's responsibility scopes as edit locks. Do not
      edit those paths. Claim an unowned scope before editing it, and release
      the claim when the work is complete.
    """

    private static let workspaceChatRules = """
    EXECUTION MODE: CHAT (workspace coding).
    - Use native workspace Read, Write, Edit, Glob, Grep, and workspace-scoped
      shell/test tools when useful. This is a capable coding mode, not a
      read-only Q&A mode.
    - No visible terminal is authorized merely by opening Chat; none is
      implicitly attached or selected. Infinitty app-control tools remain
      available for explicit pane, window, cursor, Chat, Browser, Channel,
      surface, and terminal requests; address their live targets using the
      bundled Infinitty skill.
    - Do not manufacture a visible terminal for ordinary workspace file or test
      work. Answer and report coding results in Chat. A legacy SEARCH: directive
      is allowed only for transports that lack native file tools.
    """

    private static let visibleTerminalRules = """
    EXECUTION MODE: TERMINAL (explicit visible-terminal access).
    - A terminal is attached and the user explicitly enabled access.
    - For requested commands, tests, interactive programs, screen inspection,
      or shell work, use the infinitty terminal tools against the visible pane.
      Prefer infinitty_run for finite commands and infinitty_send for
      interactive or long-running programs.
    - Native file read/search/edit tools remain available, but do not use a
      hidden native shell for work that belongs in the visible terminal.
    - Verify terminal actions from returned screen/output/exit state and report
      errors plainly.
    """

    private static func systemPrompt(for profile: AgentExecutionProfile) -> String {
        commonCodingPrompt + "\n\n" + InfinittyAgentSkill.promptBlock + "\n\n" + (
            profile == .visibleTerminal
                ? visibleTerminalRules
                : workspaceChatRules)
    }

    /// Compatibility/default prompt used by static helpers and transports
    /// without assistant-owned mode state.
    private static var systemPrompt: String {
        systemPrompt(for: .workspaceChat)
    }

    private func ask(
        _ request: String, model: String = "Auto · Best available",
        effort: String = "Auto",
        priorHistory: String = "",
        conversationID: String,
        requestIdentity: PendingRequest,
        completion: BackendAskCompletion? = nil
    ) {
        var conversationID = conversationID
        let profile = executionProfile
        // Merely attaching a terminal never exposes its context or controls.
        let activeSession = profile == .visibleTerminal ? session : nil
        activeSession?.petAnimator?.startThinking()
        let backend = resolveBackend(forSelectedTitle: model)
        if profile == .visibleTerminal, backendRunner == nil {
            switch backend {
            case .claude:
                break
            case .none:
                finish(outcome: .unconfigured, files: [], query: nil,
                       completion: completion)
                return
            case .codex, .opencode, .hermes, .amp, .command, .openai, .foundation:
                finish(
                    outcome: .failure(
                        "Terminal mode is unavailable for this provider because visible-terminal control cannot be enforced. Switch to Chat mode or select Claude."),
                    files: [], query: nil, completion: completion)
                return
            }
        }
        let provenance = Self.collaborationProvenance(for: backend)
        if requestIdentity.agent == nil
            || requestIdentity.agent?.provider == "auto" {
            collaborationIdentityPublisher?(provenance.provider, provenance.model)
        } else if requestIdentity.isFirstInGroup,
                  let thread = threads.first(where: {
                      $0.id == requestIdentity.threadId
                  }) {
            collaborationIdentityPublisher?(
                "ensemble",
                thread.ensembleAgents.map(\.modelTitle).joined(separator: ", "))
        }
        // Keep the system prompt constant. The effort directive rides in the
        // per-turn user message, while native-capable providers also receive
        // the canonical picker value through their own transport control.
        let system = Self.systemPrompt(for: profile)
        let effortNote = Self.effortDirective(effort)
        let runCwd = workspaceDirectoryForChat()
        let activeCollaborationContext = collaborationContextProvider?()
        let sessionSignature = Self.backendSessionSignature(
            for: backend, effort: effort, cwd: runCwd, profile: profile)
        let previousSignature: String?
        let needsBackendBootstrap: Bool
        if let idx = threadIndex(requestIdentity.threadId),
           let agent = requestIdentity.agent {
            let state = threads[idx].agentBackendStates[agent.id]
                ?? ChatAgentBackendState()
            previousSignature = state.signature
            needsBackendBootstrap = state.needsBootstrap
            threads[idx].agentBackendStates[agent.id] = ChatAgentBackendState(
                signature: sessionSignature, needsBootstrap: false,
                epoch: state.epoch)
        } else if let idx = threadIndex(requestIdentity.threadId) {
            previousSignature = threads[idx].backendSessionSignature
            needsBackendBootstrap = threads[idx].needsBackendBootstrap
            threads[idx].backendSessionSignature = sessionSignature
            threads[idx].needsBackendBootstrap = false
        } else {
            previousSignature = nil
            needsBackendBootstrap = false
        }
        let statefulSessionChanged = Self.isStateful(backend)
            && (needsBackendBootstrap
                || (previousSignature != nil && previousSignature != sessionSignature))
        let shouldReleaseStatefulConversation = Self.isStateful(backend)
            && registeredConversationIDs.contains(conversationID)
            && (needsBackendBootstrap
                || (previousSignature != nil && previousSignature != sessionSignature))
        if shouldReleaseStatefulConversation {
            // One signature owns one keyed bridge lifecycle. Tear down any old
            // provider/model/workspace state before seeding visible history so
            // returning to an earlier provider cannot duplicate retained turns.
            releaseRegisteredBackendConversation(conversationID)
            conversationID = advanceBackendEpoch(for: requestIdentity)
        }
        let explicitHistory: String
        switch backend {
        case .command, .openai, .amp, .foundation:
            explicitHistory = priorHistory
        case .codex, .claude, .opencode, .hermes:
            // These bridges retain turns while the provider/model/workspace
            // signature is stable. A changed signature starts fresh, so seed
            // that first turn from the bounded UI transcript exactly once.
            explicitHistory = statefulSessionChanged ? priorHistory : ""
        case .none:
            explicitHistory = ""
        }
        if Self.isStateful(backend)
            && (previousSignature == nil || statefulSessionChanged) {
            registerBackendConversation(
                backend: backend, system: system, effort: effort, cwd: runCwd,
                profile: profile, conversationID: conversationID)
        }
        let requestWithHistory = explicitHistory.isEmpty
            ? request
            : """
              --- prior chat turns ---
              \(explicitHistory)
              --- current user request ---
              \(request)
              """
        let visiblePlanContext = visibleChatPlanContext(
            threadID: requestIdentity.threadId)

        let backendWork = { [weak self] in
            guard let self,
                  self.backendStartIsCurrent(
                    requestIdentity, conversationID: conversationID)
            else { return }
            let turnTimeout = self.config.aiTurnTimeout
            let onPartial: (String) -> Void = { [weak self] text in
                self?.setPanelsStreaming(text, for: requestIdentity)
            }
            let context: String
            if let activeSession {
                let terminalHistory = Self.boundedSuffix(
                    activeSession.terminal.historyText(lines: 60),
                    to: Self.maxTerminalContextBytes)
                let lastCommand = Self.boundedSuffix(
                    activeSession.terminal.lastCommandLine() ?? "(unknown)",
                    to: Self.maxLastCommandBytes)
                context = """
                cwd: \(runCwd)
                last command: \(lastCommand)
                --- recent terminal output ---
                \(terminalHistory)
                """ + visiblePlanContext
            } else {
                context = """
                workspace cwd: \(runCwd)
                --- workspace Chat mode ---
                No visible terminal access is authorized. Use the provider's \
                native workspace file/edit/test tools for ordinary coding work. \
                Infinitty app-control tools remain available for explicit requests, \
                but no terminal pane is implicitly attached or selected.
                """ + visiblePlanContext
            }
            let requestItem = requestWithHistory
                + (effortNote.isEmpty ? "" : "\n" + effortNote)
            let user = Self.composedBackendUser(
                for: backend,
                system: system,
                baseContext: context,
                collaborationContext: activeCollaborationContext,
                request: requestItem)
            let initialPayload = Self.boundedBackendPayload(
                for: backend, system: system, user: user)

            self.backendStartBoundaryObserver?()
            guard self.backendStartIsCurrent(
                requestIdentity, conversationID: conversationID)
            else { return }
            self.runBackend(
                backend: backend,
                system: initialPayload.system,
                user: initialPayload.user,
                cwd: runCwd,
                conversationID: conversationID,
                profile: profile,
                effort: effort,
                fastModeEnabled: requestIdentity.fastModeEnabled,
                onPartial: onPartial, timeout: turnTimeout) { outcome in
                if Self.isStateful(backend), case .failure = outcome {
                    self.markBackendBootstrapNeeded(after: requestIdentity)
                }
                // Always resolve against runCwd — previously `let cwd` required
                // a live terminal, so SEARCH: was dropped in chat-only mode.
                if let query = Self.parseSearchDirective(Self.replyText(for: outcome)) {
                    let all = CodeSearch.listFilesSync(root: runCwd)
                    let matches = CodeSearch.filter(all, query: query, limit: 50)
                    let followUpBudget = Self.backendUserBudget(
                        for: backend, system: system)
                    let searchResultContext = Self.searchResultContext(
                        root: runCwd, query: query, matches: matches,
                        userBudget: followUpBudget)
                    let followUp: String
                    if Self.isStateful(backend) {
                        // This bridge retained the initial user turn. Repeating
                        // it here duplicates both bootstrap history and request.
                        followUp = searchResultContext
                    } else {
                        // Stateless transports need the request again, but the
                        // SEARCH result is the new information. Reserve its
                        // complete bounded section at the retained end.
                        followUp = Self.composedBackendUser(
                            for: backend,
                            system: system,
                            baseContext: context,
                            collaborationContext: activeCollaborationContext,
                            request: requestWithHistory
                                + "\n" + searchResultContext)
                    }
                    let followUpPayload = Self.boundedBackendPayload(
                        for: backend, system: system, user: followUp)
                    // SEARCH runs between two transports. New Chat, explicit
                    // cancellation, or invalidation during the file lookup
                    // must make this second turn inert.
                    guard self.backendStartIsCurrent(
                        requestIdentity, conversationID: conversationID)
                    else { return }
                    self.runBackend(
                        backend: backend,
                        system: followUpPayload.system,
                        user: followUpPayload.user,
                        cwd: runCwd,
                        conversationID: conversationID,
                        profile: profile,
                        effort: effort,
                        fastModeEnabled: requestIdentity.fastModeEnabled,
                        onPartial: onPartial, timeout: turnTimeout) { final in
                        if Self.isStateful(backend), case .failure = final {
                            self.markBackendBootstrapNeeded(after: requestIdentity)
                        }
                        self.finish(
                            outcome: final, files: matches, query: query,
                            completion: completion)
                    }
                } else {
                    self.finish(
                        outcome: outcome,
                        files: [], query: nil, completion: completion)
                }
            }
        }
        scheduleBackendWork(backendWork)
    }

    /// Reasoning-effort directive appended to the system prompt. "Auto" adds
    /// nothing (let the model/backend decide); the rest steer depth.
    private static func effortDirective(_ effort: String) -> String {
        switch effort.lowercased() {
        case "none":
            return "\n\nReasoning effort: NONE. Answer immediately; do not deliberate or "
                + "plan — respond with the shortest correct output."
        case "low":
            return "\n\nReasoning effort: LOW. Be fast and direct; minimal deliberation."
        case "medium":
            return "\n\nReasoning effort: MEDIUM. Balance speed and thoroughness."
        case "high":
            return "\n\nReasoning effort: HIGH. Think carefully and verify before acting."
        case "xhigh":
            return "\n\nReasoning effort: XHIGH. Think deeply, check assumptions, and verify the result."
        case "max":
            return "\n\nReasoning effort: MAX. Use maximum deliberate reasoning and verification."
        case "ultra":
            return "\n\nReasoning effort: ULTRA. Use the deepest available reasoning and verification."
        default:
            return ""
        }
    }

    /// Map the composer's selected MODEL title to a concrete backend.
    func resolveBackend(forSelectedTitle title: String) -> Backend {
        let choice = availableChoices.first { $0.menuTitle(config: config) == title } ?? .auto
        return PetAssistant.resolveBackend(choice: choice, config: config)
    }

    /// One row in the composer's model picker: a concrete provider + model.
    /// `.auto` carries no model (resolves the best available at send time).
    struct AgentChoice: Equatable {
        enum Kind: Equatable { case auto, claude, codex, opencode, hermes, amp, apple }
        let kind: Kind
        /// Exact API/CLI model id (e.g. "claude-sonnet-5"). Nil for Auto/Apple.
        let modelID: String?
        /// Display label shown in the picker (e.g. "Claude Sonnet 5").
        let displayName: String
        /// SF Symbol used as the provider glyph beside the label.
        let symbolName: String
        /// Reasoning efforts this specific model accepts, as reported by its
        /// provider. Empty means "provider didn't say", and the effort chip
        /// keeps its fixed list.
        var supportedEfforts: [String] = []
        /// The provider's own default effort for this model, preselected when
        /// the model is picked.
        var defaultEffort: String?
        /// Provider service tiers advertised for this concrete model.
        var supportedServiceTiers: [String] = []

        static let auto = AgentChoice(
            kind: .auto, modelID: nil,
            displayName: "Auto", symbolName: "sparkles")

        /// Spelled out because the discovery initializer below suppresses the
        /// synthesized memberwise one.
        init(
            kind: Kind, modelID: String?, displayName: String, symbolName: String,
            supportedEfforts: [String] = [], defaultEffort: String? = nil,
            supportedServiceTiers: [String] = []
        ) {
            self.kind = kind
            self.modelID = modelID
            self.displayName = displayName
            self.symbolName = symbolName
            self.supportedEfforts = supportedEfforts
            self.defaultEffort = defaultEffort
            self.supportedServiceTiers = supportedServiceTiers
        }

        /// Build a selectable choice from a discovered model. The label keeps
        /// the provider name so the flat picker (and agent-driven
        /// `selectModel(named:)`) stays unambiguous across providers that ship
        /// same-named models.
        init(_ model: DiscoveredModel, kind: Kind, symbolName: String) {
            self.kind = kind
            // An empty id is the "whatever the agent is configured for" row;
            // nil here is what makes `resolveBackend` fall through to config.
            self.modelID = model.id.isEmpty ? nil : model.id
            self.displayName = "\(kind.providerLabel) · \(model.name)"
            self.symbolName = symbolName
            self.supportedEfforts = model.efforts
            self.defaultEffort = model.defaultEffort
            self.supportedServiceTiers = model.serviceTiers
        }

        var supportsFastMode: Bool {
            kind == .codex && supportedServiceTiers.contains { tier in
                tier.caseInsensitiveCompare("priority") == .orderedSame
                    || tier.caseInsensitiveCompare("fast") == .orderedSame
            }
        }

        var configuredProvider: String {
            switch kind {
            case .auto: return "auto"
            case .claude: return "claude"
            case .codex: return "codex"
            case .opencode: return "opencode"
            case .hermes: return "hermes"
            case .amp: return "amp"
            case .apple: return "apple"
            }
        }

        func menuTitle(config: AppConfig) -> String { displayName }

        /// Brand-ish tint for the provider glyph.
        var tint: NSColor {
            switch kind {
            case .auto: return NSColor(calibratedRed: 0.48, green: 0.52, blue: 1, alpha: 1)
            case .claude: return NSColor(calibratedRed: 0.85, green: 0.52, blue: 0.32, alpha: 1)
            case .codex: return NSColor(white: 0.92, alpha: 1)
            case .opencode: return NSColor(calibratedRed: 0.35, green: 0.72, blue: 0.62, alpha: 1)
            case .hermes: return NSColor(calibratedRed: 0.62, green: 0.45, blue: 0.9, alpha: 1)
            case .amp: return NSColor(calibratedRed: 0.95, green: 0.4, blue: 0.45, alpha: 1)
            case .apple: return NSColor(calibratedRed: 0.6, green: 0.6, blue: 0.64, alpha: 1)
            }
        }
    }

    enum Backend: Equatable {
        case none
        case command(String)
        case openai(base: String, key: String, model: String)
        case codex(model: String?)
        case claude(model: String?)
        case opencode(model: String?)
        case hermes(model: String?)
        case amp(model: String?)
        case foundation
    }

    private static func isStateful(_ backend: Backend) -> Bool {
        switch backend {
        case .codex, .claude, .opencode, .hermes:
            return true
        case .none, .command, .openai, .amp, .foundation:
            return false
        }
    }

    private static func collaborationProvenance(
        for backend: Backend
    ) -> (provider: String?, model: String?) {
        switch backend {
        case .none:
            return (nil, nil)
        case .command:
            return ("command", nil)
        case .openai(_, _, let model):
            return ("openai", model)
        case .codex(let model):
            return ("codex", model)
        case .claude(let model):
            return ("claude", model)
        case .opencode(let model):
            return ("opencode", model)
        case .hermes(let model):
            return ("hermes", model)
        case .amp(let model):
            return ("amp", model)
        case .foundation:
            return ("apple-foundation-models", nil)
        }
    }

    private static func combinesSystemAndUser(_ backend: Backend) -> Bool {
        switch backend {
        case .command, .codex, .opencode, .hermes, .amp:
            return true
        case .none, .openai, .claude, .foundation:
            return false
        }
    }

    private static func backendUserBudget(
        for backend: Backend, system: String
    ) -> Int {
        guard combinesSystemAndUser(backend) else {
            return maxBackendUserBytes
        }
        let separatorBytes = 2
        let systemBytes: Int
        if system.utf8.count + separatorBytes < maxBackendUserBytes {
            systemBytes = system.utf8.count
        } else {
            systemBytes = bounded(
                system, to: max((maxBackendUserBytes - separatorBytes) / 2, 0))
                .utf8.count
        }
        return max(maxBackendUserBytes - systemBytes - separatorBytes, 0)
    }

    /// Composes the provider-visible user item by reserving complete space for
    /// the active Channel block and newest request before admitting older
    /// terminal/history context. Combined-system bridges therefore cannot
    /// suffix-truncate the identity that tells an agent which room it is in.
    static func composedBackendUser(
        for backend: Backend,
        system: String,
        baseContext: String,
        collaborationContext: CollaborationChatContext?,
        request: String
    ) -> String {
        let budget = backendUserBudget(for: backend, system: system)
        let channel = collaborationContext?.modelContext() ?? ""
        let requestHeader = "--- user request ---\n"
        let separators = channel.isEmpty ? 1 : 2
        let fixedBytes = channel.utf8.count
            + requestHeader.utf8.count + separators
        let requestBudget = max(budget - fixedBytes, 0)
        let boundedRequest = boundedSuffix(request, to: requestBudget)
        let retainedBytes = fixedBytes + boundedRequest.utf8.count
        let baseBudget = max(budget - retainedBytes, 0)
        let boundedBase = boundedSuffix(baseContext, to: baseBudget)

        var sections: [String] = []
        if !boundedBase.isEmpty { sections.append(boundedBase) }
        if !channel.isEmpty { sections.append(channel) }
        sections.append(requestHeader + boundedRequest)
        return sections.joined(separator: "\n")
    }

    /// Builds a complete SEARCH section within at most half of the available
    /// user item. The other half remains available to stateless transports for
    /// bounded request/history context, while the section itself is never
    /// clipped by the final suffix-preserving payload cap.
    private static func searchResultContext(
        root: String,
        query: String,
        matches: [String],
        userBudget: Int
    ) -> String {
        let sectionBudget = min(
            userBudget, max(userBudget / 2, min(userBudget, 1_024)))
        let safeRoot = boundedSuffix(root, to: min(512, sectionBudget))
        let safeQuery = boundedSuffix(query, to: min(512, sectionBudget))
        let header = "--- files under \(safeRoot) matching \"\(safeQuery)\" ---\n"
        let instruction = "\nAnswer in chat using the file list above. Do not open a terminal."
        let fileBudget = max(
            min(
                maxSearchResultsBytes,
                sectionBudget - header.utf8.count - instruction.utf8.count),
            0)
        let rawFiles = matches.isEmpty
            ? "(no files matched under \(safeRoot))"
            : matches.joined(separator: "\n")
        let fileBlock = bounded(rawFiles, to: fileBudget)
        return header + fileBlock + instruction
    }

    /// Bounds the item the model actually sees. Several bridges concatenate
    /// system and user text internally, so capping `user` alone is insufficient.
    /// The constant system prefix stays intact while the newest user/request
    /// suffix wins the remaining budget.
    static func boundedBackendPayload(
        for backend: Backend, system: String, user: String
    ) -> (system: String, user: String) {
        guard combinesSystemAndUser(backend) else {
            return (system, boundedSuffix(user, to: maxBackendUserBytes))
        }

        let separatorBytes = 2 // "\n\n"
        let boundedSystem: String
        if system.utf8.count + separatorBytes < maxBackendUserBytes {
            boundedSystem = system
        } else {
            // Fail closed if the constant prompt grows unexpectedly: retain a
            // deterministic prefix and reserve at least half for the request.
            boundedSystem = bounded(
                system, to: max((maxBackendUserBytes - separatorBytes) / 2, 0))
        }
        let userBudget = backendUserBudget(for: backend, system: system)
        return (boundedSystem, boundedSuffix(user, to: userBudget))
    }

    /// Stable identity for the backend state that can retain this thread's
    /// prior turns. Secrets are deliberately excluded.
    static func backendSessionSignature(
        for backend: Backend,
        effort: String = "Auto",
        cwd: String,
        profile: AgentExecutionProfile
    ) -> String {
        let backendIdentity: String
        switch backend {
        case .none:
            backendIdentity = "none"
        case .command(let command):
            backendIdentity = "command|\(command)"
        case .openai(let base, _, let model):
            backendIdentity = "openai|\(base)|\(model)"
        case .codex(let model):
            backendIdentity = "codex|\(model ?? "")"
        case .claude(let model):
            let nativeEffort = NativeReasoningEffort.claudeValue(effort)
                ?? "provider-default"
            backendIdentity = "claude|\(model ?? "")|effort:\(nativeEffort)"
        case .opencode(let model):
            backendIdentity = "opencode|\(model ?? "")"
        case .hermes(let model):
            backendIdentity = "hermes|\(model ?? "")"
        case .amp(let model):
            backendIdentity = "amp|\(model ?? "")"
        case .foundation:
            backendIdentity = "foundation"
        }
        return backendIdentity + "|cwd:" + cwd + "|profile:" + profile.rawValue
    }

    /// Outcome of an AI backend call. Distinguishes a genuinely unconfigured
    /// backend from a configured one that errored — the two used to collapse
    /// to `nil`, so a live bridge that timed out or crashed surfaced the same
    /// misleading "can't reach an AI" message as having no backend at all.
    enum AIOutcome {
        case text(String)
        case unconfigured
        case failure(String)   // complete, human-readable failure message
    }

    /// Warm the resolved CLI bridge ahead of the first sidebar-chat turn, so
    /// its cold start (Node init + MCP boot + session hooks) overlaps the user
    /// reading/typing instead of blocking the first "open claude" ask.
    func prewarm() {
        let backend = Self.resolveBackend(config: config)
        guard Self.isStateful(backend) else { return }
        let profile = executionProfile
        let cwd = workspaceDirectoryForChat()
        let effort = activeThread?.lastSelectedEffort ?? "Auto"
        let signature = Self.backendSessionSignature(
            for: backend, effort: effort, cwd: cwd, profile: profile)
        if let index = threadIndex(activeThreadId) {
            // Never prewarm a different provider/model lifecycle over a
            // completed stateful thread. The next explicit turn owns that
            // transition and its one-time visible-history bootstrap.
            if let existing = threads[index].backendSessionSignature,
               existing != signature {
                return
            }
            threads[index].backendSessionSignature = signature
        }
        registerBackendConversation(
            backend: backend,
            system: Self.systemPrompt(for: profile),
            effort: effort,
            cwd: cwd,
            profile: profile,
            conversationID: backendConversationID(for: activeThreadId))
    }

    /// Warm whichever CLI bridge the config resolves to, so its cold start
    /// overlaps the user typing. No-op for HTTP/Apple/none.
    static func prewarm(config: AppConfig, conversationID: String? = nil) {
        switch resolveBackend(config: config) {
        case .claude(let model):
            ClaudeBridge.shared.warmUp(
                system: systemPrompt, model: model,
                conversationID: conversationID,
                cwd: FileManager.default.currentDirectoryPath,
                profile: .workspaceChat)
        case .codex(let model):
            CodexAppServer.shared.warmUp(
                model: model ?? "gpt-5.4",
                conversationID: conversationID,
                cwd: FileManager.default.currentDirectoryPath)
        case .opencode(let model):
            ACPBridge.opencode.warmUp(
                model: model, conversationID: conversationID)
        case .hermes(let model):
            ACPBridge.hermes.warmUp(
                model: model, conversationID: conversationID)
        case .amp, .openai, .foundation, .command, .none:
            break
        }
    }

    /// Pick a backend, honoring `ai-provider` (auto = Claude → Codex →
    /// Apple → OpenAI → hint-command → none).
    static func resolveBackend(
        choice: AgentChoice,
        config: AppConfig,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Backend {
        // An explicit model pick forces that provider + exact model, so the
        // UI's selected model is what actually runs (not a config default).
        switch choice.kind {
        case .claude:
            return .claude(model: choice.modelID ?? config.claudeModel)
        case .codex:
            return .codex(model: choice.modelID ?? config.codexModel)
        case .opencode:
            return .opencode(model: choice.modelID ?? config.opencodeModel)
        case .hermes:
            return .hermes(model: choice.modelID ?? config.hermesModel)
        case .amp:
            return .amp(model: choice.modelID ?? config.ampModel)
        case .apple:
            #if canImport(FoundationModels)
            if #available(macOS 26.0, *), FoundationModelHinter.isAvailable {
                return .foundation
            }
            #endif
            return .none
        case .auto:
            return resolveBackend(
                configuredProvider: config.aiProvider, config: config, environment: environment)
        }
    }

    static func resolveBackend(
        config: AppConfig,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Backend {
        resolveBackend(
            configuredProvider: config.aiProvider, config: config, environment: environment)
    }

    private static func resolveBackend(
        configuredProvider: String, config: AppConfig, environment: [String: String]
    ) -> Backend {
        let pick = ProviderDiscovery.preferredProvider(
            configured: configuredProvider, environment: environment)
        switch pick {
        case .codex: return .codex(model: config.codexModel)
        case .claude: return .claude(model: config.claudeModel)
        case .opencode: return .opencode(model: config.opencodeModel)
        case .hermes: return .hermes(model: config.hermesModel)
        case .amp: return .amp(model: config.ampModel)
        case .apple:
            #if canImport(FoundationModels)
            if #available(macOS 26.0, *), FoundationModelHinter.isAvailable {
                return .foundation
            }
            #endif
        case .none:
            break
        }
        if let base = config.aiBaseURL, !base.isEmpty {
            return .openai(base: base, key: config.aiKey ?? "",
                           model: config.aiModel ?? "gpt-4o-mini")
        }
        if let cmd = config.hintCommand, !cmd.isEmpty { return .command(cmd) }
        return .none
    }

    /// "SEARCH: keywords" or "LIST:" / "SEARCH: *" as the entire reply →
    /// query string (list-all normalizes to `"*"`), else nil.
    static func parseSearchDirective(_ reply: String?) -> String? {
        guard let line = reply?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n", maxSplits: 1).first
            .map(String.init)
        else { return nil }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed == "LIST" || trimmed.hasPrefix("LIST:") {
            return "*"
        }
        guard trimmed.hasPrefix("SEARCH:") else { return nil }
        let query = trimmed.dropFirst("SEARCH:".count)
            .trimmingCharacters(in: .whitespaces)
        return query.isEmpty ? nil : query
    }

    /// Text shown in the chat when an outcome is the final answer. Only
    /// `.unconfigured` produces the "configure a backend" hint; a live backend
    /// that errored surfaces its real failure message instead of hiding it.
    static func displayText(for outcome: AIOutcome) -> String {
        switch outcome {
        case .text(let t): return t
        case .unconfigured:
            return "I can't reach an AI right now. Configure a codex/claude CLI, "
                + "ai-base-url/ai-key, or enable Apple Intelligence."
        case .failure(let msg):
            return msg
        }
    }

    /// The reply text used for directive parsing (`SEARCH:`) — only real model
    /// text is a candidate; failures and the unconfigured case are not.
    static func replyText(for outcome: AIOutcome) -> String? {
        if case .text(let t) = outcome { return t }
        return nil
    }

    private func finish(
        outcome: AIOutcome, files: [String], query: String?,
        completion: BackendAskCompletion?
    ) {
        DispatchQueue.main.async {
            completion?(outcome, files, query)
        }
    }

    /// Sidebar chat tab or the floating assistant popover currently showing.
    private var isChatSurfaceVisible: Bool {
        if let popover, popover.isShown { return true }
        if let panel = sidebarPanel,
           !panel.isHidden,
           panel.window != nil,
           panel.superview != nil,
           panel.visibleRect.width > 0,
           panel.visibleRect.height > 0 {
            return true
        }
        if let panel = popoverPanel,
           !panel.isHidden,
           panel.window != nil,
           panel.visibleRect.width > 0 {
            return true
        }
        return false
    }


    var popoverPanelForTesting: PetAssistantPanelView? { popoverPanel }
    var threadCountForTesting: Int { threads.count }
    var threadIdsForTesting: [UUID] { threads.map(\.id) }
    var activeThreadTitleForTesting: String { activeThread?.title ?? "" }
    var activeLastSelectedEffortForTesting: String {
        activeThread?.lastSelectedEffort ?? "Auto"
    }
    var activeLastSelectedFastModeForTesting: Bool {
        activeThread?.lastSelectedFastMode ?? false
    }
    var activeBackendSessionSignatureForTesting: String? {
        activeThread?.backendSessionSignature
    }
    static var maximumComposerInputBytesForTesting: Int { maxComposerBytes }
    static var maximumBackendUserBytesForTesting: Int { maxBackendUserBytes }
    static var systemPromptBytesForTesting: Int { systemPrompt.utf8.count }
    static func systemPromptForTesting(
        profile: AgentExecutionProfile
    ) -> String {
        systemPrompt(for: profile)
    }
    static func backendSessionSignatureForTesting(
        backend: Backend,
        effort: String = "Auto",
        cwd: String,
        profile: AgentExecutionProfile
    ) -> String {
        backendSessionSignature(
            for: backend, effort: effort, cwd: cwd, profile: profile)
    }
    static var maximumCombinedUserBytesForTesting: Int {
        max(maxBackendUserBytes - systemPrompt.utf8.count - 2, 0)
    }

    static func composedBackendUserForTesting(
        backend: Backend,
        baseContext: String,
        collaborationContext: CollaborationChatContext?,
        request: String
    ) -> String {
        composedBackendUser(
            for: backend,
            system: systemPrompt,
            baseContext: baseContext,
            collaborationContext: collaborationContext,
            request: request)
    }
    var activeToolEventScopeIDForTesting: String {
        backendConversationID(for: activeThreadId)
    }
    func selectThreadForTesting(_ id: UUID) { selectThread(id) }
    func setWorkspaceDirectoryForTesting(_ path: String) {
        setWorkspaceDirectory(path)
    }

    func chatHistorySnapshotForTesting() -> ChatHistorySnapshot {
        ChatHistorySnapshot.from(threads: threads, activeThreadID: activeThreadId)
    }

    func importChatHistoryForTesting(_ snapshot: ChatHistorySnapshot) {
        applyChatHistory(snapshot)
        updatePanels()
    }

    // MARK: - AI backends (mirrors HintEngine's smart-source resolution)

    private func advanceBackendEpoch(for request: PendingRequest) -> String {
        guard let idx = threadIndex(request.threadId) else {
            return activeRuns[request.id]?.conversationID
                ?? Self.backendConversationID(threadID: request.threadId, epoch: 0)
        }
        let conversationID: String
        if let agent = request.agent {
            var state = threads[idx].agentBackendStates[agent.id]
                ?? ChatAgentBackendState()
            state.epoch &+= 1
            threads[idx].agentBackendStates[agent.id] = state
            conversationID = AgentConversationIdentity.transportID(
                threadID: request.threadId, agentID: agent.id, epoch: state.epoch)
        } else {
            threads[idx].backendEpoch &+= 1
            conversationID = Self.backendConversationID(
                threadID: request.threadId, epoch: threads[idx].backendEpoch)
        }
        activeRuns[request.id]?.conversationID = conversationID
        bindRunTelemetry(scopeID: conversationID, to: request)
        // Tool cards are scoped by the same epoch as the bridge. Switching the
        // subscription now rejects any already-queued events from the released
        // lifecycle.
        updatePanels()
        return conversationID
    }

    private func backendStartIsCurrent(
        _ request: PendingRequest,
        conversationID: String
    ) -> Bool {
        let check = {
            !self.invalidated
                && self.activeRuns[request.id]?.conversationID == conversationID
                && self.threads.first(where: { $0.id == request.threadId })?
                    .generation == request.generation
        }
        if Thread.isMainThread { return check() }
        // Never main.sync: the backend worker would freeze for as long as
        // AppKit is in a tracking loop or Channel teardown. A timed-out
        // check treats the start as stale and the turn is dropped.
        var result = false
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            result = check()
            done.signal()
        }
        guard done.wait(timeout: .now() + 0.25) == .success else { return false }
        return result
    }

    private func scheduleBackendWork(_ work: @escaping () -> Void) {
        if let backendWorkScheduler {
            backendWorkScheduler(work)
        } else {
            DispatchQueue.global(qos: .userInitiated).async(execute: work)
        }
    }

    private func registerBackendConversation(
        backend: Backend,
        system: String,
        effort: String = "Auto",
        cwd: String,
        profile: AgentExecutionProfile,
        conversationID: String
    ) {
        guard Self.isStateful(backend) else { return }
        registeredConversationIDs.insert(conversationID)
        observeChatTools(conversationID: conversationID)
        if let conversationRegistrar {
            conversationRegistrar(backend, system, cwd, conversationID)
            return
        }
        // Injected transports do not own real bridge state.
        guard backendRunner == nil else { return }
        switch backend {
        case .codex(let model):
            CodexAppServer.server(for: profile).warmUp(
                model: model ?? "gpt-5.4",
                conversationID: conversationID,
                cwd: cwd)
        case .claude(let model):
            ClaudeBridge.shared.warmUp(
                system: system, model: model, effort: effort,
                conversationID: conversationID,
                cwd: cwd,
                profile: profile)
        case .opencode(let model):
            ACPBridge.opencode.warmUp(
                model: model, effort: effort, cwd: cwd,
                conversationID: conversationID)
        case .hermes(let model):
            ACPBridge.hermes.warmUp(
                model: model, cwd: cwd, conversationID: conversationID)
        case .none, .command, .openai, .amp, .foundation:
            break
        }
    }

    private func releaseRegisteredBackendConversation(_ conversationID: String) {
        AssistantApprovalBroker.shared.cancel(scopeID: conversationID)
        registeredConversationIDs.remove(conversationID)
        conversationToolSubscriptions.removeValue(forKey: conversationID)?.cancel()
        observedChatTools = observedChatTools.filter {
            !$0.key.hasPrefix(conversationID + "|")
        }
        completedChatToolKeys.removeAll { key in
            guard key.hasPrefix(conversationID + "|") else { return false }
            completedChatToolKeySet.remove(key)
            return true
        }
        if let conversationReleaser {
            conversationReleaser(conversationID)
        } else {
            Self.releaseBackendConversation(conversationID)
        }
    }

    private func observeChatTools(conversationID: String) {
        guard conversationToolSubscriptions[conversationID] == nil else { return }
        conversationToolSubscriptions[conversationID] = AssistantToolEventBus.subscribe(
            scopeID: conversationID
        ) { [weak self] event in
            self?.handleObservedChatTool(event, conversationID: conversationID)
        }
    }

    @MainActor
    private func handleObservedChatTool(
        _ event: AssistantToolEvent, conversationID: String
    ) {
        let key = conversationID + "|" + event.id
        switch event.state {
        case .running:
            observedChatTools[key] = ObservedChatTool(
                name: event.name, input: event.input,
                startedAt: ProcessInfo.processInfo.systemUptime)
        case .completed, .failed:
            guard !completedChatToolKeySet.contains(key) else { return }
            completedChatToolKeySet.insert(key)
            completedChatToolKeys.append(key)
            if completedChatToolKeys.count > 1_024 {
                let expired = completedChatToolKeys.removeFirst()
                completedChatToolKeySet.remove(expired)
            }
            let observed = observedChatTools.removeValue(forKey: key)
            let name = event.name.isEmpty ? observed?.name ?? "unknown" : event.name
            let qualityConversationID = (
                conversationID.split(separator: "#", maxSplits: 1)
                    .first.map(String.init) ?? conversationID
            ).lowercased()
            let input = observed?.input ?? event.input
            let state = event.state
            let output = event.output
            let errorText = event.errorText
            let log = conversationQualityLog
            let assistantBox = WeakAssistantBox(self)
            Self.chatToolAnalysisQueue.async {
                let argumentKeys: [String]
                if let input,
                   let data = input.data(using: .utf8),
                   let object = try? JSONSerialization.jsonObject(
                    with: data) as? [String: Any] {
                    argumentKeys = Array(object.keys)
                } else {
                    argumentKeys = []
                }
                log?.recordTool(
                    conversationID: qualityConversationID,
                    surface: "chat",
                    tool: name,
                    phase: state == .completed ? "done" : "error",
                    argumentKeys: argumentKeys,
                    result: output,
                    errorMessage: errorText)
                guard state == .completed,
                      name.caseInsensitiveCompare("TodoWrite") == .orderedSame,
                      let input,
                      let parsed = Self.parseNativeTodoToolInput(input),
                      UUID(uuidString: qualityConversationID) != nil else { return }
                DispatchQueue.main.async {
                    _ = assistantBox.value?.applyParsedNativeTodos(
                        parsed, threadID: qualityConversationID)
                }
            }
            if let observed {
                let elapsed = ProcessInfo.processInfo.systemUptime - observed.startedAt
                PetLog.log(String(
                    format: "Chat.tool %@ %@ in %.1fs scope=%@",
                    name, event.state.rawValue, elapsed,
                    String(conversationID.prefix(8))))
            }
        }
    }

    @MainActor
    func handleObservedChatToolForTesting(
        _ event: AssistantToolEvent, conversationID: String
    ) {
        handleObservedChatTool(event, conversationID: conversationID)
    }

    private func markBackendBootstrapNeeded(after request: PendingRequest) {
        let mark = { [weak self] in
            guard let self, !self.invalidated,
                  let idx = self.threadIndex(request.threadId),
                  self.threads[idx].generation == request.generation
            else { return }
            if let agent = request.agent {
                var state = self.threads[idx].agentBackendStates[agent.id]
                    ?? ChatAgentBackendState()
                state.needsBootstrap = true
                self.threads[idx].agentBackendStates[agent.id] = state
            } else {
                self.threads[idx].needsBackendBootstrap = true
            }
        }
        if Thread.isMainThread { mark() }
        else { DispatchQueue.main.async(execute: mark) }
    }

    private func runBackend(
        backend: Backend,
        system: String,
        user: String,
        cwd: String,
        conversationID: String?,
        profile: AgentExecutionProfile,
        effort: String,
        fastModeEnabled: Bool,
        onPartial: ((String) -> Void)?,
        timeout: TimeInterval?,
        done: @escaping (AIOutcome) -> Void
    ) {
        backendInvocationObserver?(backend, effort)
        fastModeInvocationObserver?(backend, fastModeEnabled)
        if let backendRunner {
            backendRunner(
                backend, system, user, cwd, conversationID,
                onPartial, timeout, done)
        } else {
            Self.askAI(
                backend: backend, system: system, user: user, cwd: cwd,
                conversationID: conversationID,
                profile: profile,
                effort: effort,
                fastModeEnabled: fastModeEnabled,
                onPartial: onPartial, timeout: timeout, done: done)
        }
    }

    /// Calls `done` on whatever thread the backend completes on; callers hop
    /// to main as needed.
    static func askAI(
        backend: Backend,
        system: String, user: String, cwd: String,
        conversationID: String? = nil,
        profile: AgentExecutionProfile = .workspaceChat,
        effort: String = "Auto",
        fastModeEnabled: Bool = false,
        onPartial: ((String) -> Void)? = nil,
        timeout: TimeInterval? = nil,
        done: @escaping (AIOutcome) -> Void
    ) {
        switch backend {
        case .none:
            done(.unconfigured)
        case .command(let cmd):
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
            proc.arguments = ["-c", cmd]
            let stdin = Pipe(), stdout = Pipe()
            proc.standardInput = stdin
            proc.standardOutput = stdout
            proc.standardError = Pipe()
            guard (try? proc.run()) != nil else {
                done(.failure("Custom AI command failed to launch: \(cmd)")); return
            }
            stdin.fileHandleForWriting.write(Data((system + "\n\n" + user).utf8))
            try? stdin.fileHandleForWriting.close()
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else {
                done(.failure("Custom AI command exited \(proc.terminationStatus).")); return
            }
            let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let text, !text.isEmpty { done(.text(text)) }
            else { done(.failure("Custom AI command produced no output.")) }
        case .openai(let base, let key, let model):
            askOpenAI(base: base, key: key, model: model, system: system, user: user, done: done)
        case .codex(let model):
            askCodex(model: model, cwd: cwd, system: system, user: user,
                     conversationID: conversationID, profile: profile,
                     effort: effort,
                     fastModeEnabled: fastModeEnabled,
                     onPartial: onPartial, timeout: timeout, done: done)
        case .claude(let model):
            askClaude(model: model, cwd: cwd, system: system, user: user,
                      conversationID: conversationID, profile: profile,
                      effort: effort,
                      onPartial: onPartial, timeout: timeout, done: done)
        case .opencode(let model):
            askACP(.opencode, model: model, cwd: cwd, system: system, user: user,
                   conversationID: conversationID,
                   effort: effort,
                   onPartial: onPartial, timeout: timeout, done: done)
        case .hermes(let model):
            askACP(.hermes, model: model, cwd: cwd, system: system, user: user,
                   conversationID: conversationID,
                   effort: effort,
                   onPartial: onPartial, timeout: timeout, done: done)
        case .amp(let model):
            askAmp(model: model, system: system, user: user, cwd: cwd,
                   conversationID: conversationID,
                   onPartial: onPartial, timeout: timeout, done: done)
        case .foundation:
            #if canImport(FoundationModels)
            if #available(macOS 26.0, *) {
                Task {
                    let reply = await PetAssistantFM.answer(system: system, user: user)
                    if let reply, !reply.isEmpty { done(.text(reply)) }
                    else { done(.failure("Apple Intelligence returned no response.")) }
                }
            } else { done(.failure("Apple Intelligence requires macOS 26 or later.")) }
            #else
            done(.failure("This build has no Apple Intelligence support."))
            #endif
        }
    }

    static func cancelBackendConversation(_ conversationID: String) {
        CodexAppServer.shared.cancelConversation(conversationID)
        CodexAppServer.visibleTerminalShared.cancelConversation(conversationID)
        ClaudeBridge.shared.cancelConversation(conversationID)
        ACPBridge.opencode.cancelConversation(conversationID)
        ACPBridge.hermes.cancelConversation(conversationID)
        AmpBridge.shared.cancelConversation(conversationID)
    }

    static func releaseBackendConversation(_ conversationID: String) {
        CodexAppServer.shared.releaseConversation(conversationID)
        CodexAppServer.visibleTerminalShared.releaseConversation(conversationID)
        ClaudeBridge.shared.releaseConversation(conversationID)
        ACPBridge.opencode.releaseConversation(conversationID)
        ACPBridge.hermes.releaseConversation(conversationID)
        AmpBridge.shared.cancelConversation(conversationID)
    }

    /// Codex CLI via the persistent `codex app-server` bridge. One-time cold
    /// start, then warm turns. Tool calls run between Codex and infinitty-mcp.
    /// Default per-turn bridge timeout when `ai-turn-timeout` is unset.
    /// Long enough for an agentic review/build while still bounding a silent
    /// provider. Claude treats this as inactivity and also has a 30-minute
    /// absolute safety cap; users can raise/lower the idle budget in config.
    private static let defaultTurnTimeout =
        AssistantTurnTimeoutPolicy.defaultInactivitySeconds

    private static func askCodex(
        model: String?, cwd: String,
        system: String, user: String,
        conversationID: String? = nil,
        profile: AgentExecutionProfile = .workspaceChat,
        effort: String = "Auto",
        fastModeEnabled: Bool = false,
        onPartial: ((String) -> Void)? = nil,
        timeout: TimeInterval? = nil,
        done: @escaping (AIOutcome) -> Void
    ) {
        let prompt = system + "\n\n" + user
        DispatchQueue.global(qos: .userInitiated).async {
            Task {
                do {
                    let reply = try await CodexAppServer.server(for: profile).turn(
                        prompt: prompt, cwd: cwd,
                        model: model ?? ModelDiscovery.codexFallbackModelID,
                        effort: NativeReasoningEffort.codexValue(effort),
                        serviceTier: fastModeEnabled ? "priority" : nil,
                        timeout: timeout ?? defaultTurnTimeout,
                        conversationID: conversationID,
                        onPartial: onPartial)
                    done(.text(reply.trimmingCharacters(in: .whitespacesAndNewlines)))
                } catch {
                    PetLog.log("codex failed: \(error.localizedDescription)")
                    done(.failure(providerFailureText("Codex", error: error)))
                }
            }
        }
    }

    /// Claude Code CLI via the persistent stream-json bridge. Same warm-turn
    /// shape as Codex; tools route through the injected infinitty-mcp config.
    private static func askClaude(
        model: String?,
        cwd: String,
        system: String, user: String,
        conversationID: String? = nil,
        profile: AgentExecutionProfile = .workspaceChat,
        effort: String = "Auto",
        onPartial: ((String) -> Void)? = nil,
        timeout: TimeInterval? = nil,
        done: @escaping (AIOutcome) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            Task {
                do {
                    let reply = try await ClaudeBridge.shared.turn(
                        prompt: user, system: system, model: model, effort: effort,
                        timeout: timeout ?? defaultTurnTimeout,
                        conversationID: conversationID,
                        cwd: cwd,
                        profile: profile,
                        onPartial: onPartial)
                    done(.text(reply.trimmingCharacters(in: .whitespacesAndNewlines)))
                } catch {
                    PetLog.log("claude failed: \(error.localizedDescription)")
                    done(.failure(providerFailureText("Claude", error: error)))
                }
            }
        }
    }

    /// OpenCode / Hermes via the shared ACP bridge. Both speak the same
    /// stdio JSON-RPC protocol, so one bridge class drives either; the
    /// provider only picks the binary + launch args + model-selection hook.
    private static func askACP(
        _ provider: InfinittyAIProvider,
        model: String?, cwd: String,
        system: String, user: String,
        conversationID: String? = nil,
        effort: String = "Auto",
        onPartial: ((String) -> Void)? = nil,
        timeout: TimeInterval? = nil,
        done: @escaping (AIOutcome) -> Void
    ) {
        let bridge: ACPBridge = provider == .hermes ? .hermes : .opencode
        DispatchQueue.global(qos: .userInitiated).async {
            Task {
                do {
                    let reply = try await bridge.turn(
                        prompt: user, system: system, model: model,
                        effort: effort, cwd: cwd,
                        timeout: timeout ?? defaultTurnTimeout,
                        conversationID: conversationID,
                        onPartial: onPartial)
                    done(.text(reply.trimmingCharacters(in: .whitespacesAndNewlines)))
                } catch {
                    PetLog.log("\(provider.rawValue) failed: \(error.localizedDescription)")
                    done(.failure(providerFailureText(
                        provider.displayName, error: error)))
                }
            }
        }
    }

    private static func providerFailureText(
        _ provider: String,
        error: Error
    ) -> String {
        let detail = error.localizedDescription
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lowercased = detail.lowercased()
        let providerPrefix = provider.lowercased()
        if lowercased.hasPrefix(providerPrefix + ":")
            || lowercased.hasPrefix(providerPrefix + " ") {
            return detail
        }
        return "\(provider): \(detail)"
    }

    /// Amp one-shot through its supported non-interactive execute contract.
    private static func askAmp(
        model: String?, system: String, user: String, cwd: String,
        conversationID: String? = nil,
        onPartial: ((String) -> Void)? = nil,
        timeout: TimeInterval? = nil,
        done: @escaping (AIOutcome) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            Task {
                do {
                    let reply = try await AmpBridge.shared.turn(
                        prompt: user, system: system, model: model,
                        cwd: cwd,
                        conversationID: conversationID,
                        timeout: timeout ?? defaultTurnTimeout,
                        onPartial: onPartial)
                    done(.text(reply.trimmingCharacters(in: .whitespacesAndNewlines)))
                } catch {
                    PetLog.log("amp failed: \(error.localizedDescription)")
                    done(.failure(error.localizedDescription))
                }
            }
        }
    }

    private static func askOpenAI(
        base: String, key: String, model: String,
        system: String, user: String,
        done: @escaping (AIOutcome) -> Void
    ) {
        let urlStr = base.hasSuffix("/chat/completions") ? base
            : base.hasSuffix("/v1") ? base + "/chat/completions"
            : base + "/v1/chat/completions"
        guard let url = URL(string: urlStr) else {
            done(.failure("Invalid ai-base-url: \(base)")); return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let payload: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
            "temperature": 0.3,
            "max_tokens": 400,
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        URLSession(configuration: .ephemeral).dataTask(with: req) { data, _, err in
            if let err {
                done(.failure("OpenAI request failed: \(err.localizedDescription)")); return
            }
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { done(.failure("OpenAI: unreadable response.")); return }
            guard let choices = json["choices"] as? [[String: Any]],
                  let message = choices.first?["message"] as? [String: Any],
                  let content = message["content"] as? String
            else {
                let apiErr = (json["error"] as? [String: Any])?["message"] as? String
                done(.failure("OpenAI: \(apiErr ?? "no choices in response").")); return
            }
            done(.text(content.trimmingCharacters(in: .whitespacesAndNewlines)))
        }.resume()
    }
}

#if canImport(FoundationModels)
/// On-device answers via Apple's Foundation Models (macOS 26+). Same
/// availability gate as FoundationModelHinter.
@available(macOS 26.0, *)
enum PetAssistantFM {
    static func answer(system: String, user: String) async -> String? {
        guard FoundationModelHinter.isAvailable else { return nil }
        let session = LanguageModelSession(instructions: system)
        let options = GenerationOptions(temperature: 0.3)
        return try? await session.respond(to: user, options: options).content
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
#endif

extension PetAssistant.AgentChoice.Kind {
    /// Human label for menus/alerts ("Claude", "OpenCode", …).
    var providerLabel: String {
        switch self {
        case .auto: return "Auto"
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .opencode: return "OpenCode"
        case .hermes: return "Hermes"
        case .amp: return "Amp"
        case .apple: return "Apple"
        }
    }

    /// SF Symbol used beside a picker row when no brand logo asset exists.
    var symbolName: String {
        switch self {
        case .auto: return "sparkles"
        case .claude: return "a.circle"
        case .codex: return "o.circle"
        case .opencode: return "terminal"
        case .hermes: return "brain"
        case .amp: return "bolt"
        case .apple: return "applelogo"
        }
    }

    /// Reverse map from the config / `configuredProvider` string.
    init?(configuredProvider: String) {
        switch configuredProvider {
        case "auto": self = .auto
        case "claude": self = .claude
        case "codex": self = .codex
        case "opencode": self = .opencode
        case "hermes": self = .hermes
        case "amp": self = .amp
        case "apple": self = .apple
        default: return nil
        }
    }
}

/// Cross-launch store for recently typed custom model ids. Kept in a
/// dedicated Application Support file — deliberately NOT the user's
/// infinitty.conf — so recording a custom model can never clobber
/// hand-edited config. Capped at the 10 most recent.
enum RecentCustomModels {
    private static var fileURL: URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent("infinitty", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("recent-custom-models.json")
    }

    static func load() -> [PetAssistant.AgentChoice] {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: String]]
        else { return [] }
        return entries.compactMap { entry in
            guard let provider = entry["provider"],
                  let id = entry["id"], !id.isEmpty,
                  let kind = PetAssistant.AgentChoice.Kind(configuredProvider: provider)
            else { return nil }
            return PetAssistant.AgentChoice(
                kind: kind, modelID: id,
                displayName: entry["name"] ?? "\(kind.providerLabel) · \(id)",
                symbolName: kind.symbolName)
        }
    }

    static func record(provider: String, id: String, name: String) {
        guard let url = fileURL else { return }
        var entries = ((try? Data(contentsOf: url)).flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [[String: String]]
        }) ?? []
        entries.removeAll { $0["provider"] == provider && $0["id"] == id }
        entries.insert(["provider": provider, "id": id, "name": name], at: 0)
        entries = Array(entries.prefix(10))
        if let data = try? JSONSerialization.data(
            withJSONObject: entries, options: [.prettyPrinted]) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Test seam: forget all recorded custom models.
    static func clearForTesting() {
        guard let url = fileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
