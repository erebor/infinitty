import AIElementsUI
import ShadcnUI
import SwiftUI

/// Titerm's local assistant panel implementation.
///
/// ShadKit supplies the controls and message primitives, while the panel owns
/// the transcript slot so Titerm can present live tool calls as nested chips.
/// Keeping this small adapter local avoids changing the sibling ShadKit
/// checkout and leaves the shared model/callback contract untouched.
struct TitermAssistantPanel: View {
    @ObservedObject private var model: AIAssistantPanelModel
    @ObservedObject private var runState: AssistantRunPresentationState
    private let chrome: AIAssistantPanelChrome
    @State private var editingQueuedGroupID: String?
    @State private var editingQueuedText = ""
    @FocusState private var queuedEditIsFocused: Bool

    @Environment(\.shadcnPalette) private var palette
    @Environment(\.shadcnTheme) private var theme

    init(
        model: AIAssistantPanelModel,
        runState: AssistantRunPresentationState,
        chrome: AIAssistantPanelChrome
    ) {
        self.model = model
        self.runState = runState
        self.chrome = chrome
    }

    private var rendersTopBar: Bool {
        chrome.topBarPlacement == .panel
    }

    private var conversationStyle: AIConversationStyle {
        chrome.density == .compact ? .compact : .standard
    }

    private var messageStyle: AIMessageStyle {
        chrome.density == .compact ? .compact : .standard
    }

    private var conversationIdentity: String {
        model.activeThreadId ?? "unscoped"
    }

    private var transcriptStreamToken: Int {
        model.streamToken &+ ToolCallGroupProjection.streamToken(for: model.tools)
    }

