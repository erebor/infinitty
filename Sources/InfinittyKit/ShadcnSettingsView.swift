import AppKit
import ShadcnUI
import SwiftUI

/// Infinitty's settings, built from ShadKit.
///
/// Panel names, ordering and fields mirror the AppKit `SettingsWindowController`
/// so the two are interchangeable — same `AppConfig` in, same `onSave` out.
struct ShadcnSettingsView: View {
    @State private var config: AppConfig
    // Voice settings are edited as plain local state and written through on
    // change. An @ObservedObject store read from this body pegged the main
    // thread in a SwiftUI layout loop, so nothing here observes it.
    @State private var openAIKeyDraft = VoiceSettingsStore.shared.openAIKey
    @State private var xaiKeyDraft = VoiceSettingsStore.shared.xaiKey
    @State private var openAIModelDraft = VoiceSettingsStore.shared.openAIModel
    @State private var xaiModelDraft = VoiceSettingsStore.shared.xaiModel
    @State private var providerDraft = VoiceSettingsStore.shared.provider.rawValue
    @State private var activationDraft = VoiceSettingsStore.shared.activation.rawValue
    @State private var inputDeviceDraft = VoiceSettingsStore.shared.inputDeviceUID ?? ""
    @State private var inputDeviceOptions = AudioInputDeviceCatalog.selectOptions(includeDefault: true)
    @State private var cursorDraft = VoiceSettingsStore.shared.cursorEnabled
    @State private var externalMCPStatus: String
    @State private var interfaceFontFamilyOptions: [(value: String, label: String)]
    @State private var terminalFontFamilyOptions: [(value: String, label: String)]
    @State private var interfaceFontStyleOptions: [(value: String, label: String)]
    @State private var terminalFontStyleOptions: [(value: String, label: String)]
    // QA hook: lets a screenshot pass open straight onto a panel.
    @State private var panel: SettingsPanel = SettingsPanel(
        rawValue: ProcessInfo.processInfo.environment["INFINITTY_SETTINGS_PANEL"] ?? ""
    ) ?? .appearance
    // No Save button: every control saves as it changes, debounced so a
    // slider drag doesn't write the config file dozens of times a second.
    @State private var saveTask: Task<Void, Never>?
    private let onSave: (AppConfig) -> Void

    init(config: AppConfig, onSave: @escaping (AppConfig) -> Void) {
        self._config = State(initialValue: config)
        self._interfaceFontFamilyOptions = State(initialValue: SystemFontCatalog.options(
            defaultLabel: "System (default)",
            configured: config.interfaceFontName,
            monospacedOnly: false))
        self._terminalFontFamilyOptions = State(initialValue: SystemFontCatalog.options(
            defaultLabel: "SF Mono (default)",
            configured: config.fontName,
            monospacedOnly: true))
        self._interfaceFontStyleOptions = State(initialValue: Self.styleOptions(
            family: config.interfaceFontName,
            configured: config.interfaceFontStyle))
        self._terminalFontStyleOptions = State(initialValue: Self.styleOptions(
            family: config.fontName,
            configured: config.fontStyle))
        self._externalMCPStatus = State(
            initialValue: MCPConfiguration.externalInstallationStatus().summary)
        self.onSave = onSave
    }

    private var externalMCPSelection: Binding<Bool> {
        Binding(
            get: { config.mcpAutoRegister },
            set: { enabled in
                config.mcpAutoRegister = enabled
                externalMCPStatus = "Pending settings save…"
            })
    }

    /// The theme the *whole settings window* renders in — derived from the
    /// terminal colours, so editing them previews itself immediately.
    private var theme: ShadcnTheme {
        var theme = UISurfaceTheme.theme(for: config)
        theme.typography = theme.typography.scaled(by: config.interfaceFontSize / 15)
        return theme
    }

    /// Secondary label colour, taken from the same derived palette as the rest
    /// of the window.
    private var mutedForeground: Color {
        theme.palette(for: UISurfaceTheme.colorScheme(for: config)).mutedForeground
    }

