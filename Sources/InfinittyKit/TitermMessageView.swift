import AIElementsUI
import AppKit
import Foundation
import ShadcnUI
import SwiftUI

/// The configured interface size used by Titerm's chat message body.
///
/// ShadKit's stock `AIMessageView` reads an internal environment value whose
/// default is 15pt. The assistant panel is assembled locally so it can own
/// Titerm's queue and status surfaces, which means it cannot set that internal
/// value from this module. Keep the message-size projection here instead of
/// scaling the entire message row (which would also scale bubble padding and
/// action controls).
enum TitermChatTypography {
    static let defaultMessageSize: CGFloat = 15
    /// Status rows are supporting information, not another full conversation
    /// turn. Keep them readable while giving the actual replies visual priority.
    static let statusMessageScale: CGFloat = 0.84
    static let statusMessageMinimumSize: CGFloat = 10
    static let statusMessageOpacity: Double = 0.74

    static func messageSize(for configuredSize: CGFloat) -> CGFloat {
        guard configuredSize.isFinite, configuredSize > 0 else {
            return defaultMessageSize
        }
        return configuredSize
    }

    static func statusMessageSize(for configuredSize: CGFloat) -> CGFloat {
        let baseSize = messageSize(for: configuredSize)
        // Preserve the configured size at the very small end rather than
        // making a compact user setting unexpectedly grow status text.
        return min(
            baseSize,
            max(statusMessageMinimumSize, baseSize * statusMessageScale))
    }
}

/// Titerm's local equivalent of ShadKit's `AIMessageView`.
///
/// All non-text message parts remain ShadKit components. Only markdown body
/// text is rendered locally so it can honor Titerm's configured interface
/// size instead of inheriting ShadKit's fixed 15pt fallback.
struct TitermMessageView: View {
    let message: UIMessage
    let messageFontSize: CGFloat
    let tokenUsage: AssistantRunEvent.TokenCounts?
    let onCopy: ((UIMessage) -> Void)?
    let onRegenerate: ((UIMessage) -> Void)?
    let onOpenLink: ((URL) -> Bool)?
    let usesAgentBubble: Bool

    @Environment(\.shadcnPalette) private var palette
    @Environment(\.shadcnTheme) private var theme

    init(
        message: UIMessage,
        messageFontSize: CGFloat,
        tokenUsage: AssistantRunEvent.TokenCounts? = nil,
        onCopy: ((UIMessage) -> Void)? = nil,
        onRegenerate: ((UIMessage) -> Void)? = nil,
        onOpenLink: ((URL) -> Bool)? = nil,
        usesAgentBubble: Bool = false
    ) {
        self.message = message
        self.messageFontSize = TitermChatTypography.messageSize(for: messageFontSize)
        self.tokenUsage = tokenUsage
        self.onCopy = onCopy
        self.onRegenerate = onRegenerate
        self.onOpenLink = onOpenLink
        self.usesAgentBubble = usesAgentBubble
    }

    private var sources: [AISource] {
        message.parts.compactMap {
            if case let .source(source) = $0 { return source }
            return nil
        }
    }

    private var attachments: [UIFilePart] {
        message.parts.compactMap {
            if case let .file(file) = $0 { return file }
            return nil
        }
    }

    private var toolParts: [UIToolPart] {
        message.parts.compactMap {
            if case let .tool(tool) = $0 { return tool }
            return nil
        }
    }

    private var contentFontSize: CGFloat {
        message.role == .system
            ? TitermChatTypography.statusMessageSize(for: messageFontSize)
            : messageFontSize
    }