    var body: some View {
        VStack(spacing: 0) {
            if chrome.showsHeader {
                header
                ShadcnSeparator()
            }

            if rendersTopBar {
                AIAssistantPanelTopBar(model: model, chrome: chrome)
                ShadcnSeparator()
            }

            if chrome.rosterPresentation == .row, !model.roster.isEmpty {
                rosterBar
                ShadcnSeparator()
            }

            transcript
                .aiMessageStyle(messageStyle)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(0)

            if let liveStatusText {
                liveStatus(liveStatusText, hasQueue: !queuedPromptGroups.isEmpty)
            }

            if !queuedPromptGroups.isEmpty {
                queue
            }

            composer
                .padding(
                    .horizontal,
                    chrome.density == .compact ? Space.x2 : Space.x3
                )
                .padding(
                    .top,
                    chrome.density == .compact ? Space.x2 : Space.x3
                )
                .padding(
                    .bottom,
                    chrome.density == .compact ? Space.x3 : Space.x4
                )
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(palette.background)
        .onAppear(perform: applyComposerQAHooks)
    }

    private func applyComposerQAHooks() {
        if let name = ProcessInfo.processInfo.environment["SHADCN_COMPOSER_SELECT_AGENT"],
           !name.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                model.selectAgent(name)
            }
        }
        if let name = ProcessInfo.processInfo.environment["SHADCN_COMPOSER_SELECT_MODEL"],
           !name.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                model.selectModel(name)
            }
        }
        if let name = ProcessInfo.processInfo.environment["SHADCN_COMPOSER_SELECT_EFFORT"],
           !name.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                model.selectEffort(name)
            }
        }
        if let typed = ProcessInfo.processInfo.environment["SHADCN_COMPOSER_TYPE"],
           !typed.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                model.input = typed
            }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: Space.x2) {
            ShadcnIconView(ShadcnIcon.sparkles, size: 14)
                .foregroundStyle(palette.mutedForeground)
            Text("Chat")
                .font(theme.typography.sans(theme.typography.sm, weight: .medium))
            Spacer()
            if !chrome.hasExternalNewChatAction {
                ShadcnButton(icon: ShadcnIcon.plus, variant: .ghost, size: .iconSM) {
                    model.startNewChat()
                }
                .offset(x: 3, y: 4)
                .shadcnTooltip("New chat")
                .accessibilityLabel("New chat")
            }
        }
        .padding(.horizontal, Space.x3)
        .padding(.vertical, Space.x2)
    }

    private var rosterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Space.x2) {
                Text("Agents")
                    .font(theme.typography.sans(theme.typography.xs, weight: .medium))
                    .foregroundStyle(palette.mutedForeground)
                ForEach(model.roster) { agent in
                    ShadcnButton(
                        "@\(agent.name)",
                        variant: agent.isEnabled ? .secondary : .outline,
                        size: .xs
                    ) {
                        model.toggleAgent(agent.id)
                    }
                    .opacity(agent.isEnabled ? 1 : 0.55)
                    .help(
                        agent.isEnabled
                            ? "\(agent.detail) — click to disable"
                            : "\(agent.detail) — disabled; click to re-enable")
                    .accessibilityLabel(
                        "\(agent.name), \(agent.isEnabled ? "enabled" : "disabled")")
                }
            }
            .padding(
                .horizontal,
                chrome.density == .compact ? Space.x2 : Space.x3
            )
            .padding(
                .vertical,
                chrome.density == .compact ? Space.x1 : Space.x1_5
            )
        }
    }

    // MARK: Transcript

    @ViewBuilder
    private var transcript: some View {
        if model.messages.isEmpty, model.streamingText == nil, !model.isThinking {
            AIConversationEmptyState(
                title: "Ask anything",
                description: "Choose an agent, ask a question, and keep chatting here.",
                systemImage: ShadcnIcon.sparkles
            )
        } else {
            AIConversation(
                streamToken: transcriptStreamToken,
                style: conversationStyle
            ) {
                ForEach(model.messages) { message in
                    TitermMessageView(
                        message: message,
                        messageFontSize: model.messageFontSize,
                        tokenUsage: runState.messageTokenUsage[message.id],
                        onCopy: { copy($0.text) },
                        usesAgentBubble: model.roster.count > 1)
                }

                // Keep live tool calls in the conversation timeline. The
                // completed assistant row retains the same deck through
                // `TitermMessageView`, so chips never jump to the composer or
                // disappear when the response finishes.
                if model.isThinking, !model.tools.isEmpty {
                    AIMessage(.assistant) {
                        TitermToolCallDeck(tools: model.tools)
                    }
                }

                if let streaming = model.streamingText, !streaming.isEmpty {
                    TitermMessageView(
                        message: UIMessage(
                            id: "in-flight", role: .assistant, text: streaming,
                            author: model.streamingAuthor),
                        messageFontSize: model.messageFontSize,
                        usesAgentBubble: model.roster.count > 1)
                }
            }
            .id(conversationIdentity)
        }
    }

    // MARK: Queue

    private var liveStatusText: String? {
        TitermLiveRunStatus.text(model: model, runState: runState)
    }

    private func liveStatus(_ text: String, hasQueue: Bool) -> some View {
        HStack(spacing: Space.x2) {
            AILoader(size: 10)
                .foregroundStyle(palette.primary)
            AIShimmer(
                text,
                font: theme.typography.sans(theme.typography.xs),
                duration: 1.2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Space.x4)
        .padding(.top, hasQueue ? Space.x1 : Space.x2)
        .padding(.bottom, Space.x1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Live agent status")
        .accessibilityValue(text)
        .help(text)
    }

    private var queuedPromptGroups: [TitermQueuedPromptGroup] {
        if !runState.queuedPromptGroups.isEmpty {
            return runState.queuedPromptGroups
        }
        return TitermQueuedPromptGroup.fallback(from: model.queued)
    }

    private var queue: some View {
        VStack(alignment: .leading, spacing: Space.x1) {
            ForEach(queuedPromptGroups) { group in
                queueRow(group)
            }
        }
        .padding(.horizontal, Space.x4)
        .padding(.vertical, Space.x2)
    }

    @ViewBuilder
    private func queueRow(_ group: TitermQueuedPromptGroup) -> some View {
        // A fan-out row becomes read-only as soon as one of its lanes starts.
        // If that transition happens while the editor is open, fall back to
        // the ordinary running row instead of leaving a stale editor behind.
        let isEditing = editingQueuedGroupID == group.id && group.isEditable
        HStack(spacing: Space.x2) {
            if isEditing {
                queuedEditField(for: group)
            } else {
                Button {
                    beginEditing(group)
                } label: {
                    HStack(spacing: Space.x2) {
                        queueIndicator(for: group)
                        Text(group.text)
                            .font(theme.typography.sans(theme.typography.xs))
                            .foregroundStyle(palette.mutedForeground)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!group.isEditable)
                .accessibilityLabel("Queued message: \(group.text)")
                .accessibilityHint(
                    group.isEditable
                        ? "Edit this queued message"
                        : "This message is already running")
                .help(
                    group.isEditable
                        ? "Click to edit; press Return to keep it in this position"
                        : group.accessibilityValue)
            }

            if group.isEditable {
                if isEditing {
                    ShadcnButton(
                        icon: ShadcnIcon.check, variant: .ghost, size: .iconXS
                    ) {
                        saveQueuedEdit(group)
                    }
                    .accessibilityLabel("Resend queued message in place")
                    .shadcnTooltip("Resend in place")
                }
                ShadcnButton(
                    icon: ShadcnIcon.arrowUp, variant: .secondary, size: .iconXS
                ) {
                    sendQueuedPromptNow(group)
                }
                .accessibilityLabel("Send queued message now")
                .shadcnTooltip("Send queued message now")

                ShadcnButton(
                    icon: ShadcnIcon.xMark, variant: .ghost, size: .iconXS
                ) {
                    deleteQueuedPrompt(group)
                }
                .accessibilityLabel("Delete queued message")
                .shadcnTooltip("Delete queued message")
            }
        }
        .frame(minHeight: 24)
        .animation(.easeOut(duration: 0.12), value: isEditing)
    }

    @ViewBuilder
    private func queueIndicator(for group: TitermQueuedPromptGroup) -> some View {
        if group.agents.count > 1 {
            TitermAgentReceiptStack(agents: group.agents)
        } else if group.isRunning {
            AILoader(size: 10)
                .foregroundStyle(palette.primary)
        } else {
            Circle()
                .strokeBorder(
                    palette.mutedForeground.opacity(0.5), lineWidth: 1)
                .frame(width: 8, height: 8)
        }
    }

    private func queuedEditField(for group: TitermQueuedPromptGroup) -> some View {
        ShadcnPlainTextEditor(
            text: $editingQueuedText,
            placeholder: "Edit queued message",
            minHeight: 28,
            maxHeight: 76,
            font: theme.typography.sans(theme.typography.xs),
            focus: $queuedEditIsFocused,
            onSubmit: { saveQueuedEdit(group) }
        )
        .padding(.horizontal, Space.x2)
        .padding(.vertical, Space.x1)
        .background(
            RoundedRectangle(cornerRadius: theme.radius.md, style: .continuous)
                .fill(palette.input.opacity(0.28))
        )
        .shadcnBorder(palette.ring, cornerRadius: theme.radius.md)
        .frame(maxWidth: .infinity)
        .accessibilityLabel("Edit queued message")
        .accessibilityHint("Press Return or choose the checkmark to resend in place")
    }

    private func beginEditing(_ group: TitermQueuedPromptGroup) {
        guard group.isEditable else { return }
        editingQueuedGroupID = group.id
        editingQueuedText = group.text
        DispatchQueue.main.async {
            queuedEditIsFocused = true
        }
    }

    private func saveQueuedEdit(_ group: TitermQueuedPromptGroup) {
        let edited = editingQueuedText.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !edited.isEmpty else { return }
        runState.onEditQueuedPrompt?(group.id, edited)
        finishEditing()
    }

    private func deleteQueuedPrompt(_ group: TitermQueuedPromptGroup) {
        if editingQueuedGroupID == group.id { finishEditing() }
        runState.onDeleteQueuedPrompt?(group.id)
    }

    private func sendQueuedPromptNow(_ group: TitermQueuedPromptGroup) {
        if editingQueuedGroupID == group.id {
            let edited = editingQueuedText.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if !edited.isEmpty, edited != group.text {
                runState.onEditQueuedPrompt?(group.id, edited)
            }
            finishEditing()
        }
        runState.onSendQueuedPromptNow?(group.id)
    }

    private func finishEditing() {
        queuedEditIsFocused = false
        editingQueuedGroupID = nil
        editingQueuedText = ""
    }

    // MARK: Composer

    private var agentSelection: Binding<String?> {
        Binding(
            get: { model.agent },
            set: { newValue in
                model.agent = newValue
                if let newValue { model.onAgentChange?(newValue) }
            }
        )
    }

    private var modelSelection: Binding<String?> {
        Binding(
            get: { model.model },
            set: { newValue in
                model.model = newValue
                if let newValue { model.onModelChange?(newValue) }
            }
        )
    }

    private var effortSelection: Binding<String?> {
        Binding(
            get: { model.effort },
            set: { newValue in
                model.effort = newValue
                if let newValue { model.onEffortChange?(newValue) }
            }
        )
    }

    private var visibleAgentOptions: [ShadcnSelectOption<String>] {
        model.agentOptions.isEmpty
            ? model.agents.map { ShadcnSelectOption(value: $0.value, label: $0.label) }
            : model.agentOptions
    }

    private var visibleModelOptions: [ShadcnSelectOption<String>] {
        model.modelOptions.isEmpty
            ? model.models.map { ShadcnSelectOption(value: $0.value, label: $0.label) }
            : model.modelOptions
    }

    private var visibleEffortOptions: [ShadcnSelectOption<String>] {
        let source = model.effortOptions.isEmpty
            ? model.efforts.map {
                ShadcnSelectOption(value: $0.value, label: $0.label)
            }
            : model.effortOptions
        return source.map {
            ShadcnSelectOption(
                value: $0.value,
                label: $0.label,
                systemImage: ShadcnIcon.cellularBars,
                symbolVariableValue: AIAssistantPanelModel.effortSignalValue(for: $0.label)
            )
        }
    }

    private var composerOpenSelect: String? {
        ProcessInfo.processInfo.environment["SHADCN_COMPOSER_OPEN_SELECT"]
    }

    private var currentContextUsage: AssistantContextUsage? {
        AssistantRunStatusSnapshot(model: model, runState: runState).contextUsage
    }

    private var modeControl: some View {
        HStack(spacing: 0) {
            ShadcnButton(
                icon: ShadcnIcon.chat,
                variant: model.terminalAccessEnabled ? .ghost : .secondary,
                size: .iconXS
            ) {
                model.selectTerminalAccess(false)
            }
            .accessibilityLabel("Chat mode")
            .accessibilityAddTraits(
                model.terminalAccessEnabled ? [] : .isSelected
            )
            .accessibilityHint("Use workspace coding tools without controlling a terminal")
            .shadcnTooltip("Chat mode")

            ShadcnButton(
                icon: ShadcnIcon.terminal,
                variant: model.terminalAccessEnabled ? .secondary : .ghost,
                size: .iconXS
            ) {
                model.selectTerminalAccess(true)
            }
            .disabled(!model.terminalAvailable)
            .accessibilityLabel("Terminal mode")
            .accessibilityAddTraits(
                model.terminalAccessEnabled ? .isSelected : []
            )
            .accessibilityHint(
                model.terminalAvailable
                    ? "Allow this Chat to control the attached visible terminal"
                    : "No terminal is attached")
            .shadcnTooltip(
                model.terminalAvailable ? "Terminal mode" : "No terminal attached")
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: theme.radius.md, style: .continuous)
                .fill(palette.muted.opacity(0.55))
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Chat execution mode")
        .accessibilityValue(model.terminalAccessEnabled ? "Terminal" : "Chat")
    }

    private var composerStyle: AIPromptInputStyle {
        var style = AIPromptInputStyle.compact
        style.textFieldTrailingAccessoryWidth = 64
        return style
    }

    private var composer: some View {
        AIPromptInput(
            text: $model.input,
            placeholder: "Ask anything",
            status: model.status,
            style: composerStyle,
            onSubmit: { model.submit() },
            onStop: { model.onStop?() }
        ) {
            HStack(spacing: Space.x1) {
                if model.hasFiles {
                    AIPromptInputButton(
                        systemImage: ShadcnIcon.paperclip, tooltip: "Files") {}
                }
                if !visibleAgentOptions.isEmpty {
                    ShadcnSelect(
                        "Provider", selection: agentSelection,
                        startsOpen: composerOpenSelect == "agent",
                        isCompact: true, triggerStyle: .iconOnly,
                        edge: .top, options: visibleAgentOptions)
                }
                if !visibleModelOptions.isEmpty {
                    TitermModelContextPicker(
                        "Model",
                        selection: modelSelection,
                        startsOpen: composerOpenSelect == "model",
                        options: visibleModelOptions,
                        contextUsage: currentContextUsage,
                        contextUsages: runState.modelContextUsages)
                }
                if !visibleEffortOptions.isEmpty {
                    ShadcnSelect(
                        "Thinking", selection: effortSelection,
                        startsOpen: composerOpenSelect == "effort",
                        isCompact: true, triggerStyle: .symbolOnly,
                        edge: .top, options: visibleEffortOptions)
                }
                ShadcnButton(
                    icon: ShadcnIcon.plus, variant: .ghost, size: .iconXS
                ) {
                    model.addSelectedAgent()
                }
                .disabled(model.model == nil && model.agent == nil)
                .accessibilityLabel("Add selected agent")
                .shadcnTooltip("Add selected agent")
            }
        }
        .overlay(alignment: .topTrailing) {
            modeControl
                .padding(.top, Space.x2)
                .padding(.trailing, Space.x2)
        }
    }

    private func copy(_ text: String) {
        #if canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

/// Model selection rows with a context gauge at the trailing edge when usage
/// is known. ShadKit's stock select intentionally owns plain menu rows; this
/// local adapter keeps that primitive for providers/effort while giving model
/// rows the richer context affordance requested by Titerm.
private struct TitermModelContextPicker: View {
    private let placeholder: String
    @Binding private var selection: String?
    private let startsOpen: Bool
    private let options: [ShadcnSelectOption<String>]
    private let contextUsage: AssistantContextUsage?
    private let contextUsages: [String: AssistantContextUsage]

    @Environment(\.shadcnPalette) private var palette
    @Environment(\.shadcnTheme) private var theme
    @State private var isOpen: Bool
    @State private var isHovering = false

    private static let maxVisibleRows = 10

    init(
        _ placeholder: String,
        selection: Binding<String?>,
        startsOpen: Bool = false,
        options: [ShadcnSelectOption<String>],
        contextUsage: AssistantContextUsage?,
        contextUsages: [String: AssistantContextUsage]
    ) {
        self.placeholder = placeholder
        self._selection = selection
        self.startsOpen = startsOpen
        self.options = options
        self.contextUsage = contextUsage
        self.contextUsages = contextUsages
        self._isOpen = State(initialValue: startsOpen)
    }

    private var currentLabel: String? {
        options.first { $0.value == selection }?.label
    }

    private var menuHeight: CGFloat {
        ShadcnSelect<String>.panelHeight(
            rows: options.count,
            maxVisibleRows: Self.maxVisibleRows)
    }

    var body: some View {
        // Use the same root-hosted dropdown path as Provider and Effort. A
        // plain popover has no known top-placement height, so its panel starts
        // at the trigger and is clipped by the bottom-docked composer.
        ShadcnDropdownMenu(
            isPresented: $isOpen,
            minWidth: 340,
            edge: .top,
            alignment: .leading,
            contentHeight: menuHeight
        ) {
            Button {
                isOpen.toggle()
            } label: {
                HStack(spacing: Space.x1) {
                    Text(currentLabel ?? placeholder)
                        .foregroundStyle(
                            currentLabel == nil ? palette.mutedForeground : palette.foreground)
                        .lineLimit(1)
                    ShadcnIconView(ShadcnIcon.chevronDown, size: 9)
                        .foregroundStyle(palette.mutedForeground.opacity(0.75))
                }
                .font(theme.typography.sans(theme.typography.xs))
                .padding(.horizontal, Space.x2)
                .frame(height: 28)
                .background(
                    RoundedRectangle(cornerRadius: theme.radius.md, style: .continuous)
                        .fill(palette.isDark ? palette.input.opacity(0.3) : palette.background)
                )
                .shadcnBorder(
                    isOpen ? palette.ring : palette.input,
                    cornerRadius: theme.radius.md)
                .contentShape(Rectangle())
            }
            .buttonStyle(.shadcnBare)
            .onHover { isHovering = $0 }
            .accessibilityLabel(currentLabel ?? placeholder)
            .accessibilityHint("Choose a model and view its context usage")
        } content: {
            modelRows
        }
    }

    @ViewBuilder
    private var modelRows: some View {
        let rows = VStack(spacing: 0) {
            ForEach(options) { option in
                modelRow(for: option)
            }
        }

        if options.count > Self.maxVisibleRows {
            ScrollView { rows }
                .frame(height: CGFloat(Self.maxVisibleRows) * ShadcnSelect<String>.rowHeight)
        } else {
            rows
        }
    }

    @ViewBuilder
    private func modelRow(for option: ShadcnSelectOption<String>) -> some View {
        HStack(spacing: Space.x1) {
            modelOptionButton(for: option)
            contextIndicator(for: option)
        }
    }

    private func modelOptionButton(
        for option: ShadcnSelectOption<String>
    ) -> some View {
        let isSelected = option.value == selection
        return Button {
            selectModel(option.value)
        } label: {
            HStack(spacing: Space.x2) {
                leadingIcon(for: option)
                Text(option.label)
                    .lineLimit(1)
                Spacer(minLength: Space.x2)
                if isSelected {
                    ShadcnIconView(ShadcnIcon.check, size: 14)
                }
            }
            .font(theme.typography.sans(theme.typography.sm))
            .foregroundStyle(palette.popoverForeground)
            .padding(.horizontal, Space.x2)
            .padding(.vertical, Space.x1_5)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.shadcnBare)
        .background(
            RoundedRectangle(cornerRadius: theme.radius.sm, style: .continuous)
                .fill(isSelected ? palette.accent.opacity(0.55) : .clear)
        )
        .accessibilityLabel(option.label)
        .accessibilityValue(modelOptionAccessibilityValue(for: option))
    }

    @ViewBuilder
    private func contextIndicator(
        for option: ShadcnSelectOption<String>
    ) -> some View {
        if let usage = contextUsage(for: option) {
            AIContext(usage: usage.aiUsage)
                .accessibilityLabel("\(option.label) context usage")
                .accessibilityValue(contextAccessibilityValue(for: usage))
                .help(contextUsageHelp(for: usage))
                .fixedSize()
        }
    }

    @ViewBuilder
    private func leadingIcon(for option: ShadcnSelectOption<String>) -> some View {
        if let image = option.image {
            image
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 16, height: 16)
        } else if let systemImage = option.systemImage {
            ShadcnIconView(
                systemImage,
                size: 16,
                variableValue: option.symbolVariableValue)
        }
    }

    private func contextAccessibilityValue(for usage: AssistantContextUsage) -> String {
        let estimate = usage.isEstimated ? ", estimated occupancy" : ""
        return "\(usage.usedTokens) of \(usage.maxTokens) tokens, "
            + "\(Int(usage.usedFraction * 100)) percent\(estimate)"
    }

    private func contextUsageHelp(for usage: AssistantContextUsage) -> String {
        "\(usage.usedTokens.formatted()) of "
            + "\(usage.maxTokens.formatted()) context tokens"
    }

    private func contextUsage(for option: ShadcnSelectOption<String>)
        -> AssistantContextUsage? {
        contextUsages[option.value]
            ?? (option.value == selection ? contextUsage : nil)
    }

    private func modelOptionAccessibilityValue(
        for option: ShadcnSelectOption<String>
    ) -> String {
        guard let usage = contextUsage(for: option) else {
            return "Model context usage not reported"
        }
        return contextAccessibilityValue(for: usage)
    }

    private func selectModel(_ value: String) {
        selection = value
        isOpen = false
    }
}