    /// Faces the chosen font family actually ships. A fixed weight list would
    /// offer weights the family does not have and silently render Regular
    /// instead.
    private static func styleOptions(
        family: String?, configured: String?
    ) -> [(value: String, label: String)] {
        var styles = ["Regular"]
        if let family,
           !family.isEmpty,
           let members = NSFontManager.shared.availableMembers(ofFontFamily: family) {
            styles.append(contentsOf: members.compactMap { member in
                guard let style = member.count > 1 ? member[1] as? String : nil,
                      !style.isEmpty,
                      style.caseInsensitiveCompare("Regular") != .orderedSame
                else { return nil }
                return style
            })
        }
        if let configured,
           !configured.isEmpty,
           !styles.contains(where: { $0.caseInsensitiveCompare(configured) == .orderedSame }) {
            styles.append(configured)
        }
        return styles.map { style in
            (style == "Regular" ? "" : style, style)
        }
    }

    private var terminalFontFamilySelection: Binding<String?> {
        Binding(
            get: { config.fontName ?? "" },
            set: { value in
                let family = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                config.fontName = family.isEmpty ? nil : family
                terminalFontStyleOptions = Self.styleOptions(
                    family: config.fontName,
                    configured: config.fontStyle)
                if let style = config.fontStyle,
                   !terminalFontStyleOptions.contains(where: { $0.value == style }) {
                    config.fontStyle = nil
                    terminalFontStyleOptions = Self.styleOptions(
                        family: config.fontName,
                        configured: config.fontStyle)
                }
            }
        )
    }

    private var interfaceFontFamilySelection: Binding<String?> {
        Binding(
            get: { config.interfaceFontName ?? "" },
            set: { value in
                let family = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                config.interfaceFontName = family.isEmpty ? nil : family
                interfaceFontStyleOptions = Self.styleOptions(
                    family: config.interfaceFontName,
                    configured: config.interfaceFontStyle)
                // A weight from the previous family may not exist in the new
                // one; keeping it would render Regular while the picker still
                // claimed otherwise.
                if let style = config.interfaceFontStyle,
                   !interfaceFontStyleOptions.contains(where: { $0.value == style }) {
                    config.interfaceFontStyle = nil
                    interfaceFontStyleOptions = Self.styleOptions(
                        family: config.interfaceFontName,
                        configured: config.interfaceFontStyle)
                }
            }
        )
    }

    private var interfaceFontStyleSelection: Binding<String?> {
        Binding(
            get: {
                guard let style = config.interfaceFontStyle,
                      style.caseInsensitiveCompare("Regular") != .orderedSame
                else { return "" }
                return style
            },
            set: { value in
                let style = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                config.interfaceFontStyle = style.isEmpty
                    || style.caseInsensitiveCompare("Regular") == .orderedSame
                    ? nil
                    : style
            }
        )
    }