    var body: some View {
        AIMessage(message.role) {
            if message.role == .assistant, let author = message.author {
                HStack(spacing: Space.x1_5) {
                    ShadcnAvatar(
                        initials: Self.initials(for: author),
                        size: .small,
                        tint: agentColor
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(author)
                            .font(theme.typography.sans(
                                .init(
                                    size: max(10, messageFontSize * 0.8),
                                    lineHeight: max(12, messageFontSize * 0.96)),
                                weight: .semibold))
                            .foregroundStyle(.secondary)

                        // Names who this turn is answering. The name comes from
                        // the live roster at the moment the peer's @mention
                        // queued this turn, so a later rename doesn't rewrite it.
                        if let replyToAuthor = message.replyToAuthor, !replyToAuthor.isEmpty {
                            HStack(spacing: 3) {
                                ShadcnIconView("arrowshape.turn.up.left", size: 9, weight: .medium)
                                Text("replying to \(replyToAuthor)")
                            }
                            .font(theme.typography.sans(
                                .init(
                                    size: max(9, messageFontSize * 0.72),
                                    lineHeight: max(11, messageFontSize * 0.88)),
                                weight: .regular))
                            .foregroundStyle(.tertiary)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(
                    message.replyToAuthor.map { "Response from \(author), replying to \($0)" }
                        ?? "Response from \(author)")
            }

            if !attachments.isEmpty {
                AIMessageAttachments {
                    ForEach(attachments) { file in
                        // Passing the decoded image turns the stock filename
                        // chip into a 96×96 thumbnail. A nil image (file was
                        // reaped from temp) falls back to the paperclip tile
                        // rather than showing the user a dead path.
                        AIMessageAttachment(
                            filename: file.filename,
                            image: AssistantAttachmentThumbnails.image(for: file))
                    }
                }
            }

            if !sources.isEmpty {
                AISources(sources)
            }

            ForEach(message.parts) { part in
                switch part {
                case let .text(_, value):
                    TitermMessageContent(
                        role: message.role,
                        messageFontSize: contentFontSize,
                        assistantBubbleTint: agentBubbleTint
                    ) {
                        TitermMessageMarkdown(
                            markdown: value,
                            fontSize: contentFontSize,
                            onOpenLink: onOpenLink)
                    }

                case let .reasoning(_, value, duration):
                    AIReasoning(
                        content: value,
                        isStreaming: duration == nil,
                        duration: duration,
                        autoClose: false
                    )

                case .tool:
                    // Tool calls are rendered as the same compact, expandable
                    // chips used by the live stream below. Keeping the grouped
                    // deck in the message row prevents a completed turn from
                    // changing shape when the composer starts the next one.
                    EmptyView()

                case .source, .file, .stepStart:
                    EmptyView()
                }
            }

            if !toolParts.isEmpty {
                TitermToolCallDeck(tools: toolParts)
            }

            if message.role != .system {
                HStack(spacing: Space.x1) {
                    TitermMessageTimestamp(date: message.createdAt)
                    if message.role == .assistant, let tokenUsage {
                        TitermTokenUsageMetadata(usage: tokenUsage)
                    }
                    if message.role == .assistant {
                        AIMessageActions {
                            if let onCopy {
                                AIMessageAction(systemImage: ShadcnIcon.copy, tooltip: "Copy") {
                                    onCopy(message)
                                }
                            }
                            if let onRegenerate {
                                AIMessageAction(
                                    systemImage: ShadcnIcon.refresh,
                                    tooltip: "Regenerate"
                                ) {
                                    onRegenerate(message)
                                }
                            }
                        }
                    }
                }
                .frame(
                    maxWidth: message.role == .assistant ? .infinity : nil,
                    alignment: message.role == .user ? .trailing : .leading)
            }
        }
    }

    private var agentBubbleTint: Color? {
        guard usesAgentBubble, message.role == .assistant,
              let author = message.author, !author.isEmpty else { return nil }
        let colors = [
            palette.chart1, palette.chart2, palette.chart3,
            palette.chart4, palette.chart5,
        ]
        return colors[Self.agentColorSlot(for: author)]
            .opacity(palette.isDark ? 0.14 : 0.09)
    }

    private var agentColor: Color? {
        guard message.role == .assistant, let author = message.author, !author.isEmpty else { return nil }
        let colors = [
            palette.chart1, palette.chart2, palette.chart3,
            palette.chart4, palette.chart5,
        ]
        return colors[Self.agentColorSlot(for: author)]
    }

    /// Stable across launches, so an auto-named agent keeps its bubble colour.
    static func agentColorSlot(for author: String) -> Int {
        var hash: UInt32 = 2_166_136_261
        for byte in author.lowercased().utf8 {
            hash = (hash ^ UInt32(byte)) &* 16_777_619
        }
        return Int(hash % 5)
    }

    /// Initials from author name for avatar display.
    private static func initials(for name: String) -> String {
        let words = name.split(whereSeparator: { $0.isWhitespace || $0 == "-" })
        if words.count > 1 {
            return String(words.prefix(2).compactMap(\.first)).uppercased()
        }
        return String(name.prefix(2)).uppercased()
    }
}

private struct TitermMessageContent<Content: View>: View {
    let role: AIMessageRole
    let messageFontSize: CGFloat
    let assistantBubbleTint: Color?
    let content: Content

    @Environment(\.shadcnPalette) private var palette
    @Environment(\.shadcnTheme) private var theme
    @Environment(\.aiMessageStyle) private var messageStyle

    init(
        role: AIMessageRole,
        messageFontSize: CGFloat,
        assistantBubbleTint: Color?,
        @ViewBuilder content: () -> Content
    ) {
        self.role = role
        self.messageFontSize = messageFontSize
        self.assistantBubbleTint = assistantBubbleTint
        self.content = content()
    }

    private var isUser: Bool { role == .user }
    private var isStatus: Bool { role == .system }

    var body: some View {
        HStack(spacing: 0) {
            if isUser { Spacer(minLength: Space.x8) }

            VStack(alignment: .leading, spacing: Space.x2) {
                content
            }
            .font(theme.typography.sans(.init(
                size: messageFontSize, lineHeight: messageFontSize * 1.2)))
            .foregroundStyle(palette.foreground)
            .padding(.horizontal, isUser || assistantBubbleTint != nil
                ? messageStyle.bubbleHorizontalPadding : 0)
            .padding(.vertical, isUser || assistantBubbleTint != nil
                ? messageStyle.bubbleVerticalPadding : 0)
            .background(
                RoundedRectangle(cornerRadius: theme.radius.lg, style: .continuous)
                    .fill(isUser ? palette.secondary : (assistantBubbleTint ?? .clear))
            )
            .opacity(isStatus ? TitermChatTypography.statusMessageOpacity : 1)
            .fixedSize(horizontal: false, vertical: true)
            .frame(
                maxWidth: !isUser && assistantBubbleTint == nil ? .infinity : nil,
                alignment: .leading)

            if !isUser { Spacer(minLength: 0) }
        }
    }
}

private struct TitermMessageMarkdown: View {
    let markdown: String
    let fontSize: CGFloat
    let onOpenLink: ((URL) -> Bool)?

    @Environment(\.shadcnPalette) private var palette
    @Environment(\.shadcnTheme) private var theme

    var body: some View {
        Text(AttributedString(MarkdownRender.attributed(
            markdown,
            width: 720,
            style: .chat,
            bodySize: fontSize,
            bodyFontName: theme.typography.sansFamily,
            linkColor: NSColor(palette.primary))))
            .lineSpacing(max(1, fontSize * 0.22))
            .textSelection(.enabled)
            .tint(palette.primary)
            .environment(\.openURL, OpenURLAction { url in
                onOpenLink?(url) == true ? .handled : .systemAction
            })
    }
}

/// Token accounting for a completed assistant response. The arrows make the
/// direction unambiguous in the same quiet metadata row as the timestamp:
/// input/context flows down into the model, output flows back out, and cache
/// is kept separate from the total.
private struct TitermTokenUsageMetadata: View {
    let usage: AssistantRunEvent.TokenCounts

    @Environment(\.shadcnPalette) private var palette
    @Environment(\.shadcnTheme) private var theme

    private var total: Int? {
        usage.total ?? [usage.input, usage.output, usage.reasoningOutput]
            .compactMap { $0 }
            .reduce(0, +)
            .nonZero
    }

    var body: some View {
        HStack(spacing: Space.x1) {
            metric(ShadcnIcon.arrowDown, usage.input, label: "input")
            metric(ShadcnIcon.arrowUp, usage.output, label: "output")
            metric(nil, total, label: "total", prefix: "Σ")
            metric(
                nil,
                TitermTokenMetrics.cacheHitPercentage(for: usage),
                label: "cache",
                suffix: "%"
            )
        }
        .font(theme.typography.sans(.init(size: 10, lineHeight: 12)))
        .foregroundStyle(palette.mutedForeground.opacity(0.78))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel(usage: usage))
    }

    @ViewBuilder
    private func metric(
        _ icon: String?,
        _ value: Int?,
        label: String,
        prefix: String? = nil,
        suffix: String = ""
    ) -> some View {
        if let value {
            HStack(spacing: 2) {
                if let icon {
                    ShadcnIconView(icon, size: 9, weight: .regular)
                } else if let prefix {
                    Text(prefix)
                }
                Text(Self.compactCount(value) + suffix)
            }
            .help(
                suffix.isEmpty
                    ? "\(label.capitalized) tokens: \(value.formatted())"
                    : "\(label.capitalized) hit rate: \(value)%"
            )
        }
    }

    private static func accessibilityLabel(usage: AssistantRunEvent.TokenCounts) -> String {
        var values: [String] = []
        if let input = usage.input { values.append("input \(input) tokens") }
        if let output = usage.output { values.append("output \(output) tokens") }
        if let reasoning = usage.reasoningOutput {
            values.append("reasoning \(reasoning) tokens")
        }
        if let total = usage.total {
            values.append("total \(total) tokens")
        }
        if let cached = usage.cachedInput {
            if let percentage = TitermTokenMetrics.cacheHitPercentage(for: usage) {
                values.append(
                    "cached \(cached) tokens, cache hit rate \(percentage) percent")
            } else {
                values.append("cached \(cached) tokens")
            }
        }
        return values.joined(separator: ", ")
    }

    private static func compactCount(_ value: Int) -> String {
        if value >= 1_000_000 { return String(format: "%.1fM", Double(value) / 1_000_000) }
        if value >= 1_000 { return String(format: "%.1fK", Double(value) / 1_000) }
        return value.formatted()
    }
}

enum TitermTokenMetrics {
    static func cacheHitPercentage(
        for usage: AssistantRunEvent.TokenCounts
    ) -> Int? {
        guard let input = usage.input, input > 0,
              let cached = usage.cachedInput else { return nil }
        let percentage = (Double(cached) / Double(input) * 100).rounded()
        return min(max(Int(percentage), 0), 100)
    }
}

private extension Int {
    var nonZero: Int? { self == 0 ? nil : self }
}

private struct TitermMessageTimestamp: View {
    let date: Date

    @Environment(\.shadcnTheme) private var theme

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            Text(Self.label(for: date, now: context.date))
                .font(theme.typography.sans(.init(size: 10, lineHeight: 12)))
                .foregroundStyle(.secondary.opacity(0.72))
                .help(date.formatted(date: .abbreviated, time: .shortened))
                .accessibilityLabel(
                    "Sent \(date.formatted(date: .complete, time: .shortened))")
        }
    }

    static func label(for date: Date, now: Date) -> String {
        let seconds = max(Int(now.timeIntervalSince(date)), 0)
        if seconds < 60 { return "now" }
        if seconds < 3_600 { return "\(seconds / 60)m" }
        if seconds < 86_400 { return "\(seconds / 3_600)h" }
        if seconds < 604_800 { return "\(seconds / 86_400)d" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}
