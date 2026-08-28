import AIElementsUI
import AppKit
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
    @ObservedObject private var permissionStore = AssistantPermissionModeStore.shared
    @StateObject private var completion = ComposerCompletionModel()
    private let chrome: AIAssistantPanelChrome
    @State private var editingQueuedGroupID: String?
    @State private var editingQueuedText = ""
    @FocusState private var queuedEditIsFocused: Bool
    @State private var droppedImages: [NSImage] = []
    private let onOpenLink: ((URL) -> Bool)?

    @Environment(\.shadcnPalette) private var palette
    @Environment(\.shadcnTheme) private var theme

    init(
        model: AIAssistantPanelModel,
        runState: AssistantRunPresentationState,
        chrome: AIAssistantPanelChrome,
        onOpenLink: ((URL) -> Bool)? = nil
    ) {
        self.model = model
        self.runState = runState
        self.chrome = chrome
        self.onOpenLink = onOpenLink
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

            if !droppedImages.isEmpty {
                imageChips
            }

            ChatTodoDrawer(runState: runState, agents: rosterAliases)
                .layoutPriority(0.5)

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
        .onDrop(
            of: [.tiff, .png, .jpeg],
            isTargeted: nil) { providers in
            for provider in providers {
                provider.loadDataRepresentation(forTypeIdentifier: "public.image") { data, _ in
                    if let data, let image = NSImage(data: data) {
                        DispatchQueue.main.async {
                            droppedImages.append(image)
                        }
                    }
                }
            }
            return true
        }
        .onAppear(perform: applyComposerQAHooks)
    }

    private var imageChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Space.x2) {
                ForEach(droppedImages.indices, id: \.self) { index in
                    imageChip(droppedImages[index], index: index)
                }
            }
            .padding(.horizontal, Space.x3)
            .padding(.vertical, Space.x2)
        }
    }

    private func imageChip(_ image: NSImage, index: Int) -> some View {
        ZStack(alignment: .topTrailing) {
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
                .frame(height: 44)
                .cornerRadius(6)
                .clipped()

            Button(action: { droppedImages.remove(at: index) }) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .background(
                        Circle()
                            .fill(Color.black.opacity(0.6))
                            .frame(width: 18, height: 18)
                    )
            }
            .buttonStyle(.plain)
            .padding(4)
            .help("Remove image")
            .accessibilityLabel("Remove attached image \(index + 1)")
            .accessibilityHint("Removes this image from the message")
            .accessibilityIdentifier("chat.attachment.remove.\(index)")
        }
    }

    /// Attached images live in memory for the chip row, but every provider
    /// bridge takes a plain `String` prompt. Spool each one to a temp PNG so
    /// the path can ride along in the message and the agent can actually read
    /// it. Returns the written paths plus any images that failed, so a failed
    /// write leaves its chip on screen instead of silently losing the file.
    private func persistDroppedImages() -> (paths: [String], failed: [NSImage]) {
        guard !droppedImages.isEmpty else { return ([], []) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("infinitty-attachments", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)

        var paths: [String] = []
        var failed: [NSImage] = []
        for image in droppedImages {
            guard let tiff = image.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiff),
                  let png = bitmap.representation(using: .png, properties: [:])
            else {
                failed.append(image)
                continue
            }
            let url = directory.appendingPathComponent("\(UUID().uuidString).png")
            do {
                try png.write(to: url)
                paths.append(url.path)
            } catch {
                failed.append(image)
            }
        }
        return (paths, failed)
    }

    /// The composer's submit path. Attached images must travel with the next
    /// message rather than sitting in the chip row until they are dismissed.
    private func submitWithAttachments() {
        // Remember what was sent for Up/Down recall, and drop any open menu so
        // it cannot reopen against the cleared field.
        completion.recordSent(model.input)
        completion.close()
        guard !droppedImages.isEmpty else {
            model.submit()
            return
        }
        let (paths, failed) = persistDroppedImages()
        droppedImages = failed
        guard !paths.isEmpty else {
            model.submit()
            return
        }
        let typed = model.input.trimmingCharacters(in: .whitespacesAndNewlines)
        // `AIAssistantPanelModel.submit()` drops empty input, so the paths
        // carry the turn on their own when the user attached without typing.
        model.input = typed.isEmpty
            ? paths.joined(separator: "\n")
            : ([typed] + paths).joined(separator: "\n")
        model.submit()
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

            Menu {
                ForEach(model.threads, id: \.value) { thread in
                    Button(action: { model.onSelectThread?(thread.value) }) {
                        HStack {
                            Text(thread.label)
                            if thread.value == model.activeThreadId {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                if !model.threads.isEmpty {
                    Divider()
                }
                Button("New chat") {
                    model.startNewChat()
                }
            } label: {
                HStack(spacing: Space.x1) {
                    Text(
                        model.threads
                            .first(where: { $0.value == model.activeThreadId })?
                            .label ?? "Chat")
                        .font(theme.typography.sans(theme.typography.sm, weight: .medium))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.mutedForeground)
                }
            }
            .menuStyle(.borderlessButton)
            .accessibilityLabel("Chat")
            .accessibilityHint("Choose a chat or start a new one")

            Spacer()
        }
        .padding(.horizontal, Space.x3)
        .padding(.vertical, Space.x2)
    }

    private var rosterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Space.x3) {
                Text("Agents")
                    .font(theme.typography.sans(theme.typography.xs, weight: .medium))
                    .foregroundStyle(palette.mutedForeground)

                HStack(spacing: Space.x1_5) {
                    // No enumeration: the avatar's colour now comes off the
                    // agent's name, so a roster reorder no longer restyles
                    // every chip after the moved one.
                    ForEach(model.roster) { agent in
                        rosterAgentButton(agent)
                    }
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

    private func rosterAgentButton(_ agent: AIAssistantRosterEntry) -> some View {
        let isDefaultAgent = agent.name.lowercased() == "auto"
        let protectsLastEnabledAgent = agent.isEnabled
            && model.roster.filter(\.isEnabled).count == 1
        let cannotDisable = isDefaultAgent || protectsLastEnabledAgent

        return Button(action: {
            if !cannotDisable { model.toggleAgent(agent.id) }
        }) {
            HStack(spacing: Space.x1) {
                // A disabled agent is off duty, so it holds a static sleeping
                // pose rather than the dimmed chip being the only signal.
                TitermAgentAvatar(
                    name: agent.name,
                    size: 24,
                    activity: agent.isEnabled ? .idle : .resting
                )
                Text(agent.name)
                    .font(theme.typography.sans(theme.typography.xs, weight: .medium))
            }
            .padding(.horizontal, Space.x2)
            .padding(.vertical, Space.x1)
            .background(
                RoundedRectangle(cornerRadius: theme.radius.md)
                    .fill(agent.isEnabled ? palette.secondary : palette.muted)
            )
        }
        .buttonStyle(.plain)
        .opacity(agent.isEnabled ? 1 : 0.55)
        .help(
            isDefaultAgent
                ? "\(agent.detail) — default agent; always enabled"
                : protectsLastEnabledAgent
                ? "\(agent.detail) — last enabled agent; always enabled"
                : agent.isEnabled
                ? "\(agent.detail) — click to disable"
                : "\(agent.detail) — disabled; click to re-enable")
        .disabled(cannotDisable)
        .accessibilityLabel(
            "\(agent.name), \(agent.isEnabled ? "enabled" : "disabled")"
                + (cannotDisable ? ", always enabled" : ""))
        .accessibilityValue(agent.isEnabled ? "Enabled" : "Disabled")
        .accessibilityHint(
            cannotDisable
                ? "This agent must remain enabled"
                : "Toggles whether this agent participates in the chat")
        .accessibilityIdentifier("chat.agent.\(agent.id)")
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
                        onOpenLink: onOpenLink,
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
                        onOpenLink: onOpenLink,
                        usesAgentBubble: model.roster.count > 1,
                        isStreaming: true)
                }
            }
            .id(conversationIdentity)
            .clipped()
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
                Menu {
                    Button("Send now") {
                        sendQueuedPromptNow(group)
                    }
                    Button("Handoff") {
                        handoffQueuedPrompt(group)
                    }
                    Divider()
                    Button("Add to todo list") {
                        runState.addTodo(group.text)
                    }
                } label: {
                    ShadcnIconView(ShadcnIcon.arrowUp, size: 12)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Queued message actions")
                .help("Send now, hand off, or add to todo list")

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

    private func handoffQueuedPrompt(_ group: TitermQueuedPromptGroup) {
        if editingQueuedGroupID == group.id {
            let edited = editingQueuedText.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if !edited.isEmpty, edited != group.text {
                runState.onEditQueuedPrompt?(group.id, edited)
            }
            finishEditing()
        }
        runState.onHandoffQueuedPrompt?(group.id)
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

    /// Current permission mode, shown as the shield in the composer.
    private var permissionTooltip: String {
        let mode = permissionStore.mode
        return "Permissions — \(mode.title). \(mode.summary)"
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

    /// Aliases the todo drawer can assign work to, in roster order. Disabled
    /// agents are excluded — handing an item to an agent the user has switched
    /// off would be work that never starts.
    private var rosterAliases: [String] {
        model.roster.filter(\.isEnabled).map(\.name)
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

    /// Must not depend on `model.input`. Feeding a new `AIPromptInputStyle` or
    /// placeholder into `AIPromptInput` while the user is typing remounts the
    /// `NSTextView` (`@FocusState` reset + `applyIf(borderColor:)` +
    /// `applyChrome` textColor), AppKit drops first responder, and the next
    /// keystrokes land in the terminal. Bash `!` chrome is an overlay below,
    /// not a restyle of the editor.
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
            onSubmit: { submitWithAttachments() },
            onStop: { model.onStop?() }
        ) {
            ComposerSuggestionList(
                model: completion, palette: palette,
                onAccept: { acceptCompletion($0) })
        } tools: {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Space.x1) {
                if model.hasFiles {
                    AIPromptInputButton(
                        systemImage: ShadcnIcon.paperclip, tooltip: "Files") {}
                }
                if !visibleAgentOptions.isEmpty {
                    TitermAgentContextPicker(
                        "Provider",
                        selection: agentSelection,
                        startsOpen: composerOpenSelect == "agent",
                        options: visibleAgentOptions,
                        streamingAuthor: model.streamingAuthor,
                        rosterEntries: model.roster)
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
                if runState.fastModeAvailable {
                    ShadcnButton(
                        icon: runState.fastModeEnabled ? "bolt.fill" : "bolt",
                        variant: runState.fastModeEnabled ? .secondary : .ghost,
                        size: .iconXS
                    ) {
                        runState.selectFastMode(!runState.fastModeEnabled)
                    }
                    .accessibilityLabel("Fast mode")
                    .accessibilityAddTraits(
                        runState.fastModeEnabled ? .isSelected : [])
                    .accessibilityHint("Use the model's priority service tier")
                    .shadcnTooltip(
                        runState.fastModeEnabled
                            ? "Fast mode on — use standard speed"
                            : "Fast mode off — use priority speed")
                }
                ShadcnSelect(
                    "Permissions", selection: permissionStore.selection,
                    startsOpen: composerOpenSelect == "permission",
                    isCompact: true, triggerStyle: .symbolOnly,
                    edge: .top, options: permissionStore.options)
                    .accessibilityLabel("Permission mode")
                    .shadcnTooltip(permissionTooltip)
                ShadcnButton(
                    icon: ShadcnIcon.checkCircle, variant: .ghost, size: .iconXS
                ) {
                    addCurrentInputToTodos()
                }
                .disabled(model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("Add to todo list")
                .shadcnTooltip("Add current message to todo list")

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
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(-1)
        }
        .overlay(alignment: .topTrailing) {
            modeControl
                .padding(.top, Space.x2)
                .padding(.trailing, Space.x2)
        }
        .overlay {
            RoundedRectangle(cornerRadius: theme.radius.md, style: .continuous)
                .stroke(Color(nsColor: .systemPink), lineWidth: 2)
                .opacity(ComposerBashMode.isActive(model.input) ? 1 : 0)
                .allowsHitTesting(false)
        }
        .background(ComposerKeyCatcher { handleComposerKey($0) })
        .onChange(of: model.input) { _, text in
            // Typing abandons a history walk, exactly like a shell.
            if completion.isBrowsingHistory { completion.endHistoryWalk() }
            completion.projectRoot = runState.projectRoot
            // `@` completes the chat's roster (the names routing actually
            // accepts), with enabled state. `model.agents` is the provider
            // picker (Auto/Claude/Codex) — those are not mention targets.
            completion.agents = model.roster.isEmpty
                ? model.agents.map { ($0.value, $0.label, true) }
                : model.roster.map { ($0.id, $0.name, $0.isEnabled) }
            completion.textChanged(text)
        }
    }

    /// Keys the completion menu and history claim before the text view.
    private func handleComposerKey(_ key: ComposerKey) -> Bool {
        if completion.isOpen {
            switch key {
            case .up: completion.moveSelection(by: -1); return true
            case .down: completion.moveSelection(by: 1); return true
            case .tab, .enter:
                guard let chosen = completion.selected else { return false }
                acceptCompletion(chosen)
                return true
            case .escape: completion.close(); return true
            }
        }
        // No menu: Up/Down walk the sent-prompt history. Only when the composer
        // is a single line, so arrows still navigate a multi-line draft.
        switch key {
        case .up:
            guard !model.input.contains("\n") else { return false }
            guard let recalled = completion.recallPrevious(current: model.input)
            else { return false }
            model.input = recalled
            return true
        case .down:
            guard completion.isBrowsingHistory,
                  let recalled = completion.recallNext() else { return false }
            model.input = recalled
            return true
        case .escape:
            if completion.isBrowsingHistory { completion.endHistoryWalk() }
            return false
        case .tab, .enter:
            return false
        }
    }

    private func acceptCompletion(_ suggestion: ComposerCompletion.Suggestion) {
        completion.select(suggestion)
        guard let updated = completion.accept(into: model.input) else { return }
        model.input = updated
    }

    private func addCurrentInputToTodos() {
        runState.addTodo(model.input)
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
    @State private var hoveredValue: String? = nil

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
            minWidth: 300,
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
        let isSelected = option.value == selection
        let isHovered = hoveredValue == option.value
        Button {
            selectModel(option.value)
        } label: {
            HStack(spacing: Space.x1) {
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

                contextIndicator(for: option)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.shadcnBare)
        .background(
            RoundedRectangle(cornerRadius: theme.radius.sm, style: .continuous)
                .fill(
                    isSelected
                        ? palette.accent.opacity(0.55)
                        : isHovered ? palette.accent.opacity(0.25) : .clear
                )
        )
        .onHover { hoveredValue = $0 ? option.value : nil }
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

/// Agent selection rows with a status indicator and context gauge at the trailing
/// edge when usage is known. Similar to TitermModelContextPicker but for agents,
/// shows streaming status when an agent is currently responding.
private struct TitermAgentContextPicker: View {
    private let placeholder: String
    @Binding private var selection: String?
    private let startsOpen: Bool
    private let options: [ShadcnSelectOption<String>]
    private let streamingAuthor: String?
    private let rosterEntries: [AIAssistantRosterEntry]

    @Environment(\.shadcnPalette) private var palette
    @Environment(\.shadcnTheme) private var theme
    @State private var isOpen: Bool
    @State private var isHovering = false
    @State private var hoveredValue: String? = nil

    private static let maxVisibleRows = 10

    init(
        _ placeholder: String,
        selection: Binding<String?>,
        startsOpen: Bool = false,
        options: [ShadcnSelectOption<String>],
        streamingAuthor: String?,
        rosterEntries: [AIAssistantRosterEntry]
    ) {
        self.placeholder = placeholder
        self._selection = selection
        self.startsOpen = startsOpen
        self.options = options
        self.streamingAuthor = streamingAuthor
        self.rosterEntries = rosterEntries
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
        ShadcnDropdownMenu(
            isPresented: $isOpen,
            minWidth: 300,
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
            .accessibilityHint("Choose an agent and view its status")
        } content: {
            agentRows
        }
    }

    @ViewBuilder
    private var agentRows: some View {
        let rows = VStack(spacing: 0) {
            ForEach(options) { option in
                agentRow(for: option)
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
    private func agentRow(for option: ShadcnSelectOption<String>) -> some View {
        let isSelected = option.value == selection
        let isHovered = hoveredValue == option.value
        let isStreaming = streamingAuthor == option.label

        Button {
            selectAgent(option.value)
        } label: {
            HStack(spacing: Space.x1) {
                HStack(spacing: Space.x2) {
                    leadingIcon(for: option, isStreaming: isStreaming)
                    Text(option.label)
                        .lineLimit(1)
                    if isStreaming {
                        Text("is responding")
                            .font(theme.typography.sans(theme.typography.xs))
                            .foregroundStyle(palette.mutedForeground.opacity(0.7))
                            .lineLimit(1)
                    }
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

                contextIndicator(for: option)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.shadcnBare)
        .background(
            RoundedRectangle(cornerRadius: theme.radius.sm, style: .continuous)
                .fill(
                    isSelected
                        ? palette.accent.opacity(0.55)
                        : isHovered ? palette.accent.opacity(0.25) : .clear
                )
        )
        .onHover { hoveredValue = $0 ? option.value : nil }
        .accessibilityLabel(option.label)
        .accessibilityValue(agentOptionAccessibilityValue(for: option))
    }

    @ViewBuilder
    private func leadingIcon(for option: ShadcnSelectOption<String>, isStreaming: Bool) -> some View {
        if isStreaming {
            // Show a loading indicator for the streaming agent
            AILoader(size: 12)
                .foregroundStyle(palette.primary)
        } else if let image = option.image {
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

    @ViewBuilder
    private func contextIndicator(
        for option: ShadcnSelectOption<String>
    ) -> some View {
        if let rosterEntry = rosterEntries.first(where: { $0.name == option.label }),
           let contextFraction = rosterEntry.contextFraction {
            let percentage = Int(contextFraction * 100)
            HStack(spacing: Space.x1) {
                Text("\(percentage)%")
                    .font(theme.typography.sans(theme.typography.xs, weight: .medium))
                    .foregroundStyle(palette.mutedForeground)
                    .frame(minWidth: 24, alignment: .trailing)
            }
            .accessibilityLabel("Context usage")
            .accessibilityValue("\(percentage) percent")
            .help("Agent context usage")
            .fixedSize()
            .padding(.trailing, Space.x2)
        }
    }

    private func agentOptionAccessibilityValue(
        for option: ShadcnSelectOption<String>
    ) -> String {
        if let rosterEntry = rosterEntries.first(where: { $0.name == option.label }),
           let contextFraction = rosterEntry.contextFraction {
            return "\(Int(contextFraction * 100)) percent context usage"
        }
        return "No context usage reported"
    }

    private func selectAgent(_ value: String) {
        selection = value
        isOpen = false
    }
}