    private var fontStyleSelection: Binding<String?> {
        Binding(
            get: {
                guard let style = config.fontStyle,
                      style.caseInsensitiveCompare("Regular") != .orderedSame
                else { return "" }
                return style
            },
            set: { value in
                let style = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                config.fontStyle = style.isEmpty || style.caseInsensitiveCompare("Regular") == .orderedSame
                    ? nil
                    : style
            }
        )
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            ShadcnSeparator(.vertical)
            detail
        }
        .frame(width: 760, height: 560)
        .shadcnSurface(theme)
        .onChange(of: config) { _, _ in scheduleSave() }
    }

    /// Coalesces rapid changes (slider drags, color-panel scrubbing) into one
    /// config write, mirroring the legacy AppKit settings window's debounce.
    private func scheduleSave() {
        saveTask?.cancel()
        let snapshot = config
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            onSave(snapshot)
            // The app's save callback persists both settings files and only
            // then reloads configuration, where MCP reconciliation occurs.
            // Read the resulting status here; never reconcile from draft UI.
            externalMCPStatus = MCPConfiguration.externalInstallationStatus().summary
        }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        SettingsSidebar(panel: $panel)
            .frame(width: 190)
    }

    // MARK: Detail

    private var detail: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.x6) {
                    switch panel {
                    case .appearance: appearancePanel
                    case .terminal: terminalPanel
                    case .pet: petPanel
                    case .voice: voicePanel
                    case .agents: agentsPanel
                    case .about: aboutPanel
                    }
                }
                .padding(Space.x6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: Panels

    private var appearancePanel: some View {
        Group {
            SettingsSection("Interface") {
                SettingsRow("Font") {
                    ShadcnSelect(
                        "System (default)",
                        selection: interfaceFontFamilySelection,
                        width: 240,
                        maxVisibleRows: 8,
                        options: interfaceFontFamilyOptions
                    )
                }
                SettingsRow("Weight") {
                    ShadcnSelect(
                        "Regular",
                        selection: interfaceFontStyleSelection,
                        width: 240,
                        maxVisibleRows: 8,
                        options: interfaceFontStyleOptions
                    )
                }
                ShadcnSliderRow(
                    "Text size",
                    value: doubleBinding(\.interfaceFontSize),
                    in: 11...22,
                    step: 1
                ) { "\(Int($0))pt" }
                Text("Applies to Chat messages, controls, menus, and ShadKit settings.")
                    .font(theme.typography.sans(theme.typography.sm))
                    .foregroundStyle(
                        mutedForeground)
            }

            SettingsSection("Terminal font") {
                SettingsRow("Family") {
                    ShadcnSelect(
                        "SF Mono (default)",
                        selection: terminalFontFamilySelection,
                        width: 240,
                        maxVisibleRows: 8,
                        options: terminalFontFamilyOptions
                    )
                }
                SettingsRow("Style") {
                    ShadcnSelect(
                        "Regular",
                        selection: fontStyleSelection,
                        width: 240,
                        maxVisibleRows: 8,
                        options: terminalFontStyleOptions
                    )
                }
                ShadcnSliderRow(
                    "Size",
                    value: doubleBinding(\.fontSize),
                    in: 8...32,
                    step: 0.5
                ) { "\($0.formatted(.number.precision(.fractionLength(1))))pt" }
            }

            SettingsSection("Colours") {
                SettingsColorRow("Foreground", value: colorBinding(\.foreground))
                SettingsColorRow("Background", value: colorBinding(\.background))
                SettingsColorRow("Cursor", value: colorBinding(\.cursorColor))
                SettingsColorRow("Selection", value: colorBinding(\.selectionBackground))
                SettingsColorRow("Accent", value: colorBinding(\.accentColor))
            }
        }
    }

    private var terminalPanel: some View {
        Group {
            SettingsSection("Layout") {
                ShadcnSliderRow("Margin", value: doubleBinding(\.margin), in: 0...40, step: 1) {
                    "\(Int($0))"
                }
                ShadcnSliderRow(
                    "Line spacing", value: doubleBinding(\.lineSpacing), in: 0.5...2, step: 0.05)
                ShadcnSliderRow("Kerning", value: doubleBinding(\.kerning), in: 0.5...2, step: 0.05)
            }

            SettingsSection("Window") {
                ShadcnSliderRow(
                    "Opacity", value: doubleBinding(\.backgroundOpacity), in: 0.2...1, step: 0.01)
                SettingsRow("Traffic lights") {
                    ShadcnSelect(
                        "Style",
                        selection: Binding(
                            get: { Optional(config.trafficLights) },
                            set: { config.trafficLights = $0 ?? "circle" }
                        ),
                        width: 180,
                        options: [
                            ("circle", "Circle"), ("square", "Square"),
                            ("rectangle", "Rectangle"), ("diamond", "Diamond"),
                        ]
                    )
                }
            }
        }
    }

    private var petPanel: some View {
        SettingsSection("Pet") {
            SettingsRow("Pet") {
                ShadcnTextField(
                    "infinitty",
                    text: Binding(
                        get: { config.pet ?? "" },
                        set: { config.pet = $0.isEmpty ? nil : $0 }
                    )
                )
                .frame(width: 240)
            }
            SettingsRow("Placement") {
                ShadcnSelect(
                    "Placement",
                    selection: Binding(
                        get: { Optional(config.petMode) },
                        set: { config.petMode = $0 ?? "window" }
                    ),
                    width: 180,
                    options: [("window", "One per window"), ("pane", "Every split")]
                )
            }
            ShadcnSliderRow("Size", value: doubleBinding(\.petScale), in: 0.2...2, step: 0.05)
        }
    }

    private var voicePanel: some View {
        Group {
            SettingsSection("Voice") {
                SettingsRow("Provider") {
                    ShadcnSelect(
                        "Provider",
                        selection: Binding(
                            get: { Optional(providerDraft) },
                            set: { providerDraft = $0 ?? "openai" }
                        ),
                        width: 200,
                        options: [("openai", "OpenAI Realtime"), ("xai", "Grok Voice")]
                    )
                }
                SettingsRow("Start talking with") {
                    ShadcnSelect(
                        "Activation",
                        selection: Binding(
                            get: { Optional(activationDraft) },
                            set: { activationDraft = $0 ?? "controlOption" }
                        ),
                        width: 220,
                        options: Self.activationOptions
                    )
                }
                SettingsRow("Microphone") {
                    ShadcnSelect(
                        "Microphone",
                        selection: Binding(
                            get: { Optional(inputDeviceDraft) },
                            set: { inputDeviceDraft = $0 ?? "" }
                        ),
                        width: 280,
                        maxVisibleRows: 8,
                        options: inputDeviceOptions
                    )
                }
            }

            SettingsSection("API keys") {
                SettingsRow("OpenAI key") {
                    ShadcnTextField("sk-…", text: $openAIKeyDraft)
                        .frame(width: 260)
                }
                SettingsRow("OpenAI model") {
                    ShadcnTextField(
                        VoiceSettingsStore.defaultOpenAIModel, text: $openAIModelDraft
                    )
                    .frame(width: 260)
                }
                SettingsRow("xAI key") {
                    ShadcnTextField("xai-…", text: $xaiKeyDraft)
                        .frame(width: 260)
                }
                SettingsRow("xAI model") {
                    ShadcnTextField(
                        VoiceSettingsStore.defaultXaiModel, text: $xaiModelDraft
                    )
                    .frame(width: 260)
                }
            }

            SettingsSection("Cursor companion") {
                SettingsToggleRow("Show the floating cursor", isOn: $cursorDraft)
            }
        }
        .onChange(of: openAIKeyDraft) { VoiceSettingsStore.shared.openAIKey = $1 }
        .onChange(of: xaiKeyDraft) { VoiceSettingsStore.shared.xaiKey = $1 }
        .onChange(of: openAIModelDraft) { VoiceSettingsStore.shared.openAIModel = $1 }
        .onChange(of: xaiModelDraft) { VoiceSettingsStore.shared.xaiModel = $1 }
        .onChange(of: providerDraft) {
            VoiceSettingsStore.shared.provider = VoiceProvider(rawValue: $1) ?? .openai
        }
        .onChange(of: activationDraft) {
            VoiceSettingsStore.shared.activation =
                VoiceSettingsStore.Activation(rawValue: $1) ?? .controlOption
        }
        .onChange(of: inputDeviceDraft) {
            VoiceSettingsStore.shared.inputDeviceUID = $1
            refreshInputDeviceOptions()
        }
        .onChange(of: cursorDraft) { VoiceSettingsStore.shared.cursorEnabled = $1 }
        .onAppear { refreshInputDeviceOptions() }
    }

    private func refreshInputDeviceOptions() {
        var options = AudioInputDeviceCatalog.selectOptions(includeDefault: true)
        if !inputDeviceDraft.isEmpty,
           !options.contains(where: { $0.value == inputDeviceDraft }) {
            options.append((inputDeviceDraft, "Unavailable microphone"))
        }
        inputDeviceOptions = options
    }

    private static let activationOptions: [(String, String)] =
        VoiceSettingsStore.Activation.allCases.map { ($0.rawValue, $0.label) }

    private var agentsPanel: some View {
        Group {
            SettingsSection("Notch") {
                SettingsToggleRow("Live activity beside the notch", isOn: $config.notch)
                SettingsRow("Display") {
                    ShadcnSelect(
                        "Display",
                        selection: Binding(
                            get: { Optional(config.notchDisplay) },
                            set: { config.notchDisplay = $0 ?? "builtin" }
                        ),
                        width: 180,
                        options: [
                            ("builtin", "Built-in"), ("external", "External"),
                            ("primary", "Primary"), ("all", "All"),
                        ]
                    )
                }
            }
            SettingsSection("Suggestions") {
                SettingsToggleRow("Inline command hints", isOn: $config.hints)
            }
            SettingsSection("Approvals") {
                SettingsRow("When an agent asks") {
                    ShadcnSelect(
                        "Permission mode",
                        selection: Binding(
                            get: { Optional(config.aiPermissionMode) },
                            set: { config.aiPermissionMode = $0 ?? "ask" }
                        ),
                        width: 180,
                        options: AssistantPermissionMode.allCases.map {
                            ($0.rawValue, $0.title)
                        }
                    )
                }
                Text(
                    AssistantPermissionMode(rawValue: config.aiPermissionMode)?
                        .summary ?? ""
                )
                .font(theme.typography.sans(theme.typography.sm))
                .foregroundStyle(mutedForeground)
                .fixedSize(horizontal: false, vertical: true)

                SettingsRow("Decide on its own after") {
                    ShadcnSelect(
                        "Approval timeout",
                        selection: Binding(
                            get: {
                                Optional(String(Int(
                                    config.aiApprovalTimeout ?? 600)))
                            },
                            set: {
                                config.aiApprovalTimeout =
                                    Double($0 ?? "600") ?? 600
                            }
                        ),
                        width: 180,
                        options: [
                            ("0", "Never — wait for me"), ("30", "30 seconds"),
                            ("60", "1 minute"), ("300", "5 minutes"),
                            ("600", "10 minutes"), ("1800", "30 minutes"),
                        ]
                    )
                }
                SettingsRow("And then") {
                    ShadcnSelect(
                        "Timeout action",
                        selection: Binding(
                            get: { Optional(config.aiApprovalTimeoutAction) },
                            set: { config.aiApprovalTimeoutAction = $0 ?? "cancel" }
                        ),
                        width: 180,
                        options: [
                            ("cancel", "Cancel the request"),
                            ("deny", "Deny it"),
                            ("allow-once", "Approve once"),
                            ("allow-session", "Approve for the session"),
                        ]
                    )
                }
                Text(
                    "An unanswered prompt resolves this way on its own. If the "
                        + "provider cannot honor the choice, the request is "
                        + "cancelled rather than upgraded."
                )
                .font(theme.typography.sans(theme.typography.sm))
                .foregroundStyle(mutedForeground)
                .fixedSize(horizontal: false, vertical: true)
            }
            SettingsSection("Terminal agents") {
                SettingsToggleRow(
                    "Integrate external agent CLIs",
                    isOn: externalMCPSelection)
                Text(
                    "Installs a reversible Infinitty-owned MCP entry for external "
                        + "Codex and Claude sessions, plus Claude Channel hooks. "
                        + "Embedded Chat agents configure their tools automatically.")
                    .font(theme.typography.sans(theme.typography.sm))
                    .foregroundStyle(mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
                Text(externalMCPStatus)
                    .font(theme.typography.sans(theme.typography.xs))
                    .foregroundStyle(mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var aboutPanel: some View {
        SettingsSection("About") {
            ShadcnCard {
                ShadcnCardHeader {
                    ShadcnCardTitle("Infinitty")
                    ShadcnCardDescription(
                        Bundle.main.infoDictionary?["CFBundleShortVersionString"]
                            as? String ?? "development build"
                    )
                }
                ShadcnCardFooter {
                    ShadcnButton("Edit config", variant: .outline, size: .small) {
                        NSWorkspace.shared.open(URL(fileURLWithPath: config.writePath))
                    }
                    .help("Open the configuration file in your default editor")
                }
            }
        }
    }

    // MARK: Bindings

    /// `AppConfig` stores metrics as `CGFloat`; the sliders work in `Double`.
    private func doubleBinding(_ path: WritableKeyPath<AppConfig, CGFloat>) -> Binding<Double> {
        Binding(
            get: { Double(config[keyPath: path]) },
            set: { config[keyPath: path] = CGFloat($0) }
        )
    }

    private func colorBinding(_ path: WritableKeyPath<AppConfig, UInt32?>) -> Binding<Color> {
        Binding(
            get: {
                guard let packed = config[keyPath: path] else { return .clear }
                return Color(
                    .sRGB,
                    red: Double((packed >> 16) & 0xFF) / 255,
                    green: Double((packed >> 8) & 0xFF) / 255,
                    blue: Double(packed & 0xFF) / 255
                )
            },
            set: { colour in
                guard let srgb = NSColor(colour).usingColorSpace(.sRGB) else { return }
                let r = UInt32(srgb.redComponent * 255) << 16
                let g = UInt32(srgb.greenComponent * 255) << 8
                let b = UInt32(srgb.blueComponent * 255)
                config[keyPath: path] = r | g | b
            }
        )
    }
}

// MARK: - Panels

enum SettingsPanel: String, CaseIterable, Identifiable {
    case appearance, terminal, pet, voice, agents, about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .appearance: "Appearance"
        case .terminal: "Terminal"
        case .pet: "Pet"
        case .voice: "Voice"
        case .agents: "Agents"
        case .about: "About"
        }
    }

    var systemImage: String {
        switch self {
        case .appearance: "paintpalette"
        case .terminal: "terminal"
        case .pet: "pawprint"
        case .voice: "mic"
        case .agents: "sparkles"
        case .about: "info.circle"
        }
    }
}

private struct SettingsSidebar: View {
    @Binding var panel: SettingsPanel

    @Environment(\.shadcnPalette) private var palette
    @Environment(\.shadcnTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Settings")
                .font(theme.typography.sans(theme.typography.sm, weight: .semibold))
                .padding(.horizontal, Space.x3)
                .padding(.top, Space.x4)
                .padding(.bottom, Space.x2)

            ForEach(SettingsPanel.allCases) { entry in
                SettingsSidebarRow(entry: entry, isSelected: entry == panel) {
                    panel = entry
                }
            }
            Spacer()
        }
        .padding(Space.x2)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(palette.sidebar)
    }
}

private struct SettingsSidebarRow: View {
    let entry: SettingsPanel
    let isSelected: Bool
    let action: () -> Void

    @Environment(\.shadcnPalette) private var palette
    @Environment(\.shadcnTheme) private var theme
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.x2) {
                ShadcnIconView(entry.systemImage, size: 14)
                Text(entry.title)
                    .font(theme.typography.sans(theme.typography.sm))
                Spacer(minLength: 0)
            }
            .foregroundStyle(
                isSelected ? palette.sidebarAccentForeground : palette.sidebarForeground)
            .padding(.horizontal, Space.x2)
            .padding(.vertical, Space.x1_5)
            .background(
                RoundedRectangle(cornerRadius: theme.radius.md, style: .continuous)
                    .fill(
                        isSelected
                            ? palette.sidebarAccent
                            : (isHovering ? palette.sidebarAccent.opacity(0.5) : .clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.shadcnBare)
        .onHover { isHovering = $0 }
    }
}

// MARK: - Form pieces

private struct SettingsSection<Content: View>: View {
    let title: String
    let content: Content

    @Environment(\.shadcnPalette) private var palette
    @Environment(\.shadcnTheme) private var theme

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.x3) {
            Text(title)
                .font(theme.typography.sans(theme.typography.xs, weight: .medium))
                .tracking(0.6)
                .foregroundStyle(palette.mutedForeground)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SettingsRow<Content: View>: View {
    let title: String
    let content: Content

    @Environment(\.shadcnPalette) private var palette
    @Environment(\.shadcnTheme) private var theme

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        HStack(spacing: Space.x4) {
            Text(title)
                .font(theme.typography.sans(theme.typography.sm))
                .foregroundStyle(palette.foreground)
                .frame(width: 110, alignment: .leading)
            content
            Spacer(minLength: 0)
        }
    }
}

private struct SettingsToggleRow: View {
    let title: String
    @Binding var isOn: Bool

    @Environment(\.shadcnPalette) private var palette
    @Environment(\.shadcnTheme) private var theme

    init(_ title: String, isOn: Binding<Bool>) {
        self.title = title
        self._isOn = isOn
    }

    var body: some View {
        HStack(spacing: Space.x3) {
            ShadcnSwitch(isOn: $isOn)
            Text(title)
                .font(theme.typography.sans(theme.typography.sm))
                .foregroundStyle(palette.foreground)
            Spacer(minLength: 0)
        }
    }
}

/// Colour row backed by AppKit's picker — there's no SwiftUI equivalent of
/// `NSColorWell` that matches the rest of the form, so the swatch is ours and
/// the picker is the system's.
private struct SettingsColorRow: View {
    let title: String
    @Binding var value: Color

    @Environment(\.shadcnPalette) private var palette
    @Environment(\.shadcnTheme) private var theme

    init(_ title: String, value: Binding<Color>) {
        self.title = title
        self._value = value
    }

    var body: some View {
        HStack(spacing: Space.x4) {
            Text(title)
                .font(theme.typography.sans(theme.typography.sm))
                .foregroundStyle(palette.foreground)
                .frame(width: 110, alignment: .leading)

            ColorPicker("", selection: $value, supportsOpacity: false)
                .labelsHidden()
                .frame(width: 44)

            Spacer(minLength: 0)
        }
    }
}

// MARK: - Window host

/// Drop-in replacement for `SettingsWindowController`, same init shape.
final class ShadcnSettingsWindowController: NSWindowController {
    init(config: AppConfig, onSave: @escaping (AppConfig) -> Void) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Infinitty Settings"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: ShadcnSettingsView(config: config, onSave: onSave))
        super.init(window: window)
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
}
