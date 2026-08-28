import AppKit
import CoreGraphics
import Darwin
import InfinittyCommandCore

private enum TerminalWindowRole {
    case standard
    case quickTerminal
}

private final class CanonicalAsyncResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Result<Any, Error>?

    func set(_ value: Result<Any, Error>) {
        lock.lock()
        storage = value
        lock.unlock()
    }

    func get() -> Result<Any, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private struct PaneDragState {
    let sourceView: NSView
    let title: String
    let badge: PaneDragBadgeView
    var targetView: NSView?
    var zone: PaneDropZone?
    var preview: PaneDropPreviewView?
}

private struct ChannelConnectorDragState {
    let sourceView: NSView
    let sourceEndpoint: CollaborationEndpoint
    let overlay: ChannelWireOverlay
    var targetView: NSView?
}

private struct PaneZoomState {
    let pane: NSView
    let root: NSView
    let dividerRatios: PaneLayoutController.DividerRatios
    let maximizedRatios: PaneLayoutController.DividerRatios
    let collapsedViews: [NSView]
}

struct PaneDividerKeyframe {
    let split: NSSplitView
    let start: [CGFloat]
    let end: [CGFloat]
}

/// `NSSplitView.setPosition` is not implicitly animatable. Drive the divider
/// model values directly so panes physically displace one another every frame.
final class PaneDividerAnimation {
    private let keyframes: [PaneDividerKeyframe]
    private let duration: TimeInterval
    private let completion: () -> Void
    private var timer: Timer?
    private var startedAt: TimeInterval = 0

    init(
        keyframes: [PaneDividerKeyframe], duration: TimeInterval,
        completion: @escaping () -> Void
    ) {
        self.keyframes = keyframes
        self.duration = duration
        self.completion = completion
    }

    func start() {
        cancel()
        startedAt = ProcessInfo.processInfo.systemUptime
        apply(progress: 0)
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        let linear = min(max(elapsed / duration, 0), 1)
        let eased = linear < 0.5
            ? 4 * linear * linear * linear
            : 1 - pow(-2 * linear + 2, 3) / 2
        apply(progress: CGFloat(eased))
        if linear >= 1 {
            cancel()
            completion()
        }
    }

    private func apply(progress: CGFloat) {
        for keyframe in keyframes
        where keyframe.split.superview != nil
            && keyframe.start.count == keyframe.end.count {
            for index in keyframe.start.indices {
                let start = keyframe.start[index]
                let position = start + (keyframe.end[index] - start) * progress
                keyframe.split.setPosition(position, ofDividerAt: index)
            }
        }
    }

    deinit { cancel() }
}

private final class UtilityPanelRecord {
    /// Files and Chat use the shared code/chat controller. Browser is a
    /// native WebKit surface with its own controller, but both remain pane
    /// leaves governed by the same lifecycle and ledger.
    let controller: CodeViewController?
    let browser: BrowserPaneController?
    let surface: SurfacePaneController?
    let pane: UtilityPaneView
    /// Stable pane-ledger identity. Files stays a per-window singleton
    /// (`files`); each Chat and Browser instance gets a unique
    /// `chat-N` / `browser-N` so structural records can tell them apart.
    let ledgerID: String
    /// Chat is a pane-level surface. Each Chat leaf owns its assistant; keep
    /// it alive if the terminal it started from exits while the leaf remains.
    var assistant: PetAssistant?
    /// Durable room membership is projected from the Channel journal. Before
    /// first link, an orchestrator-created Chat carries its requested role
    /// here so the atomic link-and-join publishes the exact approved role.
    var participantRole = "coding agent"
    /// Registry ownership is authoritative even while a test host or an
    /// off-screen AppKit window has not attached the pane to a visible screen.
    /// Structured control must still be able to target and close that pane.
    weak var ownerWindow: NSWindow?
    /// Preserve the exact configured provider/model for unlinked Chats.
    /// Channel membership later projects the same provenance durably.
    var configuredProvider: String?
    var configuredModel: String?
    /// Stable logical agent identity from an approved room proposal. This is
    /// also the durable Channel participant id, independent of pane numbering.
    var proposedAgentID: String?
    var proposalID: String?
    var participantCapabilities = ["channel.receive", "channel.send"]
    var cloudRuntimeAdapter:
        (any CollaborationAgentRuntimeAdapter)?

    var kind: UtilityPanelKind { pane.kind }

    init(controller: CodeViewController, pane: UtilityPaneView, ledgerID: String) {
        self.controller = controller
        self.browser = nil
        self.surface = nil
        self.pane = pane
        self.ledgerID = ledgerID
    }

    init(browser: BrowserPaneController, pane: UtilityPaneView, ledgerID: String) {
        self.controller = nil
        self.browser = browser
        self.surface = nil
        self.pane = pane
        self.ledgerID = ledgerID
    }

    init(surface: SurfacePaneController, pane: UtilityPaneView, ledgerID: String) {
        self.controller = nil
        self.browser = nil
        self.surface = surface
        self.pane = pane
        self.ledgerID = ledgerID
    }
}

/// A socket request can outlive its caller while WebKit waits on a consent
/// sheet. This token makes completion/cancellation one-way, so a late Allow
/// cannot execute an abandoned browser operation.
private final class BrowserControlOperation {
    private let lock = NSLock()
    private var ended = false

    func claimCompletion() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !ended else { return false }
        ended = true
        return true
    }

    func cancel() {
        lock.lock()
        ended = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ended
    }
}

/// Bridges WebKit's callback automation into a cancellable voice task. It
/// resumes exactly once even when cancellation wins before the callback is
/// installed, and the same token prevents a late permission approval from
/// executing an abandoned page action.
private final class VoiceBrowserOperation: @unchecked Sendable {
    private let lock = NSLock()
    private var ended = false
    private var continuation: CheckedContinuation<String, Never>?

    func install(_ continuation: CheckedContinuation<String, Never>) {
        lock.lock()
        guard !ended else {
            lock.unlock()
            continuation.resume(returning: Self.cancelledResponse)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func complete(_ value: String) {
        lock.lock()
        guard !ended else { lock.unlock(); return }
        ended = true
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }

    func cancel() {
        lock.lock()
        guard !ended else { lock.unlock(); return }
        ended = true
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: Self.cancelledResponse)
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ended
    }

    private static let cancelledResponse = BrowserControlCodec.response(
        error: "cancelled", message: "Browser operation was cancelled.")
}

/// Manages windows, native tabs, and split panes. Every pane is a
/// self-contained TerminalSession; the delegate only does plumbing.
public final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate,
    NSGestureRecognizerDelegate
{
    override public init() {
        super.init()
        BundledTypography.registerInterfaceFont()
        FullDiskAccessAssistant.shared.applyInterfaceFont(config.interfaceFontFace)
        ScreenRecordingPermissionAssistant.shared.applyInterfaceFont(config.interfaceFontFace)
        installTitlebarDoubleClickMonitor()
        installModifierHintMonitor()
        installForegroundProcessMonitor()
        installRepoTipMonitor()
    }

    /// Install a local mouse monitor that turns a native-tab double-click (or
    /// a single-window titlebar double-click) into the rename UI.
    private func installTitlebarDoubleClickMonitor() {
        titlebarClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) {
            [weak self] event in
            guard let self else { return event }
            guard event.clickCount == 2,
                  let sourceWindow = event.window,
                  sourceWindow.tabbingIdentifier == "infinitty"
            else { return event }
            // The custom tab strip handles its own double-click rename. Here we
            // only cover a double-click on the native titlebar (single tab, or
            // empty titlebar area) → rename the active tab via the strip.
            guard self.eventIsInTitlebar(event, of: sourceWindow) else { return event }
            self.beginStripRename(for: sourceWindow)
            return nil
        }
    }

    private func installModifierHintMonitor() {
        modifierHintMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) {
            [weak self] event in
            self?.setShortcutHintModifiers(event.modifierFlags)
            return event
        }
        paneShortcutKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
            [weak self] event in
            guard let self else { return event }
            if let offset = TabNavigation.cycleOffset(
                keyCode: event.keyCode,
                modifiers: event.modifierFlags),
               NSApp.keyWindow?.firstResponder is TerminalView {
                if offset < 0 {
                    self.selectPreviousTab(event)
                } else {
                    self.selectNextTab(event)
                }
                return nil
            }
            // Digits act only while the hint overlay is up (the documented
            // hold-⇧⌥-then-press flow). A quick ⇧⌥digit chord is text input
            // on many layouts (€, °, …) and must keep reaching the pty.
            guard self.showPaneShortcutHints,
                  let number = PaneNavigation.shortcutNumber(
                    keyCode: event.keyCode,
                    modifiers: event.modifierFlags)
            else { return event }
            return self.selectPane(number: number, requireTerminalFocus: true) ? nil : event
        }
    }

    /// True when the mouse event landed in the titlebar/tab strip of `win`,
    /// including the bare-titlebar case where there's no visible strip but
    /// the top inset of the content view occupies the same role.
    private func eventIsInTitlebar(_ event: NSEvent, of win: NSWindow) -> Bool {
        let p = event.locationInWindow
        guard p.x >= 0, p.x <= win.frame.width,
              p.y >= 0, p.y <= win.frame.height
        else { return false }
        let contentTop = win.contentLayoutRect.maxY
        return p.y >= contentTop
    }

    private var config = AppConfig.load()
    private(set) var sessions: [TerminalSession] = []
    /// Durable, per-main-tab history for tracking pane structural changes
    /// across a crash. IDs are intentionally app-assigned rather than raw
    /// object pointers so successive records can be correlated.
    private let paneLifecycleLedger = PaneLifecycleLedger()
    private var paneLedgerTabIDs: [ObjectIdentifier: String] = [:]
    private var paneLedgerSessionTabs: [Int: String] = [:]
    private var nextPaneLedgerTabID = 1
    private var configWatcher: DispatchSourceFileSystemObject?
    private var reloadPending = false
    private var settings: NSWindowController?
    private let notch = NotchActivityController()
    private let collaborationInstanceID = UUID().uuidString.lowercased()
    private let appControl = AppControlServer()
    /// Canonical command state is transport-neutral: MCP, voice, and in-app
    /// agents all replay through the same request ids and revision counter.
    /// Socket requests arrive on multiple worker threads, so this bookkeeping
    /// is protected independently from AppKit mutations (which use `onMain`).
    private let appCommandStateLock = NSLock()
    private var appCommandRevision: UInt64 = 0
    private var appCommandReplays:
        [String: (fingerprint: String, response: String)] = [:]
    private var appCommandInFlight: [String: String] = [:]
    private var appCommandReplayOrder: [String] = []
    private static let maximumAppCommandReplays = 256
    /// A native tab group is the canonical window resource. Keep its id on
    /// every member tab so selecting another tab cannot change the window id.
    private var canonicalWindowIDsByTab: [ObjectIdentifier: String] = [:]
    private var nextCanonicalWindowID = 1
    private var canonicalVoiceDesiredEnabled: Bool?
    private lazy var appInstanceRegistry = AppInstanceRegistry(
        instanceID: collaborationInstanceID,
        socketPath: appControl.path)
    private let collaborationQueue = DispatchQueue(
        label: "com.infinitty.collaboration", qos: .userInitiated)
    private let orchestrationQueue = DispatchQueue(
        label: "com.infinitty.orchestration", qos: .userInitiated)
    private lazy var collaborationCoordinator = CollaborationCoordinatorClient(
        applicationSupportDirectory: collaborationSupportDirectory)
    private var presentedProposalIDs = Set<String>()
    private var provisioningProposalIDs = Set<String>()
    private let agentWorkspaceProvisioner = AgentWorkspaceProvisioner()
    var cloudRuntimeFactory:
        any CollaborationCloudRuntimeFactoryProtocol =
            CollaborationCloudRuntimeFactory()
    private var collaborationSupportDirectory: URL? {
        if let configured = ProcessInfo.processInfo.environment[
            "INFINITTY_COLLABORATION_SUPPORT_DIR"],
           !configured.isEmpty
        {
            return URL(fileURLWithPath: configured, isDirectory: true)
        }
        if NSClassFromString("XCTestCase") != nil {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "infinitty-app-tests-\(getpid())-\(collaborationInstanceID)",
                    isDirectory: true)
        }
        return nil
    }
    private var runQueues: [Int: RunCommandQueue] = [:] // session id -> request queue
    private var pendingLaunchCommands: [Int: String] = [:]
    private let updater = Updater()
    private var updateIndicators: [ObjectIdentifier: UpdateIndicatorView] = [:]
    private var sidebarToggleAccessories: [ObjectIdentifier: SidebarToggleAccessory] = [:]
    /// Per-window terminal chrome (custom tab strip + terminal body). The
    /// window's terminal column lives here; the code-view sidebar is a split
    /// beside it, so the strip never crosses the sidebar.
    private var terminalChromes: [ObjectIdentifier: TerminalChromeView] = [:]
    private var lastSelectedTabIndex: [ObjectIdentifier: Int] = [:]
    private var paneDragState: PaneDragState?
    private var channelConnectorDragState: ChannelConnectorDragState?
    private var channelPopover: NSPopover?
    /// Main-thread projection only. The authoritative room and its fsyncing
    /// event store stay on `collaborationQueue`.
    private var collaborationProjection = CollaborationSnapshot(
        revision: 0, channels: [])
    private var paneZoomStates: [ObjectIdentifier: PaneZoomState] = [:]
    private var paneZoomRestoreStates: [ObjectIdentifier: PaneZoomState] = [:]
    private var paneDividerAnimations: [ObjectIdentifier: PaneDividerAnimation] = [:]
    private var pendingSplitContext: (sourceView: NSView, vertical: Bool)?
    private var quickTerminalHotKey: GlobalHotKey?
    private lazy var quickTerminal: QuickTerminalController = {
        let controller = QuickTerminalController(
            config: config,
            makeWindow: { [weak self] in
                self?.makeTerminalWindow(role: .quickTerminal)
            },
            makeTab: { [weak self] window in
                self?.makeQuickTerminalTabContent(in: window)
            },
            sessionsInPage: { [weak self] page in
                self?.sessions.filter {
                    $0.view === page || $0.view.isDescendant(of: page)
                } ?? []
            })
        controller.onTabsChanged = { [weak self, weak controller] in
            guard let self, let window = controller?.window else { return }
            self.updateTitle(for: window)
            self.refreshPets()
            self.refreshShortcutHints()
        }
        controller.onCloseTabRequested = { [weak self] rootView, sessions in
            self?.closeQuickTerminalTab(rootView: rootView, sessions: sessions)
        }
        return controller
    }()
    /// Local mouse monitor that turns titlebar double-clicks into inline rename.
    private var titlebarClickMonitor: Any?
    private var modifierHintMonitor: Any?
    private var paneShortcutKeyMonitor: Any?
    private var foregroundProcessObserver: NSObjectProtocol?
    private var repoTipObserver: NSObjectProtocol?
    /// Repo roots the pet has already tipped about, per session id.
    private var petTipShownRoots: [Int: Set<String>] = [:]
    /// Rotation index so revisits of a root surface a different tip.
    private var petTipRotation: [String: Int] = [:]
    private var lastPetTipAt = Date.distantPast
    private var commandModifierHeld = false
    private var paneModifiersHeld = false
    private var showTabShortcutHints = false
    private var showPaneShortcutHints = false
    private var pendingTabHint: DispatchWorkItem?
    private var pendingPaneHint: DispatchWorkItem?
    /// Shell cwd for the first window — set from a folder argv (GitHub
    /// Desktop et al.) before run(), or by an open-folder event that arrives
    /// during launch.
    public var initialWorkingDirectory: String?
    private var launchCompleted = false

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // Accessibility is the shared semantic map for VoiceOver, built-in
        // voice/Chat targeting, and UI automation. Normalize every window as
        // it appears; live audits and voice scans refresh dynamic content too.
        AppAccessibilitySemantics.installWindowPreparation()
        // Voice: arm the push-to-talk shortcut, and bring the cursor companion
        // back if the user left it enabled.
        VoicePushToTalk.shared.install()
        if VoiceSettingsStore.shared.cursorEnabled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if let window = NSApp.keyWindow ?? NSApp.windows.first {
                    FloatingCursorIntegration.installIn(window)
                }
            }
        }

        // QA hook: open Settings straight away so a screenshot pass can
        // capture it without driving the menu.
        if ProcessInfo.processInfo.environment["INFINITTY_OPEN_SETTINGS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.openSettings(nil)
            }
        }
        // QA hook: open the assistant and submit a prompt, so a screenshot
        // pass can verify a real turn end to end without driving the UI.
        // The sidebar is preferred over the popover: it stays open long enough
        // to be looked at, and it is where the panel is actually used.
        if let prompt = ProcessInfo.processInfo.environment["INFINITTY_ASSISTANT_PROMPT"],
           !prompt.isEmpty {
            let useSidebar =
                ProcessInfo.processInfo.environment["INFINITTY_ASSISTANT_SIDEBAR"] == "1"
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                guard let self, let session = self.sessions.first else { return }
                if useSidebar, let win = session.view.window {
                    self.openUtilityPanel(.chat, in: win)
                } else {
                    self.presentPetAssistant(for: session)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    self.petAssistant(for: session).submitForQA(prompt)
                }
            }
        }
        signal(SIGPIPE, SIG_IGN)
        paneLifecycleLedger.start()
        appControl.contextualHandler = { [weak self] context, request in
            self?.handleContextualAppRequest(context, request)
                ?? "error: shutting down"
        }
        appControl.handler = { [weak self] request in
            self?.handleAppRequest(request) ?? "error: shutting down"
        }
        appControl.start()
        do {
            try appInstanceRegistry.register()
        } catch {
            PaneLog.log("ERROR instance registry unavailable: \(error)")
        }
        collaborationQueue.async { [weak self] in
            guard let self else { return }
            guard let snapshot = self.collaborationCoordinator.snapshot() else {
                return
            }
            DispatchQueue.main.async { [weak self] in
                self?.applyCollaborationProjection(snapshot)
            }
        }
        CodePalette.apply(config)
        ProviderPermissionPolicy.apply(config)
        // Don't apply interface font to native macOS menu bar - use system font
        openWindow(cwd: initialWorkingDirectory)
        launchCompleted = true
        watchConfigFile()
        configureQuickTerminalHotKey()
        _ = MCPConfiguration.reconcileExternalInstallation(
            enabled: config.mcpAutoRegister)
        configureSessionNotch()
        if config.notch { notch.show(display: config.notchDisplay) }
        if ProcessInfo.processInfo.environment["INFINITTY_SHOW_SETTINGS"] != nil {
            openSettings(nil) // UI testing hook
        }
        // Background launch: `open -g` or INFINITTY_NO_ACTIVATE keeps focus on
        // whatever you're doing — infinitty runs and is socket-drivable without
        // ever coming to the foreground.
        let environment = ProcessInfo.processInfo.environment
        let requestedPermissionProbes = VoiceComputerPermissionAccess
            .requestedCapabilities(arguments: CommandLine.arguments)
        if FullDiskAccessAssistant.launchAction(environment: environment) == .showExplicitly {
            DispatchQueue.main.async {
                FullDiskAccessAssistant.shared.show()
            }
        }
        switch ScreenRecordingPermissionAssistant.launchAction(environment: environment) {
        case .showExplicitly:
            DispatchQueue.main.async {
                ScreenRecordingPermissionAssistant.shared.show()
            }
        case .showAutomatically:
            if requestedPermissionProbes.isEmpty {
                NSApp.activate(ignoringOtherApps: true)
                DispatchQueue.main.async {
                    // At most one assistant per launch — the panels share a screen
                    // position, so stacking them would hide one behind the other.
                    // Full Disk Access leads: it gates the terminal's whole reason
                    // for existing, screen recording only gates pane capture.
                    if !FullDiskAccessAssistant.shared.showAutomaticallyIfNeeded() {
                        ScreenRecordingPermissionAssistant.shared.showAutomaticallyIfNeeded()
                    }
                }
            }
        case .none:
            break
        }
        // Explicit development/testing hook used by run-dev-app.sh. It is a
        // command-line opt-in so ordinary launches never produce a camera,
        // microphone, screen, or control prompt. Serialize requests so macOS
        // finishes one TCC sheet before the next one is presented.
        let permissionRequestPlan = VoiceComputerPermissionAccess.serializedRequestPlan(
            requestedPermissionProbes,
            isGranted: { VoiceComputerPermissionAccess.live.status($0).granted })
        if !permissionRequestPlan.isEmpty {
            Task { @MainActor in
                for capability in permissionRequestPlan {
                    _ = await VoiceComputerPermissionAccess.live.request(capability)
                }
            }
        }

        // Auto-check for updates (quiet — only lights the top-right indicator),
        // throttled to once per day.
        updater.onUpdateAvailable = { [weak self] release in
            self?.showUpdateIndicator(version: release.version)
        }
        let last = UserDefaults.standard.double(forKey: "lastUpdateCheck")
        let now = Date().timeIntervalSince1970
        if config.autoUpdate != "off",
           Updater.permitsUpdateChecks(for: Updater.currentVersion),
           now - last > 86_400 {
            UserDefaults.standard.set(now, forKey: "lastUpdateCheck")
            updater.check(userInitiated: false)
        }
    }

    @objc func checkForUpdates(_ sender: Any?) {
        updater.check(userInitiated: true)
    }

    @MainActor @objc func showScreenRecordingPermission(_ sender: Any?) {
        Task { @MainActor in
            let granted = await ScreenRecordingPermissionAssistant.shared.requestAccess()
            if !granted {
                ScreenRecordingPermissionAssistant.shared.show()
            }
        }
    }

    @objc func showFullDiskAccessPermission(_ sender: Any?) {
        FullDiskAccessAssistant.shared.show()
    }

    @objc func showAbout(_ sender: Any?) {
        let credits = NSMutableAttributedString()
        let center = NSMutableParagraphStyle()
        center.alignment = .center
        center.paragraphSpacing = 6
        let base: [NSAttributedString.Key: Any] = [
            .font: InterfaceTypography.appKitFont(
                family: config.interfaceFontFace, size: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: center,
        ]
        credits.append(NSAttributedString(
            string: "The agent-native GPU terminal for macOS.\nby Jason Kneen\n\n", attributes: base))
        func link(_ text: String, _ url: String) -> NSAttributedString {
            NSAttributedString(string: text, attributes: [
                .link: url,
                .font: InterfaceTypography.appKitFont(
                    family: config.interfaceFontFace, size: 11),
                .paragraphStyle: center,
            ])
        }
        credits.append(link("infinitty.ai", "https://infinitty.ai"))
        credits.append(NSAttributedString(string: "      ", attributes: base))
        credits.append(link("GitHub", "https://github.com/jasonkneen"))
        credits.append(NSAttributedString(string: "      ", attributes: base))
        credits.append(link("X", "https://x.com/jasonkneen"))

        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: credits,
            .applicationName: "infinitty",
            NSApplication.AboutPanelOptionKey(rawValue: "Copyright"): "© Jason Kneen",
        ])
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showUpdateIndicator(version: String) {
        for win in NSApp.windows where win.tabbingIdentifier == "infinitty" {
            guard let content = win.contentView,
                  updateIndicators[ObjectIdentifier(win)] == nil else { continue }
            let pill = UpdateIndicatorView(
                version: version, interfaceFontFamily: config.interfaceFontFace)
            pill.onClick = { [weak self] in self?.updater.showPendingPrompt() }
            let topInset = sessions.first { $0.view.window === win }?.renderer.topInsetPoints ?? 0
            pill.place(in: content, topInset: topInset)
            content.addSubview(pill)
            updateIndicators[ObjectIdentifier(win)] = pill
        }
    }

    @objc func openSettings(_ sender: Any?) {
        if settings == nil {
            let apply: (AppConfig) -> Void = { [weak self] newConfig in
                guard let self else { return }
                do {
                    try newConfig.saveAll() // writes infinitty.conf + settings.conf
                    self.reloadConfig() // instant apply; also re-arms the watcher
                } catch {
                    PaneLog.log("ERROR settings save failed; keeping active config: \(error)")
                }
            }
            // The ShadKit settings are opt-in until they have been looked
            // at in the real window; both take the same config and callback.
            settings = ShadcnChatFeature.usesShadcnSettings
                ? ShadcnSettingsWindowController(config: config, onSave: apply)
                : SettingsWindowController(config: config, onSave: apply)
        }
        settings?.showWindow(nil)
        settings?.window?.makeKeyAndOrderFront(nil)
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep a hidden session alive even when it is controlled only through
        // the menu or socket rather than a registered global shortcut.
        QuickTerminalResidency.shouldTerminateAfterLastWindowClosed(
            hasRegisteredHotKey: quickTerminalHotKey != nil,
            hasLiveSession: quickTerminal.hasLiveSession)
    }

    public func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        if !flag {
            openWindow(cwd: nil)
            return false
        }
        return true
    }

    /// Finder / `open -a Infinitty <folder>` / folder dropped on the Dock
    /// icon: open a tab there (a file opens at its parent directory). Events
    /// that arrive before launch finishes seed the first window instead.
    public func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.isFileURL {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
                continue
            }
            let dir = isDir.boolValue ? url.path : (url.path as NSString).deletingLastPathComponent
            if launchCompleted {
                openTab(cwd: dir)
                NSApp.activate(ignoringOtherApps: true)
            } else {
                initialWorkingDirectory = dir
            }
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        quickTerminalHotKey = nil
        pendingTabHint?.cancel()
        pendingPaneHint?.cancel()
        if let titlebarClickMonitor { NSEvent.removeMonitor(titlebarClickMonitor) }
        if let modifierHintMonitor { NSEvent.removeMonitor(modifierHintMonitor) }
        if let paneShortcutKeyMonitor { NSEvent.removeMonitor(paneShortcutKeyMonitor) }
        if let repoTipObserver {
            NotificationCenter.default.removeObserver(repoTipObserver)
        }
        if let foregroundProcessObserver {
            NotificationCenter.default.removeObserver(foregroundProcessObserver)
        }
        appInstanceRegistry.unregister()
        appControl.stop()
        // `shutdown()` stops PTYs without necessarily calling `onExited`, so
        // close registered main tabs explicitly before emitting the clean end
        // marker. Otherwise a normal quit would resemble a crash in the log.
        for win in NSApp.windows where paneLedgerTabIDs[ObjectIdentifier(win)] != nil {
            closePaneLedgerTab(
                for: win, reason: "application-terminate", origin: "application-terminate")
        }
        for s in sessions { s.shutdown() }
        paneLifecycleLedger.finish()
    }

    public func applicationWillResignActive(_ notification: Notification) {
        setShortcutHintModifiers([])
    }

    // MARK: - session plumbing

    private func createSession(
        scale: CGFloat,
        usesSharedWindowSurface: Bool = false
    ) -> TerminalSession {
        let s = TerminalSession(config: config, scale: scale)
        if usesSharedWindowSurface {
            s.renderer.setUsesSharedWindowSurface(true)
        }
        s.view.paneTitle = s.title
        s.control.reloadHandler = { [weak self] in
            DispatchQueue.main.async { self?.reloadConfig() }
        }
        let channelBridge = TerminalChannelSessionBridge(
            coordinator: collaborationCoordinator,
            queue: collaborationQueue,
            endpointProvider: { [weak self, weak s] in
                guard let self, let s else { return nil }
                return self.terminalChannelEndpoint(for: s)
            },
            registrationProvider: { [weak s] in s?.channelRegistration },
            registrationSetter: { [weak s] value in
                s?.setChannelRegistration(value)
            },
            systemActor: CollaborationActor(
                id: "system:\(collaborationInstanceID)",
                kind: .system,
                displayName: "Infinitty"),
            onSnapshot: { [weak self] snapshot in
                DispatchQueue.main.async {
                    self?.applyCollaborationProjection(snapshot)
                }
            },
            onRegistered: { [weak self, weak s] registration in
                DispatchQueue.main.async {
                    guard let self, let s,
                          self.sessions.contains(where: { $0 === s })
                    else { return }
                    s.view.paneTitle = self.paneHeaderTitle(for: s)
                    self.quickTerminal.setTitle(
                        self.paneHeaderTitle(for: s),
                        for: s)
                    if let window = s.view.window {
                        self.updateTitle(for: window)
                        self.refreshTabStrips(in: window)
                    }
                    self.appControl.broadcast([
                        "event": "agent-registered",
                        "pane": s.id,
                        "name": registration.displayName,
                        "provider": registration.provider ?? "",
                    ])
                }
            },
            onUnregistered: { [weak self, weak s] in
                DispatchQueue.main.async {
                    guard let self, let s else { return }
                    // A managed MCP process can disappear while its CLI stays
                    // foreground. Re-run detection so the visual host takes
                    // ownership again instead of leaving the pane unregistered
                    // until the next process transition.
                    self.updateAgentSessionName(for: s)
                    s.view.paneTitle = self.paneHeaderTitle(for: s)
                    self.quickTerminal.setTitle(
                        self.paneHeaderTitle(for: s),
                        for: s)
                    if let window = s.view.window {
                        self.updateTitle(for: window)
                        self.refreshTabStrips(in: window)
                    }
                    self.appControl.broadcast([
                        "event": "agent-unregistered",
                        "pane": s.id,
                    ])
                }
            },
            onMessage: { [weak self, weak s] channelID, messageID in
                DispatchQueue.main.async {
                    guard let self, let s else { return }
                    self.appControl.broadcast([
                        "event": "channel-message",
                        "channelId": channelID,
                        "messageId": messageID,
                        "pane": s.id,
                    ])
                }
            })
        s.control.channelContextHandler = { channelBridge.context() }
        s.control.channelRegisterHandler = {
            channelBridge.register($0, peerProcessID: $1)
        }
        s.control.channelPostHandler = { channelBridge.post($0) }
        s.control.channelUnregisterHandler = {
            channelBridge.unregister($0, peerProcessID: $1)
        }
        s.onExited = { [weak self] session in self?.sessionDidExit(session) }
        s.onTitleChanged = { [weak self] session in
            guard let win = session.view.window else { return }
            let title = self?.paneHeaderTitle(for: session) ?? session.title
            session.view.paneTitle = title
            self?.quickTerminal.setTitle(title, for: session)
            self?.updateTitle(for: win)
            self?.appControl.broadcast(["event": "title", "pane": session.id, "title": session.title])
        }
        s.view.onFocus = { [weak self, weak s] in
            guard let self, let s, let win = s.view.window else { return }
            self.updatePaneSelection(in: win, focused: s.view)
            self.quickTerminal.setFocusedSession(s)
            self.updateTitle(for: win)
            self.refreshUtilityPanels(for: s, in: win)
        }
        s.view.onPetClick = { [weak self, weak s] in
            guard let self, let s else { return }
            self.presentPetAssistant(for: s)
        }
        s.view.onPetScaleChange = { [weak self] scale in
            self?.changePetScale(to: scale)
        }
        s.view.onPetHideUntilNeeded = { [weak self] in
            self?.hidePetUntilNeeded()
        }
        s.view.onPetKeepVisible = { [weak self] in
            self?.keepPetVisible()
        }
        s.view.onPaneRename = { [weak self, weak s] name in
            guard let self, let s else { return }
            s.paneTitleOverride = name
            s.view.paneTitle = self.paneHeaderTitle(for: s)
            self.updateCollaborationMembership(for: s.view)
        }
        // Inline ghost text already shows completions; echoing every hint as
        // a pet bubble was noise. Pet bubbles now carry repo-mined tips
        // (installRepoTipMonitor) and assistant notifications only.
        s.view.onSplitRight = { [weak self, weak s] in
            guard let self, let s else { return }
            self.splitTerminal(relativeTo: s.view, vertical: true)
        }
        s.view.onSplitDown = { [weak self, weak s] in
            guard let self, let s else { return }
            self.splitTerminal(relativeTo: s.view, vertical: false)
        }
        s.view.onChooseSplitRight = { [weak self, weak s] in
            guard let self, let s else { return }
            self.showSplitChooser(sourceView: s.view, vertical: true)
        }
        s.view.onChooseSplitDown = { [weak self, weak s] in
            guard let self, let s else { return }
            self.showSplitChooser(sourceView: s.view, vertical: false)
        }
        s.view.onTogglePaneZoom = { [weak self, weak s] in
            guard let self, let s else { return }
            self.togglePaneZoom(for: s)
        }
        s.view.onClosePane = { [weak self, weak s] in
            guard let self, let s else { return }
            let running = ForegroundProcessTracker.runningProcesses(in: [s])
            if !running.isEmpty {
                let alert = ForegroundProcessTracker.closeConfirmationAlert(
                    for: running.map(\.info))
                guard alert.runModal() == .alertSecondButtonReturn else { return }
            }
            if let win = s.view.window {
                self.recordPaneLedgerNote(
                    in: win, paneID: self.paneLedgerTerminalID(s),
                    reason: "close-requested", origin: "pane-header-close")
            }
            s.terminate() // EOF path handles pane/tab teardown
        }
        s.view.onPaneDragBegan = { [weak self, weak s] point in
            guard let self, let s else { return }
            self.beginPaneDrag(sourceView: s.view, title: s.title, at: point)
        }
        s.view.onPaneDragMoved = { [weak self] point in
            self?.updatePaneDrag(at: point)
        }
        s.view.onPaneDragEnded = { [weak self] point, cancelled in
            self?.endPaneDrag(at: point, cancelled: cancelled)
        }
        s.view.onChannelActivate = { [weak self, weak s] in
            guard let self, let s else { return }
            self.activateChannel(for: s.view)
        }
        s.view.onChannelDragBegan = { [weak self, weak s] point in
            guard let self, let s else { return }
            self.beginChannelConnectorDrag(sourceView: s.view, at: point)
        }
        s.view.onChannelDragMoved = { [weak self] point in
            self?.updateChannelConnectorDrag(at: point)
        }
        s.view.onChannelDragEnded = { [weak self] point, cancelled in
            self?.endChannelConnectorDrag(at: point, cancelled: cancelled)
        }
        s.terminal.onMarker = { [weak self, weak s] kind, exit in
            guard let self, let s else { return }
            let command = kind == UInt8(ascii: "C") ? s.terminal.lastCommandLine() : nil
            DispatchQueue.main.async {
                self.notch.handleMarker(kind: kind, exitCode: exit, commandLine: command)
                if kind == UInt8(ascii: "A") || kind == UInt8(ascii: "B") {
                    self.flushPendingLaunchCommand(for: s)
                }
                if kind == UInt8(ascii: "C") {
                    s.petAnimator?.commandStarted()
                    s.processTracker?.poke()
                }
                if kind == UInt8(ascii: "D") {
                    s.petAnimator?.commandEnded(exitCode: exit)
                    if let queue = self.runQueues[s.id], !queue.isEmpty {
                        // Capture output at the same marker that owns it.
                        // A following queued command may finish before the
                        // waiting socket thread is scheduled again.
                        let output = s.terminal.lastCommandOutput() ?? ""
                        let nextCommand = queue.completeHead(
                            exitCode: exit, output: output)
                        if queue.isEmpty { self.runQueues[s.id] = nil }
                        if let nextCommand {
                            s.view.showAgentGlow()
                            s.pty.write(Array(nextCommand.utf8) + [0x0D])
                        }
                    }
                    s.processTracker?.poke()
                }
                self.appControl.broadcast([
                    "event": "marker", "pane": s.id,
                    "kind": String(UnicodeScalar(kind)), "exit": exit,
                ])
            }
        }
        s.onTodosChanged = { [weak self] session in
            self?.appControl.broadcast([
                "event": "todos", "pane": session.id,
                "total": session.todos.count,
                "done": session.todos.filter(\.done).count,
            ])
        }
        sessions.append(s)
        DispatchQueue.main.async { [weak self] in
            self?.refreshCollaborationProjection()
        }
        appControl.broadcast(["event": "pane-opened", "pane": s.id])
        return s
    }

    private func installForegroundProcessMonitor() {
        foregroundProcessObserver = NotificationCenter.default.addObserver(
            forName: ForegroundProcessTracker.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let tracker = notification.object as? ForegroundProcessTracker,
                  let session = self.sessions.first(where: { $0.processTracker === tracker })
            else { return }
            self.updateAgentSessionName(for: session)
            session.view.paneTitle = self.paneHeaderTitle(for: session)
            if let win = session.view.window {
                self.updateTitle(for: win)
                self.refreshTabStrips(in: win)
            }
            // Foreground-process transitions are how agents observe "a CLI
            // (claude, codex, vim…) started or finished" in a pane. An empty
            // name means the pane returned to its shell prompt.
            let process = session.processTracker?.current
            let isShell = process == nil || process?.pid == session.pty.pid
            self.appControl.broadcast([
                "event": "process", "pane": session.id,
                "name": isShell ? "" : (process?.rawName ?? ""),
                "displayName": isShell ? "" : (process?.displayName ?? ""),
            ])
        }
    }

    private func paneHeaderTitle(for session: TerminalSession) -> String {
        if let override = session.paneTitleOverride, !override.isEmpty {
            return override
        }
        if let registered = session.channelRegistration {
            return registered.displayName
        }
        if let agentName = session.agentSessionName { return agentName }
        guard let process = session.processTracker?.current,
              process.pid != session.pty.pid else { return session.title }
        return "\(session.title) — \(process.displayName)"
    }

    /// Keep `agentSessionName` in sync with the pane's foreground process:
    /// set a generated name the moment an agent CLI appears, upgrade it to the
    /// real Claude session title once the transcript exists, clear it when the
    /// pane returns to its shell.
    private func updateAgentSessionName(for session: TerminalSession) {
        let process = session.processTracker?.current
        guard let process, process.pid != session.pty.pid,
              let provider = AgentSessionNaming.provider(
                  forProcessName: "\(process.displayName) \(process.rawName)")
        else {
            if session.channelRegistration?.lifetimeToken == nil,
               session.channelRegistration != nil
            {
                _ = session.control.channelUnregisterHandler?("", getpid())
            }
            session.agentSessionName = nil
            return
        }
        let agent = provider
        if let registration = session.channelRegistration,
           registration.lifetimeToken == nil,
           registration.provider != provider
        {
            _ = session.control.channelUnregisterHandler?("", getpid())
            session.agentSessionName = nil
        }
        let needsSessionName = session.agentSessionName == nil
        let cwd = session.currentDirectory()
        if needsSessionName {
            session.agentSessionName = AgentSessionNaming.fallbackName(agent: agent, cwd: cwd)
        }
        if session.channelRegistration == nil {
            let payload: [String: Any] = [
                "v": 1,
                "displayName": AgentSessionNaming.registrationDisplayName(
                    forProvider: provider, ordinal: session.id),
                "role": "terminal agent",
                "provider": provider,
                "capabilities": ["channel.receive", "channel.send"],
            ]
            if let encoded = BrowserControlCodec.encode(payload) {
                _ = session.control.channelRegisterHandler?(encoded, process.pid)
            }
        }
        guard needsSessionName, agent == "claude", let cwd else { return }
        // The transcript appears only after the first prompt is sent; probe a
        // few times, accepting any session file modified since just before
        // the CLI was detected.
        let started = Date().addingTimeInterval(-120)
        for delay: TimeInterval in [4, 15, 40] {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
                [weak self, weak session] in
                guard let title = AgentSessionNaming.claudeSessionTitle(
                    cwd: cwd, startedAfter: started) else { return }
                DispatchQueue.main.async {
                    guard let self, let session,
                          session.agentSessionName != nil else { return }
                    let named = "\(agent) · \(title)"
                    guard session.agentSessionName != named else { return }
                    session.agentSessionName = named
                    session.view.paneTitle = self.paneHeaderTitle(for: session)
                    if let win = session.view.window {
                        self.updateTitle(for: win)
                        self.refreshTabStrips(in: win)
                    }
                }
            }
        }
    }

    private func focusedSession() -> TerminalSession? {
        guard let win = NSApp.keyWindow else { return nil }
        return focusedSession(in: win)
    }

    private func focusedSession(in win: NSWindow) -> TerminalSession? {
        guard let view = win.firstResponder as? TerminalView else { return nil }
        return sessions.first { $0.view === view }
    }

    private func activeSessions(in win: NSWindow) -> [TerminalSession] {
        if win === quickTerminal.window { return quickTerminal.activeSessions }
        return sessions.filter { $0.view.window === win }
    }

    private func sessions(in win: NSWindow, rootedAt root: NSView?) -> [TerminalSession] {
        guard let root else { return activeSessions(in: win) }
        return sessions.filter {
            $0.view === root || $0.view.isDescendant(of: root)
        }
    }

    /// Resolve the terminal context owned by a pane. Chat must follow its
    /// attached assistant even when another terminal happens to be focused.
    private func sourceSession(relativeTo sourceView: NSView, in win: NSWindow) -> TerminalSession? {
        let root = terminalRoot(of: win, containing: sourceView)
        let candidates = sessions(in: win, rootedAt: root)
        if let record = utilityRecord(forPane: sourceView),
           record.kind == .chat,
           let assistant = record.assistant,
           let attached = candidates.first(where: { assistant.isAttached(to: $0) }) {
            return attached
        }
        if let terminal = sourceView as? TerminalView,
           let exact = candidates.first(where: { $0.view === terminal }) {
            return exact
        }
        if let focused = focusedSession(in: win),
           candidates.contains(where: { $0 === focused }) {
            return focused
        }
        return candidates.first
    }

    // MARK: - pane lifecycle ledger

    /// Each standard NSWindow is one native main tab. Keep an app-assigned ID
    /// for its whole lifetime so the structural log is not tied to a reused
    /// memory address or window number.
    private func paneLedgerTabID(
        for win: NSWindow, createIfNeeded: Bool = false
    ) -> String? {
        let key = ObjectIdentifier(win)
        if let id = paneLedgerTabIDs[key] { return id }
        guard createIfNeeded, win.tabbingIdentifier == "infinitty" else { return nil }
        let id = "tab-\(nextPaneLedgerTabID)"
        nextPaneLedgerTabID += 1
        paneLedgerTabIDs[key] = id
        return id
    }

    private func paneLedgerTerminalID(_ session: TerminalSession) -> String {
        "terminal:\(session.id)"
    }

    private func paneLedgerPaneID(
        for view: NSView,
        exitingSession: TerminalSession? = nil
    ) -> String {
        if let terminal = view as? TerminalView {
            if let exitingSession, terminal === exitingSession.view {
                return paneLedgerTerminalID(exitingSession)
            }
            if let session = sessions.first(where: { $0.view === terminal }) {
                return paneLedgerTerminalID(session)
            }
        }
        if let utility = view as? UtilityPaneView {
            return utilityRecord(forPane: utility)?.ledgerID ?? utility.kind.rawValue
        }
        return "unknown"
    }

    private func paneLedgerTopology(
        in win: NSWindow,
        exitingSession: TerminalSession? = nil
    ) -> String {
        guard let root = terminalRoot(of: win) else { return "-" }
        func describe(_ view: NSView) -> String {
            if let split = view as? NSSplitView {
                let axis = split.isVertical ? "V" : "H"
                return "\(axis)[\(split.arrangedSubviews.map(describe).joined(separator: ","))]"
            }
            if view is TerminalView || view is UtilityPaneView {
                return paneLedgerPaneID(for: view, exitingSession: exitingSession)
            }
            let children = view.subviews
            if children.count == 1 { return describe(children[0]) }
            return children.isEmpty
                ? "container"
                : "container[\(children.map(describe).joined(separator: ","))]"
        }
        return describe(root)
    }

    private func registerPaneLedgerTab(for win: NSWindow, session: TerminalSession) {
        let key = ObjectIdentifier(win)
        let hadTabID = paneLedgerTabIDs[key] != nil
        guard let tabID = paneLedgerTabID(for: win, createIfNeeded: true) else { return }
        if !hadTabID {
            paneLifecycleLedger.openTab(
                tabID, reason: "main-tab-created", origin: "window-factory",
                topology: paneLedgerTopology(in: win))
        }
        paneLedgerSessionTabs[session.id] = tabID
        paneLifecycleLedger.addPane(
            tabID: tabID, paneID: paneLedgerTerminalID(session), reason: "initial-pane",
            origin: "window-factory", topology: paneLedgerTopology(in: win))
    }

    private func recordPaneLedgerTerminalAdded(
        _ session: TerminalSession,
        in win: NSWindow,
        reason: String,
        origin: String,
        sourceView: NSView,
        vertical: Bool
    ) {
        guard let tabID = paneLedgerTabID(for: win) else { return }
        paneLedgerSessionTabs[session.id] = tabID
        paneLifecycleLedger.addPane(
            tabID: tabID, paneID: paneLedgerTerminalID(session), reason: reason, origin: origin,
            sourcePaneID: paneLedgerPaneID(for: sourceView),
            axis: vertical ? "vertical" : "horizontal", topology: paneLedgerTopology(in: win))
    }

    private func recordPaneLedgerTerminalRemoved(
        _ session: TerminalSession,
        in win: NSWindow?,
        reason: String,
        origin: String
    ) {
        guard let tabID = paneLedgerSessionTabs.removeValue(forKey: session.id) else { return }
        paneLifecycleLedger.removePane(
            tabID: tabID, paneID: paneLedgerTerminalID(session), reason: reason, origin: origin,
            topology: win.map { paneLedgerTopology(in: $0, exitingSession: session) } ?? "-")
    }

    private func recordPaneLedgerUtilityAdded(
        paneID: String,
        in win: NSWindow,
        reason: String,
        origin: String,
        sourceView: NSView?,
        vertical: Bool
    ) {
        guard let tabID = paneLedgerTabID(for: win) else { return }
        paneLifecycleLedger.addPane(
            tabID: tabID, paneID: paneID, reason: reason, origin: origin,
            sourcePaneID: sourceView.map { paneLedgerPaneID(for: $0) },
            axis: sourceView == nil ? nil : (vertical ? "vertical" : "horizontal"),
            topology: paneLedgerTopology(in: win))
    }

    private func recordPaneLedgerUtilityRemoved(
        paneID: String,
        in win: NSWindow,
        reason: String,
        origin: String
    ) {
        guard let tabID = paneLedgerTabID(for: win) else { return }
        paneLifecycleLedger.removePane(
            tabID: tabID, paneID: paneID, reason: reason, origin: origin,
            topology: paneLedgerTopology(in: win))
    }

    private func recordPaneLedgerNote(
        in win: NSWindow,
        paneID: String? = nil,
        reason: String,
        origin: String,
        sourcePaneID: String? = nil,
        axis: String? = nil
    ) {
        guard let tabID = paneLedgerTabID(for: win) else { return }
        paneLifecycleLedger.note(
            tabID: tabID, paneID: paneID, reason: reason, origin: origin,
            sourcePaneID: sourcePaneID, axis: axis, topology: paneLedgerTopology(in: win))
    }

    private func recordPaneLedgerFailure(
        in win: NSWindow,
        paneID: String? = nil,
        reason: String,
        origin: String
    ) {
        guard let tabID = paneLedgerTabID(for: win) else { return }
        paneLifecycleLedger.failure(
            tabID: tabID, paneID: paneID, reason: reason, origin: origin,
            topology: paneLedgerTopology(in: win))
    }

    private func closePaneLedgerTab(
        for win: NSWindow,
        reason: String,
        origin: String
    ) {
        let key = ObjectIdentifier(win)
        guard let tabID = paneLedgerTabIDs[key] else { return }
        paneLifecycleLedger.closeTab(
            tabID, reason: reason, origin: origin, topology: paneLedgerTopology(in: win))
        paneLedgerTabIDs.removeValue(forKey: key)
        let sessionIDs = paneLedgerSessionTabs.compactMap { id, mappedTabID in
            mappedTabID == tabID ? id : nil
        }
        for sessionID in sessionIDs { paneLedgerSessionTabs.removeValue(forKey: sessionID) }
    }

    /// Bring `session`'s pane to the front within its window and make it first
    /// responder after tab or pane navigation.
    private func focusPane(for session: TerminalSession) {
        restorePaneZoom(revealing: session.view)
        guard let win = session.view.window else { return }
        selectTabWindow(win, from: win)
        win.makeFirstResponder(session.view)
        win.makeKeyAndOrderFront(nil)
    }

    private func focusSession(_ session: TerminalSession) {
        restorePaneZoom(revealing: session.view)
        if quickTerminal.contains(session) {
            _ = quickTerminal.focus(session)
        } else {
            focusPane(for: session)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func panesInVisualOrder(in win: NSWindow) -> [TerminalSession] {
        var views: [TerminalView] = []
        func collect(from view: NSView) {
            if let terminal = view as? TerminalView {
                views.append(terminal)
                return
            }
            if let split = view as? NSSplitView {
                split.arrangedSubviews.forEach { collect(from: $0) }
            } else {
                view.subviews.forEach { collect(from: $0) }
            }
        }
        let root = terminalRoot(of: win)
        if let root { collect(from: root) }
        return views.compactMap { view in sessions.first { $0.view === view } }
    }

    private func paneLeafViews(
        in win: NSWindow,
        rootedAt explicitRoot: NSView? = nil
    ) -> [NSView] {
        var result: [NSView] = []
        func collect(_ view: NSView) {
            if view is TerminalView || view is UtilityPaneView {
                result.append(view)
                return
            }
            if let split = view as? NSSplitView {
                split.arrangedSubviews.forEach(collect)
            } else {
                view.subviews.forEach(collect)
            }
        }
        if let root = explicitRoot ?? terminalRoot(of: win) { collect(root) }
        return result
    }

    /// A surviving Chat pane owns its conversation. If its source terminal
    /// exits, preserve any assistant still mounted on a Chat leaf; a remaining
    /// or newly-created terminal rebinds below.
    private func retainChatAssistantAfterTerminalExit(
        _ assistant: PetAssistant?, in win: NSWindow, rootedAt root: NSView? = nil
    ) {
        guard let assistant else { return }
        let stillMounted = utilityRecords(in: win, rootedAt: root).contains {
            $0.kind == .chat && $0.assistant === assistant
        }
        // A mounted Chat still needs the old identity long enough for
        // migrateUtilityPanels to recognize and rebind it. An unowned pet
        // assistant has reached its final owner and must release every keyed
        // backend conversation rather than merely dropping its terminal.
        if !stillMounted { assistant.invalidate() }
    }

    /// Terminal focus updates Files, but a Chat pane keeps the terminal it was
    /// created against. Merely clicking another terminal must not silently
    /// change that conversation's cwd, history, or tool target.
    private func refreshUtilityPanels(
        for session: TerminalSession, in win: NSWindow, rootedAt root: NSView? = nil
    ) {
        let owningRoot = root ?? terminalRoot(of: win, containing: session.view)
        for record in utilityRecords(in: win, rootedAt: owningRoot) where record.kind != .chat {
            record.controller?.track(session: session)
        }
    }

    /// Only chats actually attached to an exiting terminal migrate to its
    /// replacement. Chats bound to other sibling terminals remain untouched.
    private func migrateUtilityPanels(
        from previous: TerminalSession, to replacement: TerminalSession?,
        in win: NSWindow, rootedAt root: NSView? = nil
    ) {
        if let replacement {
            refreshUtilityPanels(for: replacement, in: win, rootedAt: root)
        }
        for record in utilityRecords(in: win, rootedAt: root) where record.kind == .chat {
            guard let assistant = record.assistant,
                  assistant.isAttached(to: previous) else { continue }
            if let replacement {
                bindAssistant(assistant, to: replacement)
                record.controller?.track(session: replacement)
            } else {
                assistant.detach()
            }
            record.controller?.attachAssistant(assistant)
        }
    }

    private func focusedPaneLeaf(in win: NSWindow) -> NSView? {
        guard let responder = win.firstResponder as? NSView else {
            return focusedSession(in: win)?.view
        }
        return paneLeafViews(in: win).first {
            responder === $0 || responder.isDescendant(of: $0)
        }
    }

    private func updatePaneSelection(
        in win: NSWindow, focused: NSView?, rootedAt root: NSView? = nil
    ) {
        for pane in paneLeafViews(in: win, rootedAt: root) {
            let selected = pane === focused
            (pane as? TerminalView)?.setPaneSelected(selected)
            (pane as? UtilityPaneView)?.setPaneSelected(selected)
        }
    }

    private func setShortcutHintModifiers(_ modifiers: NSEvent.ModifierFlags) {
        let relevant = modifiers.shortcutModifiers
        setHintChordHeld(
            relevant == .command,
            held: \.commandModifierHeld,
            pending: \.pendingTabHint,
            show: \.showTabShortcutHints)
        setHintChordHeld(
            relevant == [.shift, .option],
            held: \.paneModifiersHeld,
            pending: \.pendingPaneHint,
            show: \.showPaneShortcutHints)
    }

    /// Hints appear after a short hold (so plain shortcut chords don't
    /// flash them) and clear the moment the chord is released.
    private func setHintChordHeld(
        _ nowHeld: Bool,
        held: ReferenceWritableKeyPath<AppDelegate, Bool>,
        pending: ReferenceWritableKeyPath<AppDelegate, DispatchWorkItem?>,
        show: ReferenceWritableKeyPath<AppDelegate, Bool>
    ) {
        guard nowHeld != self[keyPath: held] else { return }
        self[keyPath: held] = nowHeld
        self[keyPath: pending]?.cancel()
        self[keyPath: pending] = nil
        if nowHeld {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self[keyPath: held] else { return }
                self[keyPath: show] = true
                self.refreshShortcutHints()
            }
            self[keyPath: pending] = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
        } else if self[keyPath: show] {
            self[keyPath: show] = false
            refreshShortcutHints()
        }
    }

    /// Tracks whether the last refresh left hint chrome (pane badges, ⌘N
    /// title prefixes) applied somewhere, so the app-wide clearing sweep can
    /// be skipped on the frequent tab/pane churn that happens with no
    /// modifiers held.
    private var shortcutHintsApplied = false

    private func refreshShortcutHints() {
        let showingAny = showTabShortcutHints || showPaneShortcutHints
        guard showingAny || shortcutHintsApplied else { return }
        shortcutHintsApplied = showingAny
        var windows: [NSWindow] = []
        var seen = Set<ObjectIdentifier>()
        for session in sessions {
            session.view.setPaneShortcutHint(number: nil)
            session.view.setPaneShortcutSelectionHighlighted(false)
            if let win = session.view.window,
               seen.insert(ObjectIdentifier(win)).inserted {
                windows.append(win)
            }
        }
        windows.forEach(updateTitle)

        guard showPaneShortcutHints, let win = NSApp.keyWindow else { return }
        for (index, pane) in panesInVisualOrder(in: win).prefix(9).enumerated() {
            pane.view.setPaneShortcutHint(number: index + 1)
        }
        (win.firstResponder as? TerminalView)?
            .setPaneShortcutSelectionHighlighted(true)
    }

    /// macOS centers the native traffic lights in the ~28pt titlebar, but our
    /// tab strip is taller than that, so they sit high above the tabs. Drop them
    /// onto the same axis as the tab capsules — the axis the custom
    /// `TrafficLightsView` also uses, so both light styles agree.
    ///
    /// This is the single authority on that Y. AppKit re-lays the titlebar out
    /// on creation, resize, key/main changes and full-screen transitions, and
    /// every one of those resets the buttons to the native height, so all of
    /// them call back here.
    func centerTrafficLights(in window: NSWindow) {
        guard config.trafficLights == "circle" else { return }
        let buttons: [NSView] = [.closeButton, .miniaturizeButton, .zoomButton]
            .compactMap { window.standardWindowButton($0) }
        guard let container = buttons.first?.superview else { return }
        // Derive the axis from the window's top edge, not from the container's
        // own bounds: the titlebar container's height and origin vary by macOS
        // version, so measuring against it drifts silently.
        let axisInWindow = window.frame.height - TerminalTabStripView.tabCenterFromTop
        let axis = container.convert(NSPoint(x: 0, y: axisInWindow), from: nil).y
        for button in buttons {
            let target = (axis - button.frame.height / 2).rounded()
            guard abs(button.frame.origin.y - target) > 0.5 else { continue }
            button.frame.origin.y = target
        }
    }

    /// Reassert after AppKit's own titlebar layout pass has run. Calling
    /// `centerTrafficLights` alone during window creation or a full-screen
    /// transition is lost, because AppKit lays the buttons out afterwards.
    func scheduleTrafficLightCentering(in window: NSWindow) {
        centerTrafficLights(in: window)
        DispatchQueue.main.async { [weak window] in
            guard let window else { return }
            self.centerTrafficLights(in: window)
        }
    }

    public func windowDidResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        centerTrafficLights(in: window)
    }

    public func windowDidBecomeMain(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        centerTrafficLights(in: window)
    }

    public func windowDidResignMain(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        centerTrafficLights(in: window)
    }

    public func windowDidEnterFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        scheduleTrafficLightCentering(in: window)
    }

    public func windowDidExitFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        scheduleTrafficLightCentering(in: window)
    }

    private var canUseNativeWindowTabs: Bool {
        Bundle.main.bundleIdentifier?.isEmpty == false
    }

    private func tabWindows(for window: NSWindow) -> [NSWindow] {
        guard canUseNativeWindowTabs else { return [window] }
        return window.tabbedWindows ?? [window]
    }

    private func selectedTabWindow(for window: NSWindow) -> NSWindow {
        guard canUseNativeWindowTabs else { return window }
        return window.tabGroup?.selectedWindow ?? window
    }

    private func selectTabWindow(_ target: NSWindow, from window: NSWindow) {
        guard canUseNativeWindowTabs else { return }
        window.tabGroup?.selectedWindow = target
    }

    private func tabGroupID(for window: NSWindow) -> ObjectIdentifier? {
        guard canUseNativeWindowTabs else { return nil }
        return window.tabGroup.map(ObjectIdentifier.init)
    }

    /// Native tab windows remain alive when another tab is selected. Keep the
    /// selected tab's renderer active and park every hidden tab's display link;
    /// otherwise background PTY output still drives full snapshots and Metal
    /// frames, eventually starving the active tab and keyboard.
    private func updateRendererVisibility(in window: NSWindow) {
        guard window.tabbingIdentifier == "infinitty",
              window !== quickTerminal.window else { return }
        let tabs = tabWindows(for: window)
        let selected = selectedTabWindow(for: window)
        for tab in tabs {
            let enabled = tab === selected && !tab.isMiniaturized
            for session in sessions(in: tab, rootedAt: nil) {
                session.renderer.setRenderingEnabled(
                    enabled && !session.view.isHiddenOrHasHiddenAncestor)
            }
        }
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        if let win = notification.object as? NSWindow,
           win.tabbingIdentifier == "infinitty" {
            centerTrafficLights(in: win)
            refreshTabStrips(in: win)
            updateRendererVisibility(in: win)
        }
        guard showPaneShortcutHints else { return }
        refreshShortcutHints()
    }

    @objc func focusPaneLeft(_ sender: Any?) { focusPane(in: .left) }
    @objc func focusPaneRight(_ sender: Any?) { focusPane(in: .right) }
    @objc func focusPaneUp(_ sender: Any?) { focusPane(in: .up) }
    @objc func focusPaneDown(_ sender: Any?) { focusPane(in: .down) }

    private func focusPane(in direction: PaneFocusDirection) {
        guard let target = paneTarget(in: direction) else {
            // The ⇧⌥arrow menu equivalents match even when there is nothing
            // to focus. Terminal panes still own this application shortcut,
            // so suppress it at an edge rather than leaking an escape sequence
            // to the pty. Non-terminal editors retain their selection command.
            if PaneNavigation.shouldForwardUnmatchedArrow(
                terminalHasFocus: NSApp.keyWindow?.firstResponder is TerminalView
            ) {
                forwardCurrentKeyEventToFirstResponder()
            }
            return
        }
        focusPane(for: target)
        if showPaneShortcutHints { refreshShortcutHints() }
        target.view.showFocusHighlight()
    }

    private func paneTarget(in direction: PaneFocusDirection) -> TerminalSession? {
        guard let current = focusedSession(), let win = current.view.window else { return nil }
        let panes = panesInVisualOrder(in: win)
        guard let currentIndex = panes.firstIndex(where: { $0 === current }) else { return nil }
        let frames = panes.map { $0.view.convert($0.view.bounds, to: nil) }
        guard let index = PaneNavigation.targetIndex(
            from: currentIndex, frames: frames, direction: direction)
        else { return nil }
        return panes[index]
    }

    /// A matched menu key equivalent consumes its keyDown even when the
    /// action cannot act. Re-deliver the event to the key window's first
    /// responder so the keystroke is not silently dropped.
    /// True when keyboard input in `window` is going to a text editor
    /// (NSTextView / field editor, e.g. the chat composer) rather than a
    /// terminal, so editing shortcuts must not be hijacked by tab commands.
    private func firstResponderIsTextEditor(in window: NSWindow) -> Bool {
        window.firstResponder is NSTextView
    }

    private func forwardCurrentKeyEventToFirstResponder() {
        guard let event = NSApp.currentEvent, event.type == .keyDown,
              let responder = NSApp.keyWindow?.firstResponder
        else { return }
        responder.keyDown(with: event)
    }

    @objc func selectPreviousTab(_ sender: Any?) {
        guard let current = NSApp.keyWindow else { return }
        if let quickWindow = quickTerminal.window, current === quickWindow {
            _ = quickTerminal.selectPreviousTab()
            refreshShortcutHints()
            return
        }
        // In a non-tabbed key window (Settings fields, the rename popover)
        // or while a text editor (chat composer) has focus, ⇧⌘←/→ is the
        // select-to-line-edge editing command, not tab cycling.
        guard current.tabbingIdentifier == "infinitty",
              !firstResponderIsTextEditor(in: current) else {
            forwardCurrentKeyEventToFirstResponder()
            return
        }
        selectNativeTab(offset: -1, from: current, sender: sender)
    }

    @objc func selectNextTab(_ sender: Any?) {
        guard let current = NSApp.keyWindow else { return }
        if let quickWindow = quickTerminal.window, current === quickWindow {
            _ = quickTerminal.selectNextTab()
            refreshShortcutHints()
            return
        }
        guard current.tabbingIdentifier == "infinitty",
              !firstResponderIsTextEditor(in: current) else {
            forwardCurrentKeyEventToFirstResponder()
            return
        }
        selectNativeTab(offset: 1, from: current, sender: sender)
    }

    /// Select native tabs directly instead of calling NSWindow's
    /// selectPreviousTab/selectNextTab actions. Those actions traverse the
    /// responder chain and can route straight back to this delegate selector,
    /// causing unbounded recursion.
    private func selectNativeTab(offset: Int, from current: NSWindow, sender: Any?) {
        let tabs = tabWindows(for: current)
        guard let currentIndex = tabs.firstIndex(where: { $0 === current }),
              let targetIndex = TabNavigation.cycledIndex(
                from: currentIndex,
                offset: offset,
                tabCount: tabs.count),
              targetIndex != currentIndex
        else { return }
        let target = tabs[targetIndex]
        selectTabWindow(target, from: current)
        target.makeKeyAndOrderFront(sender)
        refreshShortcutHints()
    }

    @objc func selectTabByNumber(_ sender: Any?) {
        guard let item = sender as? NSMenuItem else { return }
        if let quickWindow = quickTerminal.window, NSApp.keyWindow === quickWindow {
            _ = quickTerminal.selectTab(shortcutNumber: item.tag)
            refreshShortcutHints()
            return
        }
        guard
              let current = NSApp.keyWindow,
              current.tabbingIdentifier == "infinitty" else { return }
        let tabs = tabWindows(for: current)
        guard let index = TabNavigation.index(for: item.tag, tabCount: tabs.count) else { return }
        let target = tabs[index]
        selectTabWindow(target, from: current)
        target.makeKeyAndOrderFront(sender)
        refreshShortcutHints()
    }

    @objc func selectPaneByNumber(_ sender: Any?) {
        guard let item = sender as? NSMenuItem else { return }
        _ = selectPane(number: item.tag)
    }

    @discardableResult
    private func selectPane(number: Int, requireTerminalFocus: Bool = false) -> Bool {
        guard let win = NSApp.keyWindow else { return false }
        let panes = panesInVisualOrder(in: win)
        let index = requireTerminalFocus
            ? PaneNavigation.shortcutTargetIndex(
                for: number,
                paneCount: panes.count,
                terminalHasFocus: win.firstResponder is TerminalView)
            : PaneNavigation.index(for: number, paneCount: panes.count)
        guard let index else { return false }
        focusPane(for: panes[index])
        if showPaneShortcutHints { refreshShortcutHints() }
        panes[index].view.showFocusHighlight()
        return true
    }

    private var titleOverrides: [ObjectIdentifier: String] = [:]
    /// Per-window pin metadata (icon + color). Pinned tabs render as compact
    /// colored icon chips. Keyed by window identity like titleOverrides.
    private var tabPins: [ObjectIdentifier: TerminalTabStripView.Pin] = [:]
    /// Independent per-tab tint. It survives unpinning and drives both the
    /// full-width active tab and every pane card inside that tab.
    private var tabTints: [ObjectIdentifier: NSColor] = [:]

    /// Tab/window title: custom name if renamed, else the focused pane's
    /// title, plus the pane count when the tab holds more than one shell.
    private func updateTitle(for win: NSWindow) {
        let inWindow = activeSessions(in: win)
        guard !inWindow.isEmpty else { return }
        if win === quickTerminal.window {
            let focused = inWindow.first { win.firstResponder === $0.view } ?? inWindow[0]
            let focusedTitle = paneHeaderTitle(for: focused)
            quickTerminal.setTitle(focusedTitle, for: focused)
            quickTerminal.setShowsShortcutHints(showTabShortcutHints)
            win.title = quickTerminal.activeTabID
                .flatMap { quickTerminal.displayTitle(for: $0) }
                ?? focusedTitle
            win.subtitle = foregroundProcessInfo(for: win)?.displayName ?? ""
            return
        }

        let base: String
        if let custom = titleOverrides[ObjectIdentifier(win)] {
            base = custom
        } else {
            let focused = inWindow.first { win.firstResponder === $0.view } ?? inWindow[0]
            base = focused.title
        }
        let hintedBase: String
        let tabs = tabWindows(for: win)
        if showTabShortcutHints,
           let index = tabs.firstIndex(where: { $0 === win }),
           let number = TabNavigation.shortcutNumber(
                forTabIndex: index, tabCount: tabs.count) {
            hintedBase = "⌘\(number) \(base)"
        } else {
            hintedBase = base
        }
        win.title = inWindow.count > 1 ? "\(hintedBase) (\(inWindow.count))" : hintedBase
        win.subtitle = foregroundProcessInfo(for: win)?.displayName ?? ""
        // Keep the custom tab strip's labels/selection in sync.
        if let chrome = terminalChromes[ObjectIdentifier(win)], !chrome.strip.isRenaming {
            let tabs = tabWindows(for: win)
            if let index = tabs.firstIndex(where: { $0 === win }) {
                let presentation = tabPresentation(for: tabs)
                chrome.showsStrip = true
                chrome.strip.update(
                    titles: tabs.map { self.tabTitle(for: $0) }, selectedIndex: index,
                    pins: presentation.pins, icons: presentation.icons,
                    tints: presentation.tints)
            }
        }
    }

    /// The foreground process for the focused pane in `win`, if any session
    /// in the window is currently tracking one.
    func foregroundProcessInfo(for win: NSWindow) -> ForegroundProcessInfo? {
        let inWindow = activeSessions(in: win)
        let focused = inWindow.first { win.firstResponder === $0.view } ?? inWindow.first
        return focused?.processTracker?.current
    }

    /// Returns the user-facing "base" title for a window (the override if set,
    /// otherwise whatever win.title currently shows). The " (N)" suffix that
    /// updateTitle appends for multi-pane windows has already been written to
    /// win.title by the time we look at it, so for the override path we use
    /// the stored bare name; for the auto path we strip any " (N)" tail.
    private func baseTitle(for win: NSWindow) -> String {
        if let override = titleOverrides[ObjectIdentifier(win)] {
            return override
        }
        var t = win.title
        if let r = t.range(of: "^⌘[1-9] ", options: .regularExpression) {
            t.removeSubrange(r)
        }
        if let r = t.range(of: " \\(\\d+\\)$", options: .regularExpression) {
            return String(t[..<r.lowerBound])
        }
        return t
    }

    @objc func renameTab(_ sender: Any?) {
        guard let win = NSApp.keyWindow
                ?? NSApp.windows.first(where: { $0.tabbingIdentifier == "infinitty" }),
              win === quickTerminal.window || win.tabbingIdentifier == "infinitty"
        else { return }
        if win === quickTerminal.window {
            _ = quickTerminal.toggleRenamingActiveTab()
            return
        }
        // Toggle: a second invocation while editing abandons the edit.
        if let chrome = terminalChromes[ObjectIdentifier(win)], chrome.strip.isRenaming {
            _ = chrome.strip.cancelRename()
            return
        }
        beginStripRename(for: win)
    }

    /// One pet per window (furthest bottom-right pane) unless pet-mode=pane.
    private func refreshPets() {
        if petHiddenUntilNeeded {
            for s in sessions {
                if s.id == temporarilyRevealedPetSessionID {
                    applyPet(to: s)
                } else {
                    removePet(from: s)
                }
            }
            return
        }
        if config.pet == nil || config.petMode == "pane" {
            for s in sessions { applyPet(to: s) }
            return
        }
        var chosen = Set<ObjectIdentifier>()
        let windows = Set(sessions.compactMap { $0.view.window })
        for win in windows {
            let inWindow = activeSessions(in: win)
            let host = inWindow.max { a, b in
                let fa = a.view.convert(a.view.bounds, to: nil)
                let fb = b.view.convert(b.view.bounds, to: nil)
                return (fa.maxX, -fa.minY) < (fb.maxX, -fb.minY)
            }
            if let host { chosen.insert(ObjectIdentifier(host)) }
        }
        for s in sessions {
            if chosen.contains(ObjectIdentifier(s)) {
                applyPet(to: s)
            } else {
                removePet(from: s)
            }
        }
    }

    private func removePet(from session: TerminalSession) {
        session.view.dismissPetSpeech(notify: false)
        session.petAnimator?.stop()
        session.petAnimator = nil
        session.renderer.setPet(texture: nil, sizePoints: 0)
    }

    /// Close one complete Quick Terminal page after its foreground-process
    /// confirmation. Terminal EOF owns terminal teardown; utility panes use
    /// their normal close path so controllers, browsers, surfaces, assistants,
    /// and backend conversations are all released exactly once.
    private func closeQuickTerminalTab(
        rootView: NSView, sessions requestedSessions: [TerminalSession]
    ) {
        guard let win = quickTerminal.window,
              quickTerminal.rootView(containing: rootView) === rootView else { return }
        let records = utilityRecords(in: win, rootedAt: rootView)
        let liveSessions = requestedSessions.filter { requested in
            sessions.contains { $0 === requested }
                && (requested.view === rootView
                    || requested.view.isDescendant(of: rootView))
        }
        let probe = records.first?.pane ?? liveSessions.first?.view
        if let probe,
           let layoutRoot = quickTerminal.paneLayoutHost(containing: probe),
           !PaneLayoutController.rootInvariantHolds(in: layoutRoot) {
            PaneLog.log(
                "ERROR quick tab close rejected invalid-root "
                    + "tree=\(PaneLog.describe(layoutRoot))")
            recordPaneLedgerFailure(
                in: win, reason: "quick-tab-close-invalid-root",
                origin: "quick-tab-strip")
            return
        }

        for record in records {
            guard closeUtilityPanel(record, in: win) else { return }
        }
        for session in liveSessions { session.terminate() }
        if liveSessions.isEmpty {
            // The final utility close normally removes the page. This also
            // handles an already-empty page without inventing a dummy shell.
            _ = quickTerminal.removeTab(rootView: rootView)
        }
    }

    private func sessionDidExit(_ s: TerminalSession) {
        // EOF can race a test/manual teardown. Claim the callback first and
        // make every later delivery for this session a no-op.
        s.onExited = nil
        guard sessions.contains(where: { $0 === s }) else { return }

        restorePaneZoom(containing: s, refocus: false)
        let wasQuickTerminal = quickTerminal.contains(s)
        let quickRoot = wasQuickTerminal
            ? quickTerminal.rootView(inTabContaining: s)
            : nil
        let quickTabWasActive = quickRoot != nil
            && quickTerminal.activeRootView === quickRoot
        let quickTabSessions = wasQuickTerminal
            ? quickTerminal.sessions(inTabContaining: s)
            : []
        let win = s.view.window
        let preservedQuickResponder: NSResponder? =
            wasQuickTerminal && !quickTabWasActive ? win?.firstResponder : nil
        let v = s.view
        let lifecycleRoot = win.flatMap {
            paneLayoutHost(of: $0, containing: v)
        }
        let tabRoot = quickRoot ?? lifecycleRoot
        // Pull the leaf out of the split tree *before* tearing the PTY/renderer
        // down so a dying Metal layer cannot blank the whole chrome surface.
        if let win {
            if let root = lifecycleRoot {
                removeExitedTerminalLeaf(v, from: root, in: win)
            } else if v.superview != nil {
                v.removeFromSuperview()
            }
        }
        leaveCollaborationPane(v)

        s.shutdown()
        pendingLaunchCommands.removeValue(forKey: s.id)
        sessions.removeAll { $0 === s }
        let exitingAssistant = petAssistants.removeValue(forKey: s.id)
        appControl.broadcast(["event": "pane-closed", "pane": s.id])
        runQueues.removeValue(forKey: s.id)?.cancelAll()

        guard let win else {
            exitingAssistant?.invalidate()
            recordPaneLedgerTerminalRemoved(
                s, in: nil, reason: "terminal-exit", origin: "pty-eof")
            return
        }

        if !wasQuickTerminal {
            recordPaneLedgerTerminalRemoved(
                s, in: win, reason: "terminal-exit", origin: "pty-eof")
        }

        let next: TerminalSession?
        if wasQuickTerminal {
            next = quickTabSessions.first { $0 !== s }
        } else {
            next = activeSessions(in: win).first
        }
        let scopedRoot = wasQuickTerminal ? quickRoot : nil
        retainChatAssistantAfterTerminalExit(
            exitingAssistant, in: win, rootedAt: scopedRoot)
        migrateUtilityPanels(
            from: s, to: next, in: win, rootedAt: scopedRoot)
        if let next, !wasQuickTerminal || quickTabWasActive {
            win.makeFirstResponder(next.view)
        } else if next == nil, !wasQuickTerminal || quickTabWasActive {
            // Last terminal in this tab — Chat/Files/Browser must keep the tab.
            if let remainingPane = paneLeafViews(
                in: win, rootedAt: tabRoot
            ).first {
                win.makeFirstResponder(remainingPane)
                updatePaneSelection(
                    in: win, focused: remainingPane, rootedAt: tabRoot)
            }
        }
        stabilizePaneTree(
            in: win, root: lifecycleRoot, reason: "terminal-exit")
        if let preservedQuickResponder {
            win.makeFirstResponder(preservedQuickResponder)
        }

        // A terminal is not the lifetime owner of a tab. Keep any Files,
        // Chat, Browser, or future smart pane alive; only the final pane leaf
        // closes this native main tab.
        //
        let remaining = remainingTabLeafCount(in: win, rootedAt: tabRoot)
        if wasQuickTerminal,
           PaneLifecyclePolicy.shouldCloseTab(remainingPaneCount: remaining) {
            if let quickRoot {
                _ = quickTerminal.removeTab(rootView: quickRoot)
            }
            refreshPets()
            refreshShortcutHints()
            return
        }
        if !wasQuickTerminal,
           PaneLifecyclePolicy.shouldCloseTab(remainingPaneCount: remaining) {
            PaneLog.log(
                "session-exit closing-tab leaves=\(remaining) "
                    + "tree=\(lifecycleRoot.map(PaneLog.describe) ?? "nil")")
            win.close()
            return
        }

        updateTitle(for: win)
        refreshPets()
        refreshShortcutHints()
        PaneLog.log(
            "session-exit remaining=\(remaining) "
                + "visible=\(paneLeafViews(in: win, rootedAt: lifecycleRoot).count) "
                + "utilities=\(utilityRecords(in: win, rootedAt: scopedRoot).count) "
                + "tree=\(lifecycleRoot.map(PaneLog.describe) ?? "nil")")
    }

    /// EOF cannot leave a dead terminal view mounted. The normal controller
    /// path preserves split ratios; if a legacy wrapper makes that path reject
    /// the leaf, detach only the dead branch, prune now-empty wrappers, and
    /// normalize the surviving pane tree.
    private func removeExitedTerminalLeaf(
        _ leaf: TerminalView, from root: NSView, in win: NSWindow
    ) {
        guard !PaneLayoutController.removeLeaf(leaf, from: root) else { return }
        PaneLog.log(
            "ERROR terminal removal failed pane=\(ObjectIdentifier(leaf)) "
                + "tree=\(PaneLog.describe(root)); forcing dead-leaf detach")
        recordPaneLedgerFailure(
            in: win, paneID: paneLedgerPaneID(for: leaf),
            reason: "terminal-remove-failed", origin: "pty-eof")

        var container = leaf.superview
        leaf.removeFromSuperview()
        while let candidate = container,
              candidate !== root,
              !(candidate is TerminalView),
              !(candidate is UtilityPaneView) {
            let parent = candidate.superview
            // `snapshot(of:)` intentionally returns nil for a corrupt plain
            // wrapper with multiple pane leaves. Treating that as empty here
            // would delete the wrapper and orphan every surviving Chat below
            // it while recovering from terminal EOF.
            let layoutBranches = candidate.subviews.filter(
                PaneLayoutController.containsLayoutLeaf)
            if layoutBranches.isEmpty {
                candidate.removeFromSuperview()
                container = parent
                continue
            }
            // A legacy plain wrapper may have held both the dead terminal and
            // one surviving pane. Unwrap that sole branch into the wrapper's
            // slot; leaving the plain view inside an NSSplitView would keep the
            // root structurally invalid even though the survivor is healthy.
            if !(candidate is NSSplitView),
               layoutBranches.count == 1,
               let survivor = layoutBranches.first,
               let parent {
                survivor.removeFromSuperview()
                if PaneLayoutController.replace(candidate, with: survivor, in: parent) {
                    container = parent
                    continue
                }
                candidate.addSubview(survivor)
            }
            break
        }
        _ = PaneLayoutController.normalizeRoot(in: root)
        PaneLayoutController.stabilizeRoot(in: root)
    }

    /// A tab's lifetime follows reachable layout leaves. Registry entries are
    /// bookkeeping, not hidden panes; counting detached records here preserved
    /// blank zombie windows after a structural failure.
    private func remainingTabLeafCount(
        in win: NSWindow, rootedAt root: NSView? = nil
    ) -> Int {
        paneLeafViews(in: win, rootedAt: root).count
    }

    /// Maintain the pane host's single-root invariant without changing
    /// unaffected divider ratios or reparenting nested leaves.
    private func stabilizePaneTree(
        in win: NSWindow, root explicitRoot: NSView? = nil, reason: String
    ) {
        guard let root = explicitRoot ?? paneLayoutHost(of: win) else { return }
        _ = PaneLayoutController.normalizeRoot(in: root)
        PaneLayoutController.stabilizeRoot(in: root)
        guard PaneLayoutController.rootInvariantHolds(in: root) else {
            PaneLog.log(
                "ERROR invalid pane root after \(reason) tree=\(PaneLog.describe(root))")
            recordPaneLedgerFailure(
                in: win, reason: "invalid-pane-root", origin: reason)
            return
        }
        if let remaining = paneLeafViews(in: win).first {
            ensurePaneLayoutFits(in: win, containing: remaining)
        }
        PaneLog.log("pane root stable after \(reason) tree=\(PaneLog.describe(root))")
    }

    /// A split with a single child left dissolves into its parent.
    private func collapse(_ split: NSSplitView, in win: NSWindow) {
        guard split.arrangedSubviews.count == 1 else { return }
        let sibling = split.arrangedSubviews[0]
        let parent = split.superview
        if win.contentView === split {
            // Keep a real content view in place while the survivor leaves the
            // old split. This mirrors PaneLayoutController's root safeguard.
            let placeholder = NSView(frame: split.frame)
            placeholder.autoresizingMask = split.autoresizingMask
            win.contentView = placeholder
            sibling.removeFromSuperview()
            sibling.frame = placeholder.frame
            sibling.autoresizingMask = placeholder.autoresizingMask
            win.contentView = sibling
        } else {
            // Compatibility path for legacy/test content-view splits. Native
            // pane hosts use PaneLayoutController.removeLeaf directly.
            _ = PaneLayoutController.collapseSingleChildSplit(split)
        }
        win.contentView?.needsLayout = true
        win.contentView?.layoutSubtreeIfNeeded()
        // Walk up: parent may now be a one-child split after this dissolve.
        if let parentSplit = parent as? NSSplitView {
            collapse(parentSplit, in: win)
        }
    }

    // MARK: - windows & tabs

    private func applyWindowBacking(to window: NSWindow, renderer: Renderer) {
        let translucent = config.backgroundOpacity < 1 || config.backgroundBlur
        window.isOpaque = !translucent

        if translucent {
            // A fully clear backing color can make AppKit briefly substitute
            // an opaque backing store while activating a titled window. Keep
            // a visually imperceptible alpha so the window remains classified
            // as translucent throughout the activation transition.
            window.backgroundColor = .white.withAlphaComponent(0.001)
        } else {
            window.backgroundColor = renderer.chromeBackgroundColor
        }
    }

    @discardableResult
    private func makeTerminalWindow(
        cwd: String? = nil,
        role: TerminalWindowRole = .standard
    ) -> (NSWindow, TerminalSession) {
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let session = createSession(
            scale: scale,
            usesSharedWindowSurface: role == .standard)
        session.workingDirectory = cwd

        let cell = session.renderer.cellSizePoints
        let inset = session.renderer.insetPoints
        let chromeHeight: CGFloat
        switch role {
        case .standard:
            chromeHeight = PaneHeaderView.height + TerminalTabStripView.height
        case .quickTerminal:
            chromeHeight = PaneHeaderView.height
        }
        let contentSize = NSSize(
            width: CGFloat(120) * cell.width + inset * 2,
            height: CGFloat(32) * cell.height + inset * 2 + chromeHeight
        )
        let contentRect = NSRect(origin: .zero, size: contentSize)
        let window: NSWindow
        switch role {
        case .standard:
            window = NSWindow(
                contentRect: contentRect,
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false)
        case .quickTerminal:
            window = QuickTerminalPanel(
                contentRect: contentRect,
                styleMask: [.borderless, .resizable, .nonactivatingPanel],
                backing: .buffered,
                defer: false)
        }
        window.title = "infinitty"
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        applyWindowBacking(to: window, renderer: session.renderer)
        window.contentResizeIncrements = cell
        if role == .standard {
            window.tabbingIdentifier = "infinitty"
            window.delegate = self
        }

        // Standard windows use one compact full-size chrome band: native or
        // custom traffic lights share it with our tab strip.
        let customLights = role == .standard && config.trafficLights != "circle"
        let bareTitlebar = role == .quickTerminal || role == .standard
        if bareTitlebar {
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            if #available(macOS 11.0, *) { window.titlebarSeparatorStyle = .none }
        }
        if customLights {
            for b: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(b)?.isHidden = true
            }
            // Deliberately NOT isMovableByWindowBackground: it hijacks selection drags.
        }
        // Top inset is derived per-layout from contentLayoutRect in
        // TerminalView.updateGeometry (tracks titlebar + tab bar).

        session.view.frame = NSRect(origin: .zero, size: contentSize)
        session.view.autoresizingMask = [.width, .height]
        if role == .standard {
            // Standard windows host the terminal inside a chrome view (custom
            // tab strip + body). The native tab bar is hidden; our strip lives
            // over the terminal column only, so the sidebar owns its column.
            let chrome = TerminalChromeView(frame: NSRect(origin: .zero, size: contentSize))
            chrome.autoresizingMask = [.width, .height]
            chrome.sideTabs = config.sideTabs
            chrome.body.addSubview(session.view)
            chrome.applyInterfaceFont(config.interfaceFontFace)
            chrome.setBacking(
                color: session.renderer.chromeBackgroundColor
                    .withAlphaComponent(PaneTint.chromeOpacity(config.backgroundOpacity)),
                blur: config.backgroundBlur)
            terminalChromes[ObjectIdentifier(window)] = chrome
            wireStrip(chrome, for: window)
            window.contentView = chrome
        } else {
            window.contentView = config.backgroundBlur
                ? wrapInBackgroundBlur(session.view)
                : session.view
        }
        session.view.applyInterfaceFont(config.interfaceFontFace)
        window.contentView?.applyInterfaceFontRecursively(config.interfaceFontFace)

        if customLights, let shape = TrafficLightsView.Shape(rawValue: config.trafficLights) {
            let lights = TrafficLightsView(shape: shape)
            var f = lights.frame
            f.origin = NSPoint(
                x: 12,
                y: contentSize.height - TerminalTabStripView.tabCenterFromTop
                    - f.height / 2)
            lights.frame = f
            lights.autoresizingMask = [.minYMargin, .maxXMargin]
            window.contentView?.addSubview(lights)
        }

        if role == .standard { window.center() }
        if role == .standard { registerPaneLedgerTab(for: window, session: session) }
        // A brand-new window never resizes or takes key before it is shown, so
        // without this its lights would stay at the native titlebar height.
        if role == .standard { scheduleTrafficLightCentering(in: window) }

        return (window, session)
    }

    /// Creates a page payload for the existing quick-terminal panel. The
    /// controller wraps this in a stable tab page before launching the shell.
    private func makeQuickTerminalTabContent(
        in window: NSWindow
    ) -> (NSView, TerminalSession) {
        let session = createSession(scale: window.backingScaleFactor)
        // New quick-terminal tabs land in the current tab's live folder.
        let focused = (window.firstResponder as? TerminalView)
            .flatMap { view in sessions.first { $0.view === view } }
        session.workingDirectory = (focused ?? quickTerminal.activeSessions.first)?
            .currentDirectory()
        let size = quickTerminal.activeRootView?.bounds.size
            ?? window.contentView?.bounds.size
            ?? window.contentLayoutRect.size
        session.view.frame = NSRect(origin: .zero, size: size)
        session.view.autoresizingMask = [.width, .height]
        if config.backgroundBlur {
            return (wrapInBackgroundBlur(session.view), session)
        }
        return (session.view, session)
    }

    /// Hosts `view` inside a behind-window blur so translucent backgrounds
    /// pick up the frosted look.
    private func wrapInBackgroundBlur(_ view: NSView) -> NSVisualEffectView {
        let blur = NSVisualEffectView(frame: view.frame)
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.autoresizingMask = [.width, .height]
        blur.addSubview(view)
        return blur
    }

    private func applyPet(to session: TerminalSession) {
        guard let name = config.pet,
              let texture = Pet.loadTexture(name, device: Renderer.sharedDevice) else {
            removePet(from: session)
            return
        }
        session.renderer.setPet(texture: texture, sizePoints: 192 * config.petScale)
        session.view.configurePetInteraction(
            scale: config.petScale,
            temporarilyRevealed: petHiddenUntilNeeded
                && temporarilyRevealedPetSessionID == session.id)
        if session.petAnimator == nil {
            let animator = PetAnimator(terminal: session.terminal, renderer: session.renderer)
            session.petAnimator = animator
            animator.start()
        }
    }

    @objc func newWindow(_ sender: Any?) {
        openWindow(cwd: nil)
    }

    /// Opens the ShadKit component gallery, for eyeballing the AI controls
    /// against the shadcn and AI Elements references.
    @objc func showDesignGallery(_ sender: Any?) {
        DesignGalleryWindowController.present()
    }

    @discardableResult
    private func openWindow(
        cwd: String?, launchCommand: String? = nil
    ) -> TerminalSession {
        let (window, session) = makeTerminalWindow(cwd: cwd)
        recordPaneLedgerNote(in: window, reason: "tab-presented", origin: "new-window")
        window.makeKeyAndOrderFront(nil)
        if let launchCommand { queueLaunchCommand(launchCommand, for: session) }
        session.launch()
        DispatchQueue.main.async {
            self.refreshPets()
            self.updateTitle(for: window)
            self.refreshShortcutHints()
        }
        return session
    }

    /// Human-initiated tab at a directory (open-folder events): joins the
    /// key window, or the first terminal window, and takes focus — unlike
    /// the socket new-tab, which never steals it.
    @discardableResult
    private func openTab(
        cwd: String?, launchCommand: String? = nil
    ) -> TerminalSession {
        let key = NSApp.keyWindow.flatMap { $0.tabbingIdentifier == "infinitty" ? $0 : nil }
        guard canUseNativeWindowTabs,
              let host = key ?? NSApp.windows.first(where: { $0.tabbingIdentifier == "infinitty" })
        else {
            return openWindow(cwd: cwd, launchCommand: launchCommand)
        }
        let (window, session) = makeTerminalWindow(cwd: cwd)
        host.addTabbedWindow(window, ordered: .above)
        recordPaneLedgerNote(in: window, reason: "tab-joined", origin: "open-folder")
        window.makeKeyAndOrderFront(nil)
        if let launchCommand { queueLaunchCommand(launchCommand, for: session) }
        session.launch()
        updateRendererVisibility(in: host)
        DispatchQueue.main.async {
            self.refreshPets()
            self.updateTitle(for: window)
            self.refreshShortcutHints()
            self.refreshTabStrips(in: window)
        }
        return session
    }

    /// Agent-created work should exist immediately without replacing the app
    /// or text field the user is currently operating. The parked agent card is
    /// the explicit affordance for selecting this tab later.
    @discardableResult
    private func openBackgroundTab(
        cwd: String?, launchCommand: String? = nil,
        beforeLaunch: (TerminalSession) -> Void = { _ in },
        afterLaunch: (TerminalSession) -> Void = { _ in }
    ) -> TerminalSession {
        let host = NSApp.keyWindow.flatMap {
            $0.tabbingIdentifier == "infinitty" ? $0 : nil
        } ?? NSApp.windows.first(where: { $0.tabbingIdentifier == "infinitty" })
        let (window, session) = makeTerminalWindow(cwd: cwd)
        if canUseNativeWindowTabs, let host {
            host.addTabbedWindow(window, ordered: .above)
            recordPaneLedgerNote(
                in: window, reason: "tab-joined", origin: "voice-agent-background-tab")
            updateRendererVisibility(in: host)
        } else {
            recordPaneLedgerNote(
                in: window, reason: "tab-presented", origin: "voice-agent-background-window")
            window.orderFront(nil)
        }
        if let launchCommand { queueLaunchCommand(launchCommand, for: session) }
        beforeLaunch(session)
        session.launch()
        afterLaunch(session)
        DispatchQueue.main.async {
            self.refreshPets()
            self.updateTitle(for: window)
            self.refreshShortcutHints()
            self.refreshTabStrips(in: window)
        }
        return session
    }

    @objc func newTab(_ sender: Any?) {
        // `===` would also be true with no key window and no quick-terminal
        // panel (nil === nil); Cmd+T must fall through to a new window then.
        if let quickWindow = quickTerminal.window, NSApp.keyWindow === quickWindow {
            _ = quickTerminal.newTab()
            return
        }
        guard canUseNativeWindowTabs,
              let key = NSApp.keyWindow,
              key.tabbingIdentifier == "infinitty" else {
            newWindow(sender)
            return
        }
        // Inherit the live cwd of the current pane so the new tab lands where
        // the user is working, not back in $HOME.
        let t0 = CFAbsoluteTimeGetCurrent()
        let source = focusedSession() ?? activeSessions(in: key).first
        let cwd = source?.currentDirectory()
        let t1 = CFAbsoluteTimeGetCurrent()
        let (window, session) = makeTerminalWindow(cwd: cwd)
        let t2 = CFAbsoluteTimeGetCurrent()
        key.addTabbedWindow(window, ordered: .above)
        let t3 = CFAbsoluteTimeGetCurrent()
        recordPaneLedgerNote(in: window, reason: "tab-joined", origin: "menu-new-tab")
        window.makeKeyAndOrderFront(nil)
        let t4 = CFAbsoluteTimeGetCurrent()
        session.launch()
        updateRendererVisibility(in: key)
        let t5 = CFAbsoluteTimeGetCurrent()
        PaneLog.log(String(
            format: "NEWTAB cwd=%.0f make=%.0f addTab=%.0f key=%.0f launch=%.0f total=%.0f ms",
            (t1 - t0) * 1000, (t2 - t1) * 1000, (t3 - t2) * 1000,
            (t4 - t3) * 1000, (t5 - t4) * 1000, (t5 - t0) * 1000))
        DispatchQueue.main.async {
            self.refreshPets()
            self.updateTitle(for: window)
            self.refreshShortcutHints()
            self.refreshTabStrips(in: window)
        }
    }

    /// Enables the "+" button in the native tab bar.
    @objc func newWindowForTab(_ sender: Any?) {
        newTab(sender)
    }

    // MARK: - splits

    private func showSplitChooser(sourceView: NSView, vertical: Bool) {
        guard let win = sourceView.window else { return }
        restorePaneZoom(containing: sourceView, refocus: false)
        let menu = NSMenu(title: vertical ? "Split Right" : "Split Down")
        for choice in PaneType.allCases {
            let item = NSMenuItem(
                title: choice.title, action: #selector(splitChoiceSelected(_:)), keyEquivalent: "")
            item.target = self
            item.tag = choice.rawValue
            item.image = NSImage(
                systemSymbolName: choice.symbol, accessibilityDescription: choice.title)
            if choice == .files,
               utilityRecord(
                   .files, in: win,
                   rootedAt: terminalRoot(of: win, containing: sourceView)) != nil
            {
                item.isEnabled = false
                item.toolTip = "This tab already has a Files pane"
            }
            menu.addItem(item)
        }
        menu.applyInterfaceFontRecursively(config.interfaceFontFace)
        pendingSplitContext = (sourceView, vertical)
        menu.popUp(
            positioning: nil,
            at: NSPoint(x: max(sourceView.bounds.maxX - 132, 4),
                        y: max(sourceView.bounds.maxY - PaneHeaderView.height - 4, 4)),
            in: sourceView)
        pendingSplitContext = nil
    }

    @objc private func splitChoiceSelected(_ sender: NSMenuItem) {
        guard let context = pendingSplitContext,
              let win = context.sourceView.window else { return }
        switch PaneType(rawValue: sender.tag) {
        case .terminal:
            splitTerminal(relativeTo: context.sourceView, vertical: context.vertical)
        case .files:
            _ = openUtilityPanel(
                .files, in: win, relativeTo: context.sourceView, vertical: context.vertical)
        case .chat:
            // Split chooser always places a fresh Chat leaf (multi-chat panes).
            _ = openUtilityPanel(
                .chat, in: win, relativeTo: context.sourceView, vertical: context.vertical,
                forceNewInstance: true)
        case .browser:
            // The split chooser places a pane at a chosen spot, so it always
            // creates a fresh Browser instance instead of refocusing one.
            _ = openUtilityPanel(
                .browser, in: win, relativeTo: context.sourceView, vertical: context.vertical,
                forceNewInstance: true)
        case nil:
            break
        }
    }

    @discardableResult
    private func splitTerminal(
        relativeTo sourceView: NSView,
        vertical: Bool,
        newFirst: Bool = false
    ) -> TerminalSession? {
        restorePaneZoom(containing: sourceView, refocus: false)
        guard let win = sourceView.window else { return nil }
        let session = createSession(
            scale: win.backingScaleFactor,
            usesSharedWindowSurface: terminalChromes[ObjectIdentifier(win)] != nil)
        session.workingDirectory = sourceSession(
            relativeTo: sourceView, in: win)?.currentDirectory()
        guard insertPaneView(
            session.view,
            relativeTo: sourceView,
            vertical: vertical,
            newFirst: newFirst)
        else {
            recordPaneLedgerFailure(
                in: win, paneID: paneLedgerTerminalID(session), reason: "split-insert-failed",
                origin: "pane-header")
            session.shutdown()
            sessions.removeAll { $0 === session }
            return nil
        }
        recordPaneLedgerTerminalAdded(
            session, in: win, reason: vertical ? "split-right" : "split-down",
            origin: "pane-header", sourceView: sourceView, vertical: vertical)
        session.launch()
        if let sourceRecord = utilityRecord(forPane: sourceView),
           sourceRecord.kind == .chat,
           let assistant = sourceRecord.assistant {
            bindAssistantAfterChatSplit(assistant, to: session)
            sourceRecord.controller?.track(session: session)
            sourceRecord.controller?.attachAssistant(assistant)
        }
        refreshUtilityPanels(for: session, in: win)
        win.makeFirstResponder(session.view)
        refreshPets()
        updateTitle(for: win)
        refreshShortcutHints()
        return session
    }

    /// Resolves the stable handle returned by `list` for any pane kind. Legacy
    /// numeric terminal ids remain valid, while utility panes can be addressed
    /// by ledger id, Channel endpoint id, or browser id.
    private func controlPane(withHandle handle: String) -> NSView? {
        let terminalHandle = handle.hasPrefix("terminal:")
            ? String(handle.dropFirst("terminal:".count)) : handle
        if let terminalID = Int(terminalHandle),
           let session = sessions.first(where: { $0.id == terminalID })
        {
            return session.view
        }
        for records in utilityPanels.values {
            for record in records {
                if record.ledgerID == handle
                    || record.browser?.browserID == handle
                    || collaborationEndpoint(for: record.pane).id == handle
                {
                    return record.pane
                }
            }
        }
        return liveCollaborationPanes().first {
            collaborationEndpoint(for: $0).id == handle
        }
    }

    @discardableResult
    private func insertPaneView(
        _ newView: NSView, relativeTo oldView: NSView,
        vertical: Bool, newFirst: Bool = false
    ) -> Bool {
        let owningWindow = oldView.window
        if let owningWindow,
           let root = paneLayoutHost(of: owningWindow, containing: oldView) {
            _ = PaneLayoutController.normalizeRoot(in: root)
            guard PaneLayoutController.rootInvariantHolds(in: root) else {
                PaneLog.log(
                    "ERROR split insert invalid source root tree=\(PaneLog.describe(root))")
                return false
            }
        }
        // Keep a row/column flat when the requested split uses its existing
        // axis. Replacing the focused leaf with another 50/50 split made the
        // common Terminal -> Files -> Chat sequence 50/25/25 and left Chat
        // below the width its transcript and composer need.
        if let existing = oldView.superview as? PaneSplitView,
           existing.isVertical == vertical,
           let oldIndex = existing.arrangedSubviews.firstIndex(of: oldView) {
            if let owningWindow {
                let currentMinimum = PaneLayoutSizing.minimumSize(of: existing)
                let addedMinimum = PaneLayoutSizing.minimumSize(of: newView)
                let predicted = vertical
                    ? NSSize(
                        width: currentMinimum.width + existing.dividerThickness
                            + addedMinimum.width,
                        height: max(currentMinimum.height, addedMinimum.height))
                    : NSSize(
                        width: max(currentMinimum.width, addedMinimum.width),
                        height: currentMinimum.height + existing.dividerThickness
                            + addedMinimum.height)
                ensurePaneLayoutFits(
                    in: owningWindow, containing: oldView,
                    predictedBranchMinimum: predicted)
            }
            newView.autoresizingMask = []
            let seededMinimum = PaneLayoutSizing.minimumSize(of: newView)
            newView.frame = vertical
                ? NSRect(
                    x: 0, y: 0, width: seededMinimum.width,
                    height: max(existing.bounds.height, seededMinimum.height))
                : NSRect(
                    x: 0, y: 0, width: max(existing.bounds.width, seededMinimum.width),
                    height: seededMinimum.height)
            let insertionIndex = newFirst ? oldIndex : oldIndex + 1
            existing.insertArrangedSubview(newView, at: insertionIndex)
            if let owningWindow {
                applyTabTint(to: owningWindow)
                ensurePaneLayoutFits(in: owningWindow, containing: newView)
            }
            existing.layoutSubtreeIfNeeded()
            PaneLayoutSizing.balance(existing)
            DispatchQueue.main.async { [weak self, weak existing, weak owningWindow] in
                guard let existing, existing.superview != nil else { return }
                if let owningWindow {
                    self?.ensurePaneLayoutFits(in: owningWindow, containing: existing)
                }
                PaneLayoutSizing.balance(existing)
            }
            return true
        }
        let split = PaneSplitView(frame: oldView.frame)
        split.isVertical = vertical
        split.dividerStyle = .thin
        split.autoresizingMask = oldView.autoresizingMask
        if let win = oldView.window, win.contentView === oldView {
            win.contentView = split
        } else if let parent = oldView.superview {
            guard PaneLayoutController.replace(oldView, with: split, in: parent) else { return false }
        } else {
            return false
        }
        // Only the root split follows a plain container. Once views become
        // arranged children, NSSplitView is their sole geometry owner.
        oldView.autoresizingMask = []
        newView.autoresizingMask = []
        // Seed both children with usable local geometry before AppKit asks
        // their internal Auto Layout trees to resolve. A newly constructed
        // Shadcn Chat starts at `.zero`; adding it at that size can transiently
        // break its required composer constraints and leave the split at
        // width zero before the deferred divider-centering pass.
        let localBounds = split.bounds
        let divider = split.dividerThickness
        let firstFrame: NSRect
        let secondFrame: NSRect
        if vertical {
            let usable = max(localBounds.width - divider, 0)
            let firstWidth = usable / 2
            firstFrame = NSRect(
                x: 0, y: 0, width: firstWidth, height: localBounds.height)
            secondFrame = NSRect(
                x: firstWidth + divider, y: 0,
                width: usable - firstWidth, height: localBounds.height)
        } else {
            let usable = max(localBounds.height - divider, 0)
            let firstHeight = usable / 2
            firstFrame = NSRect(
                x: 0, y: localBounds.height - firstHeight,
                width: localBounds.width, height: firstHeight)
            secondFrame = NSRect(
                x: 0, y: 0,
                width: localBounds.width, height: usable - firstHeight)
        }
        if newFirst {
            newView.frame = firstFrame
            oldView.frame = secondFrame
            split.addArrangedSubview(newView)
            split.addArrangedSubview(oldView)
        } else {
            oldView.frame = firstFrame
            newView.frame = secondFrame
            split.addArrangedSubview(oldView)
            split.addArrangedSubview(newView)
        }
        if let owningWindow { applyTabTint(to: owningWindow) }
        if let owningWindow,
           let root = paneLayoutHost(of: owningWindow, containing: oldView) {
            PaneLayoutController.stabilizeRoot(in: root)
        }
        if let owningWindow {
            ensurePaneLayoutFits(in: owningWindow, containing: split)
        }
        // Establish usable geometry immediately. The deferred pass below
        // handles the final window layout, but a rapid add-then-close can
        // happen before that runloop turn and must not capture zero ratios.
        split.layoutSubtreeIfNeeded()
        PaneLayoutSizing.balance(split)
        DispatchQueue.main.async { [weak self, weak split, weak owningWindow] in
            guard let split, split.superview != nil,
                  split.arrangedSubviews.count == 2 else { return }
            if let owningWindow {
                self?.ensurePaneLayoutFits(in: owningWindow, containing: split)
            }
            PaneLayoutSizing.balance(split)
        }
        return true
    }

    /// Grow a standard development window when its new pane topology has a
    /// usable minimum that still fits the current display. This avoids asking
    /// NSSplitView to satisfy contradictory divider limits on small screens;
    /// if the full minimum cannot fit, the layout remains proportionally
    /// compressed but every descendant is still clipped to its own pane.
    private func ensurePaneLayoutFits(
        in window: NSWindow, containing view: NSView,
        predictedBranchMinimum: NSSize? = nil
    ) {
        guard let host = paneLayoutHost(of: window, containing: view),
              let branch = host.subviews.first(where: PaneLayoutController.containsLayoutLeaf)
                ?? (PaneLayoutController.containsLayoutLeaf(host) ? host : nil),
              let contentView = window.contentView else { return }
        let branchMinimum = predictedBranchMinimum ?? PaneLayoutSizing.minimumSize(of: branch)
        let chromeWidth = max(contentView.bounds.width - host.bounds.width, 0)
        let chromeHeight = max(contentView.bounds.height - host.bounds.height, 0)
        let requested = NSSize(
            width: branchMinimum.width + chromeWidth,
            height: branchMinimum.height + chromeHeight)
        let frameDecoration = NSSize(
            width: max(window.frame.width - contentView.bounds.width, 0),
            height: max(window.frame.height - contentView.bounds.height, 0))
        let visible = window.screen?.visibleFrame.size ?? NSScreen.main?.visibleFrame.size
        let maximum = NSSize(
            width: max((visible?.width ?? requested.width) - frameDecoration.width, 320),
            height: max((visible?.height ?? requested.height) - frameDecoration.height, 240))
        let feasible = NSSize(
            width: min(requested.width, maximum.width),
            height: min(requested.height, maximum.height))
        window.contentMinSize = feasible
        let current = contentView.bounds.size
        let target = NSSize(
            width: max(current.width, feasible.width),
            height: max(current.height, feasible.height))
        if target != current {
            window.setContentSize(target)
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
        }
    }

    @objc func togglePaneZoom(_ sender: Any?) {
        guard let win = NSApp.keyWindow, let pane = focusedPaneLeaf(in: win) else { return }
        togglePaneZoom(for: pane)
    }

    private func togglePaneZoom(for session: TerminalSession) {
        togglePaneZoom(for: session.view)
    }

    private func togglePaneZoom(for pane: NSView) {
        guard let win = pane.window,
              let root = terminalRoot(of: win, containing: pane) else { return }
        let key = ObjectIdentifier(root)
        if paneZoomStates[key] != nil {
            restorePaneZoom(key: key, refocus: true, animated: true)
            return
        }
        if paneZoomRestoreStates[key] != nil {
            finishPaneZoomRestore(key: key, refocus: true)
            return
        }

        let panes = paneLeafViews(in: win, rootedAt: root)
        guard panes.count > 1, pane !== root else { return }
        root.layoutSubtreeIfNeeded()
        let dividerRatios = PaneLayoutController.captureDividerRatios(in: root)
        let splitPath = paneSplitPath(from: pane, to: root)
        guard !splitPath.isEmpty else { return }

        let orderedTargets = maximizedPaneDividerTargets(
            for: splitPath, rootSize: root.bounds.size)
        let collapsedViews = splitPath.flatMap { split, selectedIndex in
            split.arrangedSubviews.enumerated().compactMap { index, view in
                index == selectedIndex ? nil : view
            }
        }

        paneZoomStates[key] = PaneZoomState(
            pane: pane, root: root, dividerRatios: dividerRatios,
            maximizedRatios: PaneLayoutController.ratios(for: orderedTargets),
            collapsedViews: collapsedViews)
        win.makeFirstResponder(pane)
        let keyframes = orderedTargets.map { split, positions in
            PaneDividerKeyframe(
                split: split,
                start: currentDividerPositions(in: split),
                end: positions)
        }
        animatePaneDividers(key: key, keyframes: keyframes, duration: 0.18) { [weak self] in
            guard let self, let state = self.paneZoomStates[key], state.pane === pane else { return }
            state.collapsedViews.forEach { $0.isHidden = true }
            state.root.layoutSubtreeIfNeeded()
            pane.layoutSubtreeIfNeeded()
        }
    }

    private func paneSplitPath(
        from pane: NSView, to root: NSView
    ) -> [(split: NSSplitView, selectedIndex: Int)] {
        var result: [(NSSplitView, Int)] = []
        var branch: NSView = pane
        while branch !== root, let parent = branch.superview {
            if let split = parent as? NSSplitView,
               let index = split.arrangedSubviews.firstIndex(of: branch) {
                result.append((split, index))
            }
            branch = parent
        }
        return result
    }

    private func maximizedPaneDividerTargets(
        for splitPath: [(split: NSSplitView, selectedIndex: Int)],
        rootSize: NSSize
    ) -> PaneLayoutController.DividerPositions {
        var branchSize = rootSize
        return splitPath.reversed().map { split, selectedIndex in
            let childCount = split.arrangedSubviews.count
            let length = split.isVertical ? branchSize.width : branchSize.height
            let positions = PaneLayoutController.maximizedDividerPositions(
                length: length,
                childCount: childCount,
                selectedIndex: selectedIndex,
                collapsedExtent: 0,
                dividerThickness: split.dividerThickness)
            let dividerTotal = split.dividerThickness * CGFloat(max(childCount - 1, 0))
            let selectedExtent = max(length - dividerTotal, 0)
            if split.isVertical {
                branchSize.width = selectedExtent
            } else {
                branchSize.height = selectedExtent
            }
            return (split, positions)
        }
    }

    private func restorePaneZoom(containing session: TerminalSession, refocus: Bool) {
        restorePaneZoom(containing: session.view, refocus: refocus, animated: false)
    }

    private func restorePaneZoom(
        containing pane: NSView, refocus: Bool, animated: Bool = false
    ) {
        guard let win = pane.window,
              let root = terminalRoot(of: win, containing: pane) else { return }
        if let entry = paneZoomStates.first(where: { $0.value.root === root }) {
            restorePaneZoom(key: entry.key, refocus: refocus, animated: animated)
        } else if let entry = paneZoomRestoreStates.first(where: { $0.value.root === root }) {
            finishPaneZoomRestore(key: entry.key, refocus: refocus)
        }
    }

    private func restorePaneZoom(revealing pane: NSView) {
        guard let win = pane.window,
              let root = terminalRoot(of: win, containing: pane) else { return }
        guard let entry = paneZoomStates.first(where: {
            $0.value.root === root && $0.value.pane !== pane
        }) else {
            if let restoring = paneZoomRestoreStates.first(where: { $0.value.root === root }) {
                finishPaneZoomRestore(key: restoring.key, refocus: false)
            }
            return
        }
        restorePaneZoom(key: entry.key, refocus: false, animated: false)
    }

    private func restorePaneZoom(
        key: ObjectIdentifier, refocus: Bool, animated: Bool
    ) {
        guard let state = paneZoomStates.removeValue(forKey: key) else { return }
        paneDividerAnimations.removeValue(forKey: key)?.cancel()
        if animated {
            paneZoomRestoreStates[key] = state
            let wasFullyMaximized = state.collapsedViews.contains(where: \.isHidden)
            state.collapsedViews.forEach { $0.isHidden = false }
            if wasFullyMaximized {
                PaneLayoutController.restoreDividerRatios(state.maximizedRatios)
                state.root.layoutSubtreeIfNeeded()
            }
            let keyframes: [PaneDividerKeyframe] = state.dividerRatios.compactMap { snapshot in
                guard snapshot.split.superview != nil,
                      snapshot.split.arrangedSubviews.count == snapshot.ratios.count + 1
                else { return nil }
                return PaneDividerKeyframe(
                    split: snapshot.split,
                    start: currentDividerPositions(in: snapshot.split),
                    end: PaneLayoutController.positions(for: snapshot))
            }
            animatePaneDividers(key: key, keyframes: keyframes, duration: 0.18) { [weak self] in
                self?.paneZoomRestoreStates.removeValue(forKey: key)
            }
        } else {
            state.collapsedViews.forEach { $0.isHidden = false }
            PaneLayoutController.restoreDividerRatios(state.dividerRatios)
        }
        if refocus, let win = state.pane.window { win.makeFirstResponder(state.pane) }
    }

    private func finishPaneZoomRestore(key: ObjectIdentifier, refocus: Bool) {
        guard let state = paneZoomRestoreStates.removeValue(forKey: key) else { return }
        paneDividerAnimations.removeValue(forKey: key)?.cancel()
        state.collapsedViews.forEach { $0.isHidden = false }
        PaneLayoutController.restoreDividerRatios(state.dividerRatios)
        state.root.layoutSubtreeIfNeeded()
        if refocus, let win = state.pane.window { win.makeFirstResponder(state.pane) }
    }

    private func currentDividerPositions(in split: NSSplitView) -> [CGFloat] {
        split.arrangedSubviews.dropLast().map {
            split.isVertical ? $0.frame.maxX : $0.frame.maxY
        }
    }

    private func animatePaneDividers(
        key: ObjectIdentifier, keyframes: [PaneDividerKeyframe],
        duration: TimeInterval, completion: @escaping () -> Void = {}
    ) {
        paneDividerAnimations.removeValue(forKey: key)?.cancel()
        guard !keyframes.isEmpty else {
            completion()
            return
        }
        let animation = PaneDividerAnimation(
            keyframes: keyframes, duration: duration
        ) { [weak self] in
            guard let self else { return }
            self.paneDividerAnimations.removeValue(forKey: key)
            completion()
        }
        paneDividerAnimations[key] = animation
        animation.start()
    }

    private func beginPaneDrag(sourceView: NSView, title: String, at point: NSPoint) {
        restorePaneZoom(containing: sourceView, refocus: false)
        guard let win = sourceView.window,
              sourceView.superview is NSSplitView,
              let content = win.contentView else { return }
        endPaneDrag(at: point, cancelled: true)
        PaneLog.log("drag begin title=\(title) source=\(ObjectIdentifier(sourceView)) "
            + "point=\(NSStringFromPoint(point))")
        let badge = PaneDragBadgeView(
            title: title, interfaceFontFamily: config.interfaceFontFace)
        content.addSubview(badge, positioned: .above, relativeTo: nil)
        paneDragState = PaneDragState(sourceView: sourceView, title: title, badge: badge)
        updatePaneDrag(at: point)
    }

    private func updatePaneDrag(at point: NSPoint) {
        guard var state = paneDragState,
              let win = state.sourceView.window,
              let content = win.contentView else { return }
        let contentPoint = content.convert(point, from: nil)
        state.badge.frame.origin = NSPoint(
            x: min(max(contentPoint.x + 12, 4), content.bounds.maxX - state.badge.frame.width - 4),
            y: min(max(contentPoint.y - 12, 4), content.bounds.maxY - state.badge.frame.height - 4))

        let target = paneLeafViews(in: win).first { candidate in
            guard candidate !== state.sourceView,
                  !candidate.isHiddenOrHasHiddenAncestor else { return false }
            let local = candidate.convert(point, from: nil)
            return candidate.bounds.contains(local)
        }
        let zone = target.map {
            PaneDropZone.resolve(point: $0.convert(point, from: nil), in: $0.bounds)
        }
        if state.targetView !== target || state.zone != zone {
            PaneLog.log("drag target source=\(ObjectIdentifier(state.sourceView)) "
                + "target=\(target.map { String(describing: ObjectIdentifier($0)) } ?? "nil") "
                + "zone=\(zone.map(String.init(describing:)) ?? "nil")")
            let targetFrame = target.flatMap { target in
                zone.map { $0.previewFrame(in: target.bounds).insetBy(dx: 3, dy: 3) }
            }
            if state.targetView === target, let preview = state.preview, let targetFrame {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.16
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    preview.animator().frame = targetFrame
                }
            } else {
                if let oldPreview = state.preview {
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = 0.10
                        oldPreview.animator().alphaValue = 0
                    } completionHandler: {
                        oldPreview.removeFromSuperview()
                    }
                }
                state.preview = nil
                if let target, let targetFrame {
                    let dx = min(8, targetFrame.width / 4)
                    let dy = min(8, targetFrame.height / 4)
                    let preview = PaneDropPreviewView(
                        frame: targetFrame.insetBy(dx: dx, dy: dy))
                    preview.alphaValue = 0
                    preview.autoresizingMask = []
                    target.addSubview(preview, positioned: .above, relativeTo: nil)
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = 0.16
                        context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                        preview.animator().frame = targetFrame
                        preview.animator().alphaValue = 1
                    }
                    state.preview = preview
                }
            }
            state.targetView = target
            state.zone = zone
        }
        paneDragState = state
    }

    private func endPaneDrag(at point: NSPoint, cancelled: Bool) {
        guard let state = paneDragState else { return }
        paneDragState = nil
        PaneLog.log("drag end source=\(ObjectIdentifier(state.sourceView)) cancelled=\(cancelled) "
            + "target=\(state.targetView.map { String(describing: ObjectIdentifier($0)) } ?? "nil") "
            + "zone=\(state.zone.map(String.init(describing:)) ?? "nil")")
        if cancelled, let preview = state.preview {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.10
                preview.animator().alphaValue = 0
            } completionHandler: {
                preview.removeFromSuperview()
            }
        }
        state.badge.removeFromSuperview()
        guard !cancelled, let target = state.targetView, let zone = state.zone else { return }
        movePaneView(state.sourceView, relativeTo: target, zone: zone)
        if let preview = state.preview {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                preview.animator().alphaValue = 0
            } completionHandler: {
                preview.removeFromSuperview()
            }
        }
    }

    // MARK: - collaboration Channels

    func collaborationEndpoint(for view: NSView) -> CollaborationEndpoint {
        let paneID = paneLedgerPaneID(for: view)
        let kind: CollaborationEndpoint.Kind
        let label: String
        let participantID: String?
        if let terminal = view as? TerminalView {
            kind = .terminal
            if let session = sessions.first(where: { $0.view === terminal }),
               let registration = session.channelRegistration
            {
                label = registration.displayName
                participantID = TerminalAgentRegistration.participantID(
                    endpointID: "\(collaborationInstanceID)/\(paneID)")
            } else {
                label = terminal.paneTitle
                participantID = nil
            }
        } else if let utility = view as? UtilityPaneView {
            switch utility.kind {
            case .chat: kind = .chat
            case .browser: kind = .browser
            case .surface: kind = .surface
            case .files: kind = CollaborationEndpoint.Kind(rawValue: "files")
            }
            label = utility.paneHeader.title
            participantID = utility.kind == .chat
                ? utilityRecord(forPane: utility)?.proposedAgentID
                    ?? "\(collaborationInstanceID)/participant/\(paneID)"
                : nil
        } else {
            kind = CollaborationEndpoint.Kind(rawValue: "pane")
            label = paneID
            participantID = nil
        }
        return CollaborationEndpoint(
            id: "\(collaborationInstanceID)/\(paneID)",
            kind: kind,
            label: label,
            participantID: participantID,
            instanceID: collaborationInstanceID)
    }

    private func collaborationParticipant(for view: NSView)
        -> CollaborationParticipant?
    {
        if let terminal = view as? TerminalView,
           let session = sessions.first(where: { $0.view === terminal }),
           let registration = session.channelRegistration
        {
            let endpointID = "\(collaborationInstanceID)/"
                + paneLedgerTerminalID(session)
            return registration.participant(endpointID: endpointID)
        }
        guard let utility = view as? UtilityPaneView,
              utility.kind == .chat,
              let participantID = collaborationEndpoint(for: utility).participantID
        else { return nil }
        return CollaborationParticipant(
            id: participantID,
            displayName: utility.paneHeader.title,
            role: utilityRecord(forPane: utility)?.participantRole
                ?? "coding agent",
            provider: utilityRecord(forPane: utility)?.configuredProvider,
            modelID: utilityRecord(forPane: utility)?.configuredModel,
            capabilities:
                utilityRecord(forPane: utility)?.participantCapabilities
                ?? ["channel.receive", "channel.send"])
    }

    private func terminalChannelEndpoint(
        for session: TerminalSession
    ) -> CollaborationEndpoint {
        let endpointID = "\(collaborationInstanceID)/"
            + paneLedgerTerminalID(session)
        let registration = session.channelRegistration
        // Never hop to main here: Channel socket threads call this while
        // holding operationLock. main.sync deadlocks against the fg-process
        // observer, which takes that lock from main. A slightly stale title
        // is fine for the endpoint label.
        let label = registration?.displayName
            ?? session.paneTitleOverride
            ?? session.agentSessionName
            ?? session.title
        return CollaborationEndpoint(
            id: endpointID,
            kind: .terminal,
            label: label,
            participantID: registration.map { _ in
                TerminalAgentRegistration.participantID(endpointID: endpointID)
            },
            instanceID: collaborationInstanceID)
    }

    private func paneHeader(for view: NSView) -> PaneHeaderView? {
        if let terminal = view as? TerminalView { return terminal.paneHeader }
        if let utility = view as? UtilityPaneView { return utility.paneHeader }
        return nil
    }

    func liveCollaborationPanes() -> [NSView] {
        NSApp.windows.flatMap { paneLeafViews(in: $0) }
    }

    private func channel(for endpointID: String) -> CollaborationChannelState? {
        collaborationProjection.channels.first {
            $0.endpoints.contains(where: { $0.id == endpointID })
        }
    }

    private func channelID(for pane: NSView) -> String? {
        channel(for: collaborationEndpoint(for: pane).id)?.id
    }

    /// The connector remains the room affordance, but Channel is no longer a
    /// pane type. Clicking it shows the lightweight membership summary; drag
    /// still creates or joins the durable room.
    private func activateChannel(for pane: NSView) {
        presentChannelSummary(for: pane)
    }

    private func beginChannelConnectorDrag(sourceView: NSView, at point: NSPoint) {
        endChannelConnectorDrag(at: point, cancelled: true)
        let endpoint = collaborationEndpoint(for: sourceView)
        let existing = channel(for: endpoint.id)
        let color = existing.map { collaborationColor(hex: $0.colorHex) }
            ?? NSColor.controlAccentColor
        let anchor = paneHeader(for: sourceView)?.channelConnectorScreenFrame
        let start = anchor.map { NSPoint(x: $0.midX, y: $0.midY) } ?? point
        channelConnectorDragState = ChannelConnectorDragState(
            sourceView: sourceView,
            sourceEndpoint: endpoint,
            overlay: ChannelWireOverlay(start: start, color: color),
            targetView: nil)
        updateChannelConnectorDrag(at: point)
    }

    private func updateChannelConnectorDrag(at point: NSPoint) {
        guard var state = channelConnectorDragState else { return }
        let target = liveCollaborationPanes().first { candidate in
            guard candidate !== state.sourceView,
                  !candidate.isHiddenOrHasHiddenAncestor,
                  let frame = paneHeader(for: candidate)?.channelConnectorScreenFrame
            else { return false }
            return frame.insetBy(dx: -7, dy: -7).contains(point)
        }
        if state.targetView !== target {
            state.targetView.flatMap(paneHeader(for:))?.setChannelDropTarget(false)
            target.flatMap(paneHeader(for:))?.setChannelDropTarget(true)
            state.targetView = target
        }
        let targetColor = target.flatMap {
            channel(for: collaborationEndpoint(for: $0).id)
        }.map { collaborationColor(hex: $0.colorHex) }
        state.overlay.update(end: point, color: targetColor)
        channelConnectorDragState = state
    }

    private func endChannelConnectorDrag(at point: NSPoint, cancelled: Bool) {
        guard let state = channelConnectorDragState else { return }
        channelConnectorDragState = nil
        state.targetView.flatMap(paneHeader(for:))?.setChannelDropTarget(false)
        state.overlay.close()
        guard !cancelled, let target = state.targetView else { return }
        linkCollaborationPanes(
            source: state.sourceView,
            target: target
        ) { [weak self, weak source = state.sourceView, weak target] result in
            guard case .success = result, let self, let source, let target else {
                return
            }
            self.applyConnectionSideEffects(source: source, target: target)
        }
    }

    /// Every pane connection creates a shared Channel, but some kinds carry
    /// extra meaning: a Files pane syncs its folder onto a terminal/chat
    /// sibling, and a Browser pane scopes itself to the sibling's agent as a
    /// drivable tool. Runs after the link so the Channel already exists.
    private func applyConnectionSideEffects(source: NSView, target: NSView) {
        if let pair = filesConnection(source, target) {
            promptFilePathSync(files: pair.files, other: pair.other)
        }
        if let pair = browserConnection(source, target) {
            announceConnectedBrowser(browser: pair.browser, to: pair.other)
        }
    }

    /// Returns the Files pane and its non-Files partner, in either drag
    /// direction. Files-to-Files carries no sync meaning.
    private func filesConnection(
        _ a: NSView, _ b: NSView
    ) -> (files: UtilityPaneView, other: NSView)? {
        let aFiles = (a as? UtilityPaneView).flatMap { $0.kind == .files ? $0 : nil }
        let bFiles = (b as? UtilityPaneView).flatMap { $0.kind == .files ? $0 : nil }
        if let aFiles, bFiles == nil { return (aFiles, b) }
        if let bFiles, aFiles == nil { return (bFiles, a) }
        return nil
    }

    private func browserConnection(
        _ a: NSView, _ b: NSView
    ) -> (browser: UtilityPaneView, other: NSView)? {
        let aBrowser = (a as? UtilityPaneView).flatMap { $0.kind == .browser ? $0 : nil }
        let bBrowser = (b as? UtilityPaneView).flatMap { $0.kind == .browser ? $0 : nil }
        if let aBrowser, bBrowser == nil { return (aBrowser, b) }
        if let bBrowser, aBrowser == nil { return (bBrowser, a) }
        return nil
    }

    /// Ask which connected pane owns the shared folder direction. The same
    /// non-blocking choice is mirrored into both panes so either endpoint can
    /// resolve it without a modal alert interrupting the connection gesture.
    private func promptFilePathSync(files: UtilityPaneView, other: NSView) {
        guard let controller = utilityRecord(forPane: files)?.controller else { return }
        let filesPath = controller.connectedRootPath
        let otherPath = connectedPanePath(other)
        // Equal paths still need a direction: selecting the terminal makes
        // Files follow its live cwd, while selecting Files detaches that
        // tracking and makes the terminal adopt the tree's root.
        guard filesPath != nil || otherPath != nil else { return }
        let otherLabel = paneHeader(for: other)?.title ?? "pane"
        var choices: [ProjectFolderSwitchChoice] = []
        var actions: [() -> Bool] = []
        if let filesPath {
            choices.append(ProjectFolderSwitchChoice(
                title: "Use Files", path: filesPath))
            actions.append { [weak self, weak controller, weak other] in
                guard let self, let controller, let other,
                      self.applyPathToPane(other, path: filesPath) else {
                    return false
                }
                // Files is authoritative, so it must no longer be following
                // whichever terminal happened to be focused before linking.
                controller.navigateToConnectedPath(filesPath)
                return true
            }
        }
        if let otherPath {
            choices.append(ProjectFolderSwitchChoice(
                title: "Use \(otherLabel)", path: otherPath))
            actions.append { [weak self, weak controller, weak other] in
                guard let self, let controller, let other else { return false }
                if let terminal = other as? TerminalView,
                   let session = self.sessions.first(where: {
                       $0.view === terminal
                   }) {
                    controller.track(session: session)
                } else {
                    controller.navigateToConnectedPath(otherPath)
                }
                return true
            }
        }
        guard !choices.isEmpty else { return }
        showPairedProjectFolderSwitchPrompt(
            first: files,
            second: other,
            choices: choices,
            interfaceFontFamily: config.interfaceFontFace
        ) { index in
            guard actions.indices.contains(index) else { return false }
            return actions[index]()
        }
    }

    private func abbreviatedPath(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    /// A folder picked in Files becomes that panel's root immediately. Every
    /// terminal and Chat in standard project windows then gets its own compact, opt-in
    /// proposal so one pane can switch without silently moving the others.
    private func offerProjectFolderSwitch(
        from files: UtilityPaneView, path: String
    ) {
        guard files.window != nil else { return }
        let panes = NSApp.windows
            .filter {
                $0.tabbingIdentifier == "infinitty"
                    && $0 !== quickTerminal.window
            }
            .flatMap { paneLeafViews(in: $0) }
        for pane in panes where pane !== files {
            if let terminal = pane as? TerminalView,
               let session = sessions.first(where: { $0.view === terminal })
            {
                terminal.dismissProjectFolderSwitchPrompt()
                guard !sameProjectPath(session.currentDirectory(), path) else { continue }
                terminal.showProjectFolderSwitchPrompt(
                    path: path,
                    interfaceFontFamily: config.interfaceFontFace
                ) {
                    [weak self, weak session] in
                    guard let self, let session else { return false }
                    return self.applyPathToPane(session.view, path: path)
                }
                continue
            }
            guard let utility = pane as? UtilityPaneView,
                  utility.kind == .chat,
                  let record = utilityRecord(forPane: utility),
                  let assistant = record.assistant
            else { continue }
            utility.dismissProjectFolderSwitchPrompt()
            guard !sameProjectPath(assistant.workspaceDirectoryForChat(), path)
            else { continue }
            utility.showProjectFolderSwitchPrompt(
                path: path,
                interfaceFontFamily: config.interfaceFontFace
            ) {
                [weak record] in
                record?.assistant?.setWorkspaceDirectory(path)
                record?.controller?.navigateToConnectedPath(path)
                return true
            }
        }
    }

    private func sameProjectPath(_ lhs: String?, _ rhs: String) -> Bool {
        guard let lhs, !lhs.isEmpty else { return false }
        let left = URL(fileURLWithPath: lhs, isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL.path
        let right = URL(fileURLWithPath: rhs, isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL.path
        return left == right
    }

    /// The folder a connected pane currently represents: a terminal's live
    /// cwd, or another panel's displayed root.
    private func connectedPanePath(_ view: NSView) -> String? {
        if let terminal = view as? TerminalView {
            return sessions.first { $0.view === terminal }?.currentDirectory()
        }
        if let utility = view as? UtilityPaneView {
            return utilityRecord(forPane: utility)?.controller?.connectedRootPath
        }
        return nil
    }

    /// Move a connected pane to `path`: terminals cd, panels re-root.
    @discardableResult
    private func applyPathToPane(_ view: NSView, path: String) -> Bool {
        if let terminal = view as? TerminalView,
           let session = sessions.first(where: { $0.view === terminal })
        {
            let foreground = ForegroundProcessTracker.foregroundProcess(
                of: session.pty.pid)
            guard foreground == nil || foreground?.pid == session.pty.pid
            else { return false }
            let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            session.terminal.userDidInput()
            session.pty.write(Array("cd \(quoted)".utf8) + [0x0D])
            return true
        }
        if let utility = view as? UtilityPaneView {
            utilityRecord(forPane: utility)?.controller?
                .navigateToConnectedPath(path)
            return true
        }
        return false
    }

    /// A connected Browser is already drivable through the infinitty_browser_*
    /// MCP tools, but the agent has to guess which instance is "its". Post the
    /// concrete browserId into the shared Channel so the sibling's agent reads
    /// it as scoped context on its next turn.
    private func announceConnectedBrowser(browser: UtilityPaneView, to other: NSView) {
        guard let record = utilityRecord(forPane: browser) else { return }
        let browserID = record.ledgerID
        let targetLabel = paneHeader(for: other)?.title ?? "the connected pane"
        // The Channel is created asynchronously by the link that precedes
        // this call, so resolve it on the next main-queue hop.
        DispatchQueue.main.async { [weak self, weak other] in
            guard let self, let other else { return }
            let endpoint = self.collaborationEndpoint(for: other)
            guard let channel = self.channel(for: endpoint.id) else { return }
            let text = """
                Browser \(browserID) is connected to \(targetLabel). \
                Drive it with the infinitty_browser_* tools using \
                browserId "\(browserID)" (navigate, snapshot, click, type, \
                screenshot). Prefer this browser over opening a new one.
                """
            self.postChannelMessage(text, threadID: nil, channelID: channel.id)
        }
    }

    private func linkCollaborationPanes(
        source: NSView,
        target: NSView,
        completion: ((Result<CollaborationSnapshot, Error>) -> Void)? = nil
    ) {
        let sourceEndpoint = collaborationEndpoint(for: source)
        let targetEndpoint = collaborationEndpoint(for: target)
        let chatParticipants = [source, target]
            .compactMap(collaborationParticipant(for:))
        let actor = CollaborationActor(
            id: "local-user:\(NSUserName())",
            kind: .human,
            displayName: NSFullUserName().isEmpty ? NSUserName() : NSFullUserName())
        let sourceEndpointID = sourceEndpoint.id
        let commandID = UUID().uuidString.lowercased()

        collaborationQueue.async { [weak self, weak source] in
            guard let self else { return }
            do {
                let request = CollaborationControlRequest(
                    op: .linkAndJoin,
                    actor: actor,
                    idempotencyKey: commandID,
                    source: sourceEndpoint,
                    target: targetEndpoint,
                    participants: chatParticipants)
                guard let encoded = CollaborationControlCodec.encode(request) else {
                    throw CollaborationRoomError.invalidValue(
                        field: "request", reason: "could not encode link")
                }
                let result = self.collaborationCoordinator.execute(encoded)
                guard let snapshot = result.snapshot else {
                    throw CollaborationRoomError.invalidValue(
                        field: "coordinator", reason: result.response)
                }
                guard snapshot.channels.contains(where: {
                    $0.endpoints.contains(where: {
                        $0.id == sourceEndpointID
                            || $0.id == targetEndpoint.id
                    })
                }) else {
                    throw CollaborationRoomError.invalidValue(
                        field: "channel", reason: "link produced no Channel")
                }
                DispatchQueue.main.async { [weak self] in
                    self?.applyCollaborationProjection(snapshot)
                    completion?(.success(snapshot))
                }
            } catch {
                self.appControl.broadcast([
                    "event": "channel-error",
                    "commandId": commandID,
                    "message": String(describing: error),
                ])
                DispatchQueue.main.async { [weak self, weak source] in
                    if let self, let source {
                        NSSound.beep()
                        self.presentChannelSummary(
                            for: source,
                            errorMessage: String(describing: error))
                    }
                    completion?(.failure(error))
                }
            }
        }
    }

    private func applyCollaborationProjection(_ snapshot: CollaborationSnapshot) {
        dispatchPrecondition(condition: .onQueue(.main))
        collaborationProjection = snapshot
        for pane in liveCollaborationPanes() {
            let endpointID = collaborationEndpoint(for: pane).id
            let state = channel(for: endpointID)
            let color = state.map { collaborationColor(hex: $0.colorHex) }
            let memberCount = state.map(connectedPaneCount) ?? 0
            if let terminal = pane as? TerminalView {
                terminal.setChannel(
                    name: state?.name, color: color, memberCount: memberCount)
                terminal.setPaneAccent(color)
            } else if let utility = pane as? UtilityPaneView {
                utility.setChannel(
                    name: state?.name, color: color, memberCount: memberCount)
                utility.setPaneAccent(color)
            }
        }
        presentPendingProposalConsents(snapshot)
        for proposal in snapshot.proposals
        where [.approved, .provisioning].contains(proposal.state)
            && proposal.spec.presentation == .visual
            && (proposal.spec.targetInstanceID == nil
                || proposal.spec.targetInstanceID
                    == collaborationInstanceID)
        {
            provisionApprovedProposal(proposal)
        }
    }

    private func refreshCollaborationProjection() {
        applyCollaborationProjection(collaborationProjection)
    }

    private func configureCollaboration(
        for record: UtilityPanelRecord,
        assistant: PetAssistant
    ) {
        guard record.kind == .chat else { return }
        assistant.configureCollaboration(
            contextProvider: { [weak self, weak record] in
                guard let self, let record else { return nil }
                let endpointID = self.collaborationEndpoint(for: record.pane).id
                return CollaborationChatContext(
                    snapshot: self.authoritativeCollaborationSnapshot(),
                    endpointID: endpointID)
            },
            messagePublisher: { [weak self, weak record] emission in
                guard let self, let record else { return }
                self.publishCollaborationMessage(emission, for: record)
            },
            identityPublisher: { [weak self, weak record] provider, model in
                guard let self, let record else { return }
                self.updateCollaborationMembership(
                    for: record.pane,
                    provenance: (provider, model))
            })
    }

    /// Provider turns read through the room's serial lane instead of the
    /// eventually-applied AppKit projection. `sync` waits behind any prompt or
    /// response publication already queued by a peer, closing the race where
    /// a fast next turn could miss a response that was visible in the other
    /// Chat but not yet painted into `collaborationProjection`.
    private func authoritativeCollaborationSnapshot() -> CollaborationSnapshot {
        let fallback = collaborationProjection
        return collaborationQueue.sync {
            collaborationCoordinator.snapshot() ?? fallback
        }
    }

    private func leaveCollaborationPane(_ pane: NSView) {
        let endpointID = collaborationEndpoint(for: pane).id
        let actor = CollaborationActor(
            id: "local-user:\(NSUserName())",
            kind: .human,
            displayName: NSFullUserName().isEmpty
                ? NSUserName()
                : NSFullUserName())
        // Leave is fire-and-forget on the Channel queue. Waiting here on
        // main freezes every PTY in the window (and deadlocks if a pane
        // socket is in main.sync under operationLock).
        collaborationQueue.async { [weak self] in
            guard let self else { return }
            let result: Result<CollaborationSnapshot?, Error> = {
                guard self.collaborationCoordinator.snapshot()?.channels.contains(where: {
                          $0.endpoints.contains(where: { $0.id == endpointID })
                      }) == true
                else { return .success(nil) }
                let request = CollaborationControlRequest(
                    op: .leave,
                    actor: actor,
                    idempotencyKey:
                        "pane-leave:\(endpointID):\(UUID().uuidString)",
                    endpointID: endpointID)
                guard let encoded = CollaborationControlCodec.encode(request) else {
                    return .failure(CollaborationRoomError.invalidValue(
                        field: "request", reason: "could not encode leave"))
                }
                let executed = self.collaborationCoordinator.execute(encoded)
                guard let snapshot = executed.snapshot else {
                    return .failure(CollaborationRoomError.invalidValue(
                        field: "coordinator", reason: executed.response))
                }
                return .success(snapshot)
            }()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                switch result {
                case .success(let snapshot):
                    if let snapshot { self.applyCollaborationProjection(snapshot) }
                case .failure(let error):
                    self.appControl.broadcast([
                        "event": "channel-error",
                        "endpointId": endpointID,
                        "message": String(describing: error),
                    ])
                }
            }
        }
    }

    private func updateCollaborationMembership(
        for pane: NSView,
        provenance: (provider: String?, model: String?)? = nil
    ) {
        let endpoint = collaborationEndpoint(for: pane)
        let snapshot = authoritativeCollaborationSnapshot()
        guard let channel = snapshot.channels.first(where: {
            $0.endpoints.contains(where: { $0.id == endpoint.id })
        }) else { return }
        let previous = endpoint.participantID.flatMap { participantID in
            channel.participants.first { $0.id == participantID }
        }
        let participant = previous.map {
            let provider: String?
            let model: String?
            if let provenance {
                provider = provenance.provider
                model = provenance.model
            } else {
                provider = $0.provider
                model = $0.modelID
            }
            return CollaborationParticipant(
                id: $0.id,
                displayName: endpoint.label,
                role: $0.role,
                provider: provider,
                modelID: model,
                capabilities: $0.capabilities)
        }
        if channel.endpoints.first(where: { $0.id == endpoint.id }) == endpoint,
           participant == previous
        {
            return
        }
        let actor = CollaborationActor(
            id: "local-user:\(NSUserName())",
            kind: .human,
            displayName: NSFullUserName().isEmpty
                ? NSUserName()
                : NSFullUserName())
        do {
            let updated: CollaborationSnapshot = try collaborationQueue.sync {
                let request = CollaborationControlRequest(
                    op: .updateMembership,
                    actor: actor,
                    idempotencyKey:
                        "membership-update:\(endpoint.id):\(UUID().uuidString)",
                    channelID: channel.id,
                    endpoint: endpoint,
                    participant: participant)
                guard let encoded = CollaborationControlCodec.encode(request) else {
                    throw CollaborationRoomError.invalidValue(
                        field: "request",
                        reason: "could not encode membership update")
                }
                let result = collaborationCoordinator.execute(encoded)
                guard let snapshot = result.snapshot else {
                    throw CollaborationRoomError.invalidValue(
                        field: "coordinator", reason: result.response)
                }
                return snapshot
            }
            applyCollaborationProjection(updated)
        } catch {
            if let previous {
                paneHeader(for: pane)?.title = previous.displayName
            }
            appControl.broadcast([
                "event": "channel-error",
                "endpointId": endpoint.id,
                "message": String(describing: error),
            ])
            NSSound.beep()
        }
    }

    private func publishCollaborationMessage(
        _ emission: CollaborationChatEmission,
        for record: UtilityPanelRecord
    ) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self, weak record] in
                guard let self, let record else { return }
                self.publishCollaborationMessage(emission, for: record)
            }
            return
        }
        let endpoint = collaborationEndpoint(for: record.pane)
        guard let channel = channel(for: endpoint.id),
              let participantID = endpoint.participantID
        else { return }

        let actor: CollaborationActor
        let authorID: String
        switch emission.kind {
        case .humanPrompt:
            authorID = "human:\(NSUserName())"
            actor = CollaborationActor(
                id: authorID,
                kind: .human,
                displayName: NSFullUserName().isEmpty
                    ? NSUserName()
                    : NSFullUserName())
        case .agentResponse:
            authorID = participantID
            actor = CollaborationActor(
                id: participantID,
                kind: .agent,
                displayName: record.pane.paneHeader.title)
        case .runtimeFailure:
            if emission.agentName != nil {
                // Ensemble children are in-pane identities, not registered
                // Channel participants. Keep authorization on the Chat pane
                // participant and carry attribution in the bounded text.
                authorID = participantID
                actor = CollaborationActor(
                    id: participantID,
                    kind: .agent,
                    displayName: record.pane.paneHeader.title)
            } else {
                authorID = "system:runtime"
                actor = CollaborationActor(
                    id: authorID,
                    kind: .system,
                    displayName:
                        "Runtime for \(record.pane.paneHeader.title)")
            }
        }
        let messageText: String
        if emission.kind == .runtimeFailure {
            let subject = emission.agentName.map { "[\($0)] " } ?? ""
            messageText = subject
                + "Runtime failure for \(record.pane.paneHeader.title): "
                + emission.text
        } else if let agentName = emission.agentName {
            messageText = "[\(agentName)] \(emission.text)"
        } else {
            messageText = emission.text
        }
        let messageID = UUID().uuidString.lowercased()
        let message = CollaborationMessage(
            id: messageID,
            threadID: emission.threadID,
            authorID: authorID,
            text: CollaborationMessage.boundedChannelText(messageText))

        collaborationQueue.async { [weak self] in
            guard let self else { return }
            let request = CollaborationControlRequest(
                op: .postMessage,
                actor: actor,
                idempotencyKey: "chat-message:\(messageID)",
                channelID: channel.id,
                message: message)
            if let encoded = CollaborationControlCodec.encode(request) {
                let result = self.collaborationCoordinator.execute(encoded)
                if let snapshot = result.snapshot {
                    DispatchQueue.main.async { [weak self] in
                        self?.applyCollaborationProjection(snapshot)
                    }
                    return
                }
                self.appControl.broadcast([
                    "event": "channel-error",
                    "messageId": messageID,
                    "message": result.response,
                ])
            } else {
                self.appControl.broadcast([
                    "event": "channel-error",
                    "messageId": messageID,
                    "message": "Could not encode Channel message.",
                ])
            }
        }
    }

    private func postChannelMessage(
        _ text: String,
        threadID: String?,
        channelID: String
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let actorID = "human:\(NSUserName())"
        let actor = CollaborationActor(
            id: actorID,
            kind: .human,
            displayName: NSFullUserName().isEmpty
                ? NSUserName()
                : NSFullUserName())
        let message = CollaborationMessage(
            id: UUID().uuidString.lowercased(),
            threadID: threadID,
            authorID: actorID,
            text: CollaborationMessage.boundedChannelText(trimmed))
        collaborationQueue.async { [weak self] in
            guard let self else { return }
            let request = CollaborationControlRequest(
                op: .postMessage,
                actor: actor,
                idempotencyKey: "channel-room-message:\(message.id)",
                channelID: channelID,
                message: message)
            guard let encoded = CollaborationControlCodec.encode(request) else {
                self.appControl.broadcast([
                    "event": "channel-error",
                    "channelId": channelID,
                    "message": "Could not encode Channel message.",
                ])
                return
            }
            let result = self.collaborationCoordinator.execute(encoded)
            guard let snapshot = result.snapshot else {
                self.appControl.broadcast([
                    "event": "channel-error",
                    "channelId": channelID,
                    "message": result.response,
                ])
                return
            }
            self.appControl.broadcast([
                "event": "channel-message",
                "channelId": channelID,
                "messageId": message.id,
                "threadId": threadID ?? "",
            ])
            DispatchQueue.main.async { [weak self] in
                self?.applyCollaborationProjection(snapshot)
            }
        }
    }


    private func presentPendingProposalConsents(
        _ snapshot: CollaborationSnapshot
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let window = standardKeyWindow()
                ?? NSApp.windows.first(where: {
                    $0.tabbingIdentifier == "infinitty"
                        && $0 !== quickTerminal.window
                })
        else { return }
        for proposal in snapshot.proposals
        where proposal.state == .pending
            && !presentedProposalIDs.contains(proposal.spec.id)
        {
            presentedProposalIDs.insert(proposal.spec.id)
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText =
                "Create “\(proposal.spec.roomName)” with "
                + "\(proposal.spec.agents.count) agents?"
            let agentDetails = proposal.spec.agents.map { agent in
                let model = agent.modelID.map { " / \($0)" } ?? ""
                let scopes = agent.responsibilityScopes.isEmpty
                    ? "no file scope declared"
                    : agent.responsibilityScopes.joined(separator: ", ")
                return
                    "\(agent.displayName) — \(agent.role)\n"
                    + "\(agent.runtime.rawValue) · \(agent.provider)\(model)\n"
                    + "Owns: \(scopes)"
            }.joined(separator: "\n\n")
            let workspace = proposal.spec.workspaceStrategy.rawValue
                .replacingOccurrences(of: "_", with: " ")
            let target = proposal.spec.targetInstanceID.map {
                "\nTarget instance: \($0)"
            } ?? ""
            alert.informativeText =
                "\(proposal.spec.objective)\n\n"
                + "Workspace: \(proposal.spec.workspaceRoot)\n"
                + "Workspace mode: \(workspace)\n"
                + "Presentation: \(proposal.spec.presentation.rawValue)"
                + "\(target)\n\n"
                + agentDetails
                + "\n\nNothing is created until you approve."
            alert.addButton(withTitle: "Create room and agents")
            alert.addButton(withTitle: "Deny")
            alert.beginSheetModal(for: window) {
                [weak self] response in
                self?.decideChannelProposal(
                    proposalID: proposal.spec.id,
                    digest: proposal.digest,
                    approved:
                        response == .alertFirstButtonReturn)
            }
        }
    }

    private func decideChannelProposal(
        proposalID: String,
        digest: String,
        approved: Bool
    ) {
        let actor = CollaborationActor(
            id: "local-user:\(NSUserName())",
            kind: .human,
            displayName: NSFullUserName().isEmpty
                ? NSUserName()
                : NSFullUserName())
        collaborationQueue.async { [weak self] in
            guard let self else { return }
            let request = CollaborationControlRequest(
                op: approved ? .approveProposal : .denyProposal,
                actor: actor,
                idempotencyKey:
                    "proposal-decision:\(proposalID):"
                    + "\(approved ? "approve" : "deny")",
                proposalID: proposalID,
                proposalDigest: digest,
                reason: approved
                    ? nil
                    : "Denied by the local user")
            guard let encoded =
                    CollaborationControlCodec.encode(request)
            else { return }
            let result = self.collaborationCoordinator
                .executeHumanDecision(encoded)
            guard let snapshot = result.snapshot else {
                self.appControl.broadcast([
                    "event": "channel-proposal-error",
                    "proposalId": proposalID,
                    "message": result.response,
                ])
                return
            }
            self.appControl.broadcast([
                "event": approved
                    ? "channel-proposal-approved"
                    : "channel-proposal-denied",
                "proposalId": proposalID,
            ])
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.applyCollaborationProjection(snapshot)
            }
        }
    }

    private func provisionApprovedProposal(
        _ proposal: CollaborationRoomProposal
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard [.approved, .provisioning].contains(proposal.state),
              proposal.spec.presentation == .visual,
              proposal.spec.targetInstanceID == nil
                || proposal.spec.targetInstanceID
                    == collaborationInstanceID,
              provisioningProposalIDs.insert(proposal.spec.id).inserted
        else { return }
        Task { [weak self] in
            await self?.provisionApprovedProposalOffMain(
                proposal)
        }
    }

    private func provisionApprovedProposalOffMain(
        _ proposal: CollaborationRoomProposal
    ) async {
        var preparedCloudAdapters:
            [any CollaborationAgentRuntimeAdapter] = []
        defer {
            _ = self.onMain {
                self.provisioningProposalIDs.remove(proposal.spec.id)
            }
        }
        do {
                guard let authoritativeSnapshot =
                        self.collaborationCoordinator.snapshot(),
                      let authoritativeProposal =
                        authoritativeSnapshot.proposals.first(where: {
                            $0.spec.id == proposal.spec.id
                        }),
                      authoritativeProposal.digest == proposal.digest
                else {
                    return
                }

                var snapshot: CollaborationSnapshot
                switch authoritativeProposal.state {
                case .approved:
                    snapshot = try self.executeOrchestrationMutation(
                        CollaborationControlRequest(
                            op: .startProvisioning,
                            actor: self.orchestrationActor(),
                            idempotencyKey:
                                "proposal:\(proposal.spec.id):provision:"
                                + "\(proposal.updatedAt.timeIntervalSince1970)",
                            proposalID: proposal.spec.id,
                            proposalDigest: proposal.digest))
                case .provisioning:
                    snapshot = authoritativeSnapshot
                default:
                    // Projection delivery is asynchronous. An older approved
                    // or provisioning snapshot can arrive after this proposal
                    // has already reached running or another terminal state.
                    // Treat that delivery as stale instead of corrupting the
                    // authoritative outcome with a synthetic failure.
                    return
                }

                let workspaceMode: AgentWorkspaceMode =
                    proposal.spec.workspaceStrategy == .worktrees
                    ? .worktree
                    : .shared
                var workspaces: [String: ProvisionedAgentWorkspace] = [:]
                for agent in proposal.spec.agents {
                    if agent.runtime == .cloud,
                       agent.provider != "codex",
                       agent.provider != "claude"
                    {
                        throw CollaborationRoomError.invalidValue(
                            field: "cloud provider",
                            reason:
                                "cloud agents currently require the real Codex "
                                + "or Claude server adapter")
                    }
                    workspaces[agent.id] =
                        try self.agentWorkspaceProvisioner.provision(
                            repositoryRoot: proposal.spec.workspaceRoot,
                            channelID: proposal.spec.channelID,
                            participantID: agent.id,
                            mode: workspaceMode)
                }
                var cloudBindings:
                    [String: CollaborationCloudChatBindings] = [:]
                var cloudAdapters:
                    [String: any CollaborationAgentRuntimeAdapter] =
                        [:]
                for agent in proposal.spec.agents
                where agent.runtime == .cloud {
                    guard let workspace = workspaces[agent.id] else {
                        throw CollaborationRoomError.invalidValue(
                            field: "cloud workspace",
                            reason:
                                "approved workspace is unavailable for "
                                + agent.id)
                    }
                    let previous =
                        proposal.runtimeReceipts.first {
                            $0.agentID == agent.id
                        }
                    let adapter = try self.cloudRuntimeFactory
                        .makeAdapter(
                            context:
                                CollaborationCloudRuntimeContext(
                                    proposalID: proposal.spec.id,
                                    agent: agent,
                                    workspace:
                                        agent.cloudConnection?
                                            .remoteWorkspace
                                        ?? workspace.path,
                                    previousReceipt: previous))
                    let preparedReceipt = try await adapter.prepare()
                    preparedCloudAdapters.append(adapter)
                    if previous == nil {
                        snapshot =
                            try self.executeOrchestrationMutation(
                                CollaborationControlRequest(
                                    op: .recordRuntimeSession,
                                    actor:
                                        self.orchestrationActor(),
                                    idempotencyKey:
                                        "proposal:"
                                        + "\(proposal.spec.id):runtime:"
                                        + agent.id,
                                    proposalID: proposal.spec.id,
                                    proposalDigest: proposal.digest,
                                    runtimeReceipt:
                                        preparedReceipt))
                    }
                    cloudBindings[agent.id] =
                        CollaborationCloudChatBindings(
                            adapter: adapter)
                    cloudAdapters[agent.id] = adapter
                }

                if !snapshot.channels.contains(where: {
                    $0.id == proposal.spec.channelID
                }) {
                    snapshot = try self.executeOrchestrationMutation(
                        CollaborationControlRequest(
                            op: .create,
                            actor: self.orchestrationActor(),
                            idempotencyKey:
                                "proposal:\(proposal.spec.id):create-channel",
                            channelID: proposal.spec.channelID,
                            name: proposal.spec.roomName))
                }
                let visual = try await self.makeApprovedVisualAgents(
                    proposal: proposal,
                    snapshot: snapshot,
                    workspaces: workspaces,
                    cloudBindings: cloudBindings,
                    cloudAdapters: cloudAdapters)
                snapshot = visual.snapshot

                for agent in visual.agents {
                    if snapshot.channels.first(where: {
                        $0.id == proposal.spec.channelID
                    })?.endpoints.contains(where: {
                        $0.id == agent.endpoint.id
                    }) != true {
                        snapshot = try self.executeOrchestrationMutation(
                            CollaborationControlRequest(
                                op: .linkAndJoin,
                                actor: self.orchestrationActor(),
                                idempotencyKey:
                                    "proposal:\(proposal.spec.id):link:"
                                    + agent.spec.id,
                                channelID: proposal.spec.channelID,
                                source: visual.roomEndpoint,
                                target: agent.endpoint,
                                participants: [agent.participant]))
                    }
                }

                for agent in proposal.spec.agents {
                    for (index, scope) in
                        agent.responsibilityScopes.enumerated()
                    {
                        let claimID =
                            "\(proposal.spec.id)-\(agent.id)-scope-\(index)"
                        let channel = snapshot.channels.first {
                            $0.id == proposal.spec.channelID
                        }
                        if channel?.responsibilities.contains(where: {
                            $0.id == claimID
                        }) == true {
                            continue
                        }
                        snapshot = try self.executeOrchestrationMutation(
                            CollaborationControlRequest(
                                op: .claim,
                                actor: self.orchestrationActor(),
                                idempotencyKey:
                                    "proposal:\(proposal.spec.id):claim:"
                                    + "\(agent.id):\(index)",
                                channelID: proposal.spec.channelID,
                                claim: CollaborationResponsibility(
                                    id: claimID,
                                    scope: scope,
                                    summary: agent.role,
                                    ownerID: agent.id)))
                    }
                }

                let plan = proposal.spec.agents.enumerated().map {
                    index, agent in
                    CollaborationPlanItem(
                        id: "\(proposal.spec.id)-agent-\(index)",
                        title: "\(agent.displayName): \(agent.role)",
                        status: .inProgress,
                        ownerID: agent.id)
                }
                snapshot = try self.executeOrchestrationMutation(
                    CollaborationControlRequest(
                        op: .replacePlan,
                        actor: self.orchestrationActor(),
                        idempotencyKey:
                            "proposal:\(proposal.spec.id):publish-plan",
                        channelID: proposal.spec.channelID,
                        plan: plan))

                let kickoffID = "\(proposal.spec.id)-kickoff"
                snapshot = try self.executeOrchestrationMutation(
                    CollaborationControlRequest(
                        op: .postMessage,
                        actor: self.orchestrationActor(),
                        idempotencyKey:
                            "proposal:\(proposal.spec.id):room-kickoff",
                        channelID: proposal.spec.channelID,
                        message: CollaborationMessage(
                            id: kickoffID,
                            threadID: nil,
                            authorID: self.orchestrationActor().id,
                            text:
                                "Approved objective: "
                                + proposal.spec.objective)))

                await self.onMainAsync {
                    self.applyCollaborationProjection(snapshot)
                    for agent in visual.agents {
                        let peers = proposal.spec.agents
                            .filter { $0.id != agent.spec.id }
                            .map { "\($0.displayName) — \($0.role)" }
                            .joined(separator: "\n")
                        let scopes =
                            agent.spec.responsibilityScopes.isEmpty
                            ? "No exclusive file scope was assigned."
                            : "Your exclusive scopes:\n"
                                + agent.spec.responsibilityScopes
                                    .joined(separator: "\n")
                        let prompt =
                            "You are \(agent.spec.displayName), "
                            + "\(agent.spec.role), in Channel "
                            + "\(proposal.spec.roomName).\n\n"
                            + "Objective:\n\(proposal.spec.objective)\n\n"
                            + "\(scopes)\n\n"
                            + "Peers:\n\(peers.isEmpty ? "None" : peers)\n\n"
                            + "Use the shared Channel plan and messages to "
                            + "coordinate. Do not modify another participant's "
                            + "claimed scope. Report only work and tool results "
                            + "you actually observed."
                        agent.record.assistant?.submitFromControl(
                            prompt,
                            model: "Auto",
                            effort: "Auto")
                    }
                }

                snapshot = try self.executeOrchestrationMutation(
                    CollaborationControlRequest(
                        op: .markProposalRunning,
                        actor: self.orchestrationActor(),
                        idempotencyKey:
                            "proposal:\(proposal.spec.id):running",
                        proposalID: proposal.spec.id,
                        proposalDigest: proposal.digest))
                self.appControl.broadcast([
                    "event": "channel-room-running",
                    "proposalId": proposal.spec.id,
                    "channelId": proposal.spec.channelID,
                    "agentCount": proposal.spec.agents.count,
                ])
                await self.onMainAsync {
                    self.applyCollaborationProjection(snapshot)
                }
        } catch {
            for adapter in preparedCloudAdapters {
                await adapter.close()
            }
            self.markProposalProvisioningFailed(
                proposal,
                error: error)
        }
    }

    private struct ApprovedVisualAgent {
        let spec: CollaborationAgentSpec
        let record: UtilityPanelRecord
        let endpoint: CollaborationEndpoint
        let participant: CollaborationParticipant
    }

    private struct ApprovedVisualRoom {
        let snapshot: CollaborationSnapshot
        /// Stable non-visual endpoint used only to seed membership in a room
        /// that may begin with one agent. It replaces the deleted Channel pane
        /// as the durable link source without creating any AppKit surface.
        let roomEndpoint: CollaborationEndpoint
        let agents: [ApprovedVisualAgent]
    }

    private func makeApprovedVisualAgents(
        proposal: CollaborationRoomProposal,
        snapshot: CollaborationSnapshot,
        workspaces: [String: ProvisionedAgentWorkspace],
        cloudBindings:
            [String: CollaborationCloudChatBindings],
        cloudAdapters:
            [String: any CollaborationAgentRuntimeAdapter]
    ) async throws -> ApprovedVisualRoom {
        guard let result = await onMainAsync({ () -> ApprovedVisualRoom? in
            self.applyCollaborationProjection(snapshot)
            guard let window = self.standardKeyWindow()
                    ?? NSApp.windows.first(where: {
                        $0.tabbingIdentifier == "infinitty"
                            && $0 !== self.quickTerminal.window
                    }),
                  let initialAnchor = self.focusedPaneLeaf(in: window)
                    ?? self.activeSessions(in: window).first?.view
                    ?? self.paneLeafViews(in: window).first
                    ?? self.terminalRoot(of: window),
                  initialAnchor.window === window
            else { return nil }
            var anchor = initialAnchor
            var agents: [ApprovedVisualAgent] = []
            for spec in proposal.spec.agents {
                guard let workspace = workspaces[spec.id] else {
                    return nil
                }
                let record: UtilityPanelRecord
                if let existing = self.utilityPanels.values
                    .flatMap({ $0 })
                    .first(where: {
                        $0.proposalID == proposal.spec.id
                            && $0.proposedAgentID == spec.id
                    })
                {
                    record = existing
                } else {
                    let chatConfig: AppConfig
                    switch self.configuredChat(
                        provider: spec.provider,
                        model: spec.modelID)
                    {
                    case .success(let value):
                        chatConfig = value
                    case .failure:
                        return nil
                    }
                    guard let created = self.openUtilityPanel(
                        .chat,
                        in: window,
                        relativeTo: anchor,
                        vertical: true,
                        forceNewInstance: true,
                        chatConfiguration: chatConfig,
                        chatWorkspaceDirectory:
                            spec.cloudConnection?.remoteWorkspace
                            ?? workspace.path,
                        chatTitle: spec.displayName,
                        chatRole: spec.role,
                        chatBackendRunner:
                            cloudBindings[spec.id]?.backendRunner,
                        chatConversationReleaser:
                            cloudBindings[spec.id]?.cancel)
                    else { return nil }
                    created.proposalID = proposal.spec.id
                    created.proposedAgentID = spec.id
                    created.cloudRuntimeAdapter =
                        cloudAdapters[spec.id]
                    created.participantCapabilities = Array(Set(
                        spec.capabilities
                            + ["channel.receive", "channel.send"]))
                        .sorted()
                    record = created
                }
                anchor = record.pane
                let endpoint = self.collaborationEndpoint(
                    for: record.pane)
                guard let participant =
                        self.collaborationParticipant(for: record.pane)
                else { return nil }
                agents.append(ApprovedVisualAgent(
                    spec: spec,
                    record: record,
                    endpoint: endpoint,
                    participant: participant))
            }
            let roomEndpoint = CollaborationEndpoint(
                id: "\(self.collaborationInstanceID)/room-anchor/"
                    + proposal.spec.channelID,
                kind: .channel,
                label: proposal.spec.roomName,
                participantID: nil,
                instanceID: self.collaborationInstanceID)
            return ApprovedVisualRoom(
                snapshot: snapshot,
                roomEndpoint: roomEndpoint,
                agents: agents)
        }) else {
            throw CollaborationRoomError.invalidValue(
                field: "visual host",
                reason:
                    "could not create the approved Chat panes")
        }
        return result
    }

    private func executeOrchestrationMutation(
        _ request: CollaborationControlRequest
    ) throws -> CollaborationSnapshot {
        guard let encoded = CollaborationControlCodec.encode(request)
        else {
            throw CollaborationRoomError.invalidValue(
                field: "orchestration request",
                reason: "could not encode")
        }
        let result = collaborationCoordinator.execute(encoded)
        guard let snapshot = result.snapshot else {
            throw CollaborationRoomError.invalidValue(
                field: "orchestration request",
                reason: result.response)
        }
        return snapshot
    }

    private func orchestrationActor() -> CollaborationActor {
        CollaborationActor(
            id: "system:orchestrator:\(collaborationInstanceID)",
            kind: .system,
            displayName: "Infinitty room orchestrator")
    }

    private func markProposalProvisioningFailed(
        _ proposal: CollaborationRoomProposal,
        error: Error
    ) {
        let reason = String(describing: error)
        let request = CollaborationControlRequest(
            op: .markProposalFailed,
            actor: orchestrationActor(),
            idempotencyKey:
                "proposal:\(proposal.spec.id):failed:"
                + UUID().uuidString.lowercased(),
            proposalID: proposal.spec.id,
            proposalDigest: proposal.digest,
            reason: reason)
        let snapshot = try? executeOrchestrationMutation(request)
        appControl.broadcast([
            "event": "channel-room-failed",
            "proposalId": proposal.spec.id,
            "message": reason,
        ])
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.provisioningProposalIDs.remove(proposal.spec.id)
            if let snapshot {
                self.applyCollaborationProjection(snapshot)
            }
        }
    }

    /// Logical room anchors replace the deleted Channel pane for one-agent
    /// provisioning, but badges and summaries count only real visible panes.
    private func connectedPaneCount(_ channel: CollaborationChannelState) -> Int {
        channel.endpoints.filter { $0.kind != .channel }.count
    }

    private func collaborationColor(hex: String) -> NSColor {
        let value = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard value.count == 6, let rgb = UInt32(value, radix: 16) else {
            return NSColor.controlAccentColor
        }
        return NSColor(
            calibratedRed: CGFloat((rgb >> 16) & 0xff) / 255,
            green: CGFloat((rgb >> 8) & 0xff) / 255,
            blue: CGFloat(rgb & 0xff) / 255,
            alpha: 1)
    }

    private func presentChannelSummary(
        for pane: NSView,
        errorMessage: String? = nil
    ) {
        guard let header = paneHeader(for: pane) else { return }
        channelPopover?.close()

        let endpoint = collaborationEndpoint(for: pane)
        let state = channel(for: endpoint.id)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)

        func label(_ text: String, size: CGFloat, weight: NSFont.Weight) -> NSTextField {
            let field = NSTextField(wrappingLabelWithString: text)
            field.font = InterfaceTypography.appKitFont(
                family: config.interfaceFontFace, size: size, weight: weight)
            field.textColor = .labelColor
            field.maximumNumberOfLines = 0
            field.preferredMaxLayoutWidth = 320
            return field
        }

        func separator() -> NSView {
            let view = NSView()
            view.wantsLayer = true
            view.layer?.backgroundColor = NSColor.separatorColor
                .withAlphaComponent(0.55).cgColor
            view.heightAnchor.constraint(equalToConstant: 1).isActive = true
            return view
        }

        func sectionTitle(_ text: String) -> NSTextField {
            let field = label(text, size: 11, weight: .semibold)
            field.textColor = .secondaryLabelColor
            return field
        }

        if let errorMessage {
            let error = label(errorMessage, size: 12, weight: .medium)
            error.textColor = .systemRed
            stack.addArrangedSubview(error)
        }
        if let state {
            let projection = ChannelPopoverProjection(channel: state)
            let titleRow = NSStackView()
            titleRow.orientation = .horizontal
            titleRow.alignment = .centerY
            titleRow.spacing = 8
            let color = collaborationColor(hex: state.colorHex)
            let channelDot = NSView()
            channelDot.wantsLayer = true
            channelDot.layer?.backgroundColor = color.cgColor
            channelDot.layer?.cornerRadius = 4
            channelDot.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                channelDot.widthAnchor.constraint(equalToConstant: 8),
                channelDot.heightAnchor.constraint(equalToConstant: 8),
            ])
            let title = label(projection.title, size: 16, weight: .semibold)
            titleRow.addArrangedSubview(channelDot)
            titleRow.addArrangedSubview(title)
            stack.addArrangedSubview(titleRow)
            let summary = label(projection.summary, size: 11, weight: .regular)
            summary.textColor = .secondaryLabelColor
            stack.addArrangedSubview(summary)
            stack.setCustomSpacing(12, after: summary)
            stack.addArrangedSubview(separator())
            stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)
            stack.addArrangedSubview(sectionTitle("Members · \(projection.members.count)"))

            for member in projection.members {
                let itemStack = NSStackView()
                itemStack.orientation = .horizontal
                itemStack.spacing = 8
                itemStack.alignment = .centerY
                itemStack.distribution = .fill
                itemStack.edgeInsets = NSEdgeInsets(top: 5, left: 4, bottom: 5, right: 2)
                itemStack.wantsLayer = true
                itemStack.layer?.cornerRadius = 6

                let icon = NSImageView(image: NSImage(
                    systemSymbolName: member.symbolName,
                    accessibilityDescription: nil) ?? NSImage())
                icon.contentTintColor = .secondaryLabelColor
                icon.symbolConfiguration = NSImage.SymbolConfiguration(
                    pointSize: 12, weight: .regular)
                icon.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    icon.widthAnchor.constraint(equalToConstant: 18),
                    icon.heightAnchor.constraint(equalToConstant: 18),
                ])
                itemStack.addArrangedSubview(icon)

                let copy = NSStackView()
                copy.orientation = .vertical
                copy.alignment = .leading
                copy.spacing = 2
                let name = label(member.name, size: 12, weight: .semibold)
                name.maximumNumberOfLines = 1
                let detail = label(member.detail, size: 10, weight: .regular)
                detail.textColor = .secondaryLabelColor
                detail.maximumNumberOfLines = 1
                let statusRow = NSStackView()
                statusRow.orientation = .horizontal
                statusRow.alignment = .centerY
                statusRow.spacing = 4
                let statusIcon = NSImageView(image: NSImage(
                    systemSymbolName: member.statusSymbolName,
                    accessibilityDescription: nil) ?? NSImage())
                statusIcon.contentTintColor = member.isWaiting
                    ? .systemOrange : .tertiaryLabelColor
                statusIcon.symbolConfiguration = NSImage.SymbolConfiguration(
                    pointSize: 8, weight: .regular)
                statusIcon.translatesAutoresizingMaskIntoConstraints = false
                statusIcon.widthAnchor.constraint(equalToConstant: 10).isActive = true
                statusIcon.heightAnchor.constraint(equalToConstant: 10).isActive = true
                let status = label(member.statusText, size: 10, weight: .regular)
                status.textColor = member.isWaiting
                    ? .systemOrange : .secondaryLabelColor
                status.maximumNumberOfLines = 1
                status.lineBreakMode = .byTruncatingTail
                statusRow.addArrangedSubview(statusIcon)
                statusRow.addArrangedSubview(status)
                copy.addArrangedSubview(name)
                copy.addArrangedSubview(detail)
                copy.addArrangedSubview(statusRow)
                copy.setContentHuggingPriority(.defaultLow, for: .horizontal)
                itemStack.addArrangedSubview(copy)

                let actionSpacer = NSView()
                actionSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
                actionSpacer.setContentCompressionResistancePriority(
                    .defaultLow, for: .horizontal)
                itemStack.addArrangedSubview(actionSpacer)

                let actions = NSStackView()
                actions.orientation = .horizontal
                actions.alignment = .centerY
                actions.spacing = 4
                actions.distribution = .fill
                actions.setContentHuggingPriority(.required, for: .horizontal)
                actions.setContentCompressionResistancePriority(.required, for: .horizontal)

                let focusBtn = NSButton()
                focusBtn.title = ""
                focusBtn.image = NSImage(
                    systemSymbolName: "arrow.up.right",
                    accessibilityDescription: "Focus \(member.name)")
                focusBtn.symbolConfiguration = NSImage.SymbolConfiguration(
                    pointSize: 11, weight: .regular)
                focusBtn.imagePosition = .imageOnly
                focusBtn.isBordered = false
                focusBtn.contentTintColor = .secondaryLabelColor
                focusBtn.widthAnchor.constraint(equalToConstant: 18).isActive = true
                focusBtn.heightAnchor.constraint(equalToConstant: 18).isActive = true
                focusBtn.toolTip = "Focus \(member.name)"
                focusBtn.setAccessibilityLabel("Focus \(member.name)")
                focusBtn.target = self
                focusBtn.action = #selector(focusEndpointButton(_:))
                focusBtn.identifier = NSUserInterfaceItemIdentifier(member.endpointID)
                actions.addArrangedSubview(focusBtn)

                let removeBtn = NSButton()
                removeBtn.title = ""
                removeBtn.image = NSImage(
                    systemSymbolName: "xmark",
                    accessibilityDescription: "Remove \(member.name) from Channel")
                removeBtn.symbolConfiguration = NSImage.SymbolConfiguration(
                    pointSize: 11, weight: .regular)
                removeBtn.imagePosition = .imageOnly
                removeBtn.isBordered = false
                removeBtn.contentTintColor = .secondaryLabelColor
                removeBtn.widthAnchor.constraint(equalToConstant: 18).isActive = true
                removeBtn.heightAnchor.constraint(equalToConstant: 18).isActive = true
                removeBtn.toolTip = "Remove \(member.name) from Channel"
                removeBtn.setAccessibilityLabel("Remove \(member.name) from Channel")
                removeBtn.target = self
                removeBtn.action = #selector(removeEndpointFromChannel(_:))
                removeBtn.identifier = NSUserInterfaceItemIdentifier(member.endpointID)
                actions.addArrangedSubview(removeBtn)
                itemStack.addArrangedSubview(actions)

                let gesture = NSClickGestureRecognizer(target: self, action: #selector(jumpToEndpoint(_:)))
                gesture.delegate = self
                itemStack.addGestureRecognizer(gesture)
                itemStack.identifier = NSUserInterfaceItemIdentifier(member.endpointID)
                itemStack.toolTip = "Focus \(member.name)"

                stack.addArrangedSubview(itemStack)
            }
            if !projection.activity.isEmpty {
                stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)
                stack.addArrangedSubview(separator())
                stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)
                stack.addArrangedSubview(sectionTitle("Recent activity"))
                for activity in projection.activity {
                    let activityStack = NSStackView()
                    activityStack.orientation = .vertical
                    activityStack.alignment = .leading
                    activityStack.spacing = 2
                    activityStack.edgeInsets = NSEdgeInsets(
                        top: 3, left: 4, bottom: 3, right: 4)
                    let author = label(activity.author, size: 10, weight: .semibold)
                    author.textColor = .secondaryLabelColor
                    let body = label(activity.text, size: 11, weight: .regular)
                    body.maximumNumberOfLines = 2
                    body.lineBreakMode = .byTruncatingTail
                    activityStack.addArrangedSubview(author)
                    activityStack.addArrangedSubview(body)
                    stack.addArrangedSubview(activityStack)
                }
            }
        } else {
            stack.addArrangedSubview(label(
                "No Channel yet", size: 16, weight: .semibold))
            stack.addArrangedSubview(label(
                "Drag this connector onto another pane to create a shared Channel.",
                size: 12, weight: .regular))
        }

        let contentHeight = min(max(stack.fittingSize.height, 150), 460)
        let scroll = NSScrollView(
            frame: NSRect(x: 0, y: 0, width: 356, height: contentHeight))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.documentView = stack
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
        let controller = NSViewController()
        controller.view = scroll
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = scroll.frame.size
        popover.contentViewController = controller
        popover.show(
            relativeTo: header.channelAnchorView.bounds,
            of: header.channelAnchorView,
            preferredEdge: .maxY)
        channelPopover = popover
    }

    @objc private func jumpToEndpoint(_ sender: NSGestureRecognizer) {
        guard let endpointID = sender.view?.identifier?.rawValue else { return }
        focusEndpoint(endpointID)
    }

    @objc private func focusEndpointButton(_ sender: NSButton) {
        guard let endpointID = sender.identifier?.rawValue else { return }
        focusEndpoint(endpointID)
    }

    private func focusEndpoint(_ endpointID: String) {
        guard
              let (window, pane) = paneForEndpoint(endpointID)
        else { return }
        window.makeFirstResponder(pane)
        window.makeKeyAndOrderFront(nil)
        channelPopover?.close()
    }

    /// Locate the live pane backing a Channel endpoint, in whichever window it
    /// currently sits.
    private func paneForEndpoint(_ endpointID: String) -> (NSWindow, NSView)? {
        for window in NSApp.windows {
            for pane in paneLeafViews(in: window)
            where collaborationEndpoint(for: pane).id == endpointID {
                return (window, pane)
            }
        }
        return nil
    }

    /// A row-wide click gesture would otherwise consume clicks aimed at the
    /// buttons inside the row, so the remove button never fired.
    public func gestureRecognizer(
        _ gestureRecognizer: NSGestureRecognizer,
        shouldAttemptToRecognizeWith event: NSEvent
    ) -> Bool {
        guard let view = gestureRecognizer.view,
              let parent = view.superview else { return true }
        let point = parent.convert(event.locationInWindow, from: nil)
        return !(view.hitTest(point) is NSControl)
    }

    @objc private func removeEndpointFromChannel(_ sender: NSButton) {
        guard let endpointID = sender.identifier?.rawValue, !endpointID.isEmpty
        else { return }
        let request = CollaborationControlRequest(
            op: .leave,
            actor: orchestrationActor(),
            endpointID: endpointID)
        guard let snapshot = try? executeOrchestrationMutation(request) else {
            channelPopover?.close()
            return
        }
        applyCollaborationProjection(snapshot)
        channelPopover?.close()
    }

    @discardableResult
    private func movePaneView(
        _ source: NSView, relativeTo target: NSView, zone: PaneDropZone
    ) -> Bool {
        guard source !== target, let win = source.window, target.window === win else {
            return false
        }
        guard let root = paneLayoutHost(of: win, containing: source) else { return false }
        _ = PaneLayoutController.normalizeRoot(in: root)
        guard PaneLayoutController.rootInvariantHolds(in: root) else {
            PaneLog.log(
                "ERROR move rejected invalid-root tree=\(PaneLog.describe(root))")
            recordPaneLedgerFailure(
                in: win, paneID: paneLedgerPaneID(for: source),
                reason: "pane-move-invalid-root", origin: "pane-drag")
            return false
        }
        let beforePanes = paneLeafViews(in: win)
        let beforeIDs = Set(beforePanes.map(ObjectIdentifier.init))
        PaneLog.log("move begin zone=\(zone) count=\(beforePanes.count) "
            + "source=\(ObjectIdentifier(source)) target=\(ObjectIdentifier(target)) "
            + "tree=\(PaneLog.describe(root))")
        let oldGeometry = beforePanes.map {
            (view: $0, frameInWindow: $0.convert($0.bounds, to: nil))
        }
        let result = PaneLayoutController.move(
            source: source, target: target, zone: zone)
        guard result.changed else {
            PaneLog.log("ERROR move returned unchanged zone=\(zone) "
                + "source=\(ObjectIdentifier(source)) target=\(ObjectIdentifier(target))")
            recordPaneLedgerFailure(
                in: win, paneID: paneLedgerPaneID(for: source), reason: "pane-move-unchanged",
                origin: "pane-drag")
            return false
        }
        if let split = result.insertedSplit {
            win.contentView?.layoutSubtreeIfNeeded()
            let mid = split.isVertical ? split.bounds.width / 2 : split.bounds.height / 2
            split.setPosition(mid, ofDividerAt: 0)
        }
        PaneLayoutController.stabilizeRoot(in: root)
        win.contentView?.layoutSubtreeIfNeeded()
        let afterPanes = paneLeafViews(in: win)
        let afterIDs = Set(afterPanes.map(ObjectIdentifier.init))
        let missing = beforeIDs.subtracting(afterIDs)
        let added = afterIDs.subtracting(beforeIDs)
        let validRoot = PaneLayoutController.rootInvariantHolds(in: root)
        let summary = "move end count=\(afterPanes.count) missing=\(missing) added=\(added) "
            + "validRoot=\(validRoot) tree=\(PaneLog.describe(root))"
        let moveIsValid = beforeIDs == afterIDs && validRoot
        PaneLog.log(moveIsValid ? summary : "ERROR \(summary)")
        if moveIsValid {
            recordPaneLedgerNote(
                in: win, paneID: paneLedgerPaneID(for: source),
                reason: "pane-moved", origin: "pane-drag",
                sourcePaneID: paneLedgerPaneID(for: target), axis: String(describing: zone))
        } else {
            recordPaneLedgerFailure(
                in: win, paneID: paneLedgerPaneID(for: source),
                reason: "pane-move-invalid-result", origin: "pane-drag")
        }
        animatePaneReflow(from: oldGeometry)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak win] in
            guard let self, let win else { return }
            let settled = self.paneLeafViews(in: win)
            let settledIDs = Set(settled.map(ObjectIdentifier.init))
            let settledRoot = self.paneLayoutHost(of: win)
            let validRoot = settledRoot.map {
                PaneLayoutController.rootInvariantHolds(in: $0)
            } ?? false
            let settledSummary = "move settled count=\(settled.count) "
                + "missing=\(beforeIDs.subtracting(settledIDs)) "
                + "added=\(settledIDs.subtracting(beforeIDs)) "
                + "validRoot=\(validRoot) "
                + "tree=\(settledRoot.map(PaneLog.describe) ?? "nil")"
            let settledIsValid = beforeIDs == settledIDs && validRoot
            PaneLog.log(settledIsValid ? settledSummary : "ERROR \(settledSummary)")
            if settledIsValid {
                self.recordPaneLedgerNote(
                    in: win, reason: "pane-move-settled", origin: "pane-drag")
            } else {
                self.recordPaneLedgerFailure(
                    in: win, paneID: self.paneLedgerPaneID(for: source),
                    reason: "pane-move-invalid-settled", origin: "pane-drag")
            }
        }
        win.makeFirstResponder(source)
        refreshPets()
        updateTitle(for: win)
        refreshShortcutHints()
        return moveIsValid
    }

    private func animatePaneReflow(
        from oldGeometry: [(view: NSView, frameInWindow: NSRect)]
    ) {
        for (view, oldFrameInWindow) in oldGeometry {
            guard view.window != nil, let parent = view.superview else { continue }
            view.wantsLayer = true
            guard let layer = view.layer else { continue }
            let oldFrame = parent.convert(oldFrameInWindow, from: nil)
            let newFrame = view.frame
            guard oldFrame != newFrame else { continue }

            let position = CABasicAnimation(keyPath: "position")
            position.fromValue = NSValue(point: NSPoint(x: oldFrame.midX, y: oldFrame.midY))
            position.toValue = NSValue(point: layer.position)

            let oldBounds = NSRect(origin: view.bounds.origin, size: oldFrame.size)
            let bounds = CABasicAnimation(keyPath: "bounds")
            bounds.fromValue = NSValue(rect: oldBounds)
            bounds.toValue = NSValue(rect: layer.bounds)

            let group = CAAnimationGroup()
            group.animations = [position, bounds]
            group.duration = 0.24
            group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(group, forKey: "pane-reflow")
        }
    }

    @discardableResult
    private func replaceNode(_ old: NSView, with new: NSView, in parent: NSView) -> Bool {
        PaneLayoutController.replace(old, with: new, in: parent)
    }

    @objc func splitRight(_ sender: Any?) {
        if let win = NSApp.keyWindow, let leaf = focusedPaneLeaf(in: win) {
            showSplitChooser(sourceView: leaf, vertical: true)
        }
    }

    @objc func splitLeft(_ sender: Any?) {
        split(vertical: true, newFirst: true)
    }

    @objc func splitDown(_ sender: Any?) {
        if let win = NSApp.keyWindow, let leaf = focusedPaneLeaf(in: win) {
            showSplitChooser(sourceView: leaf, vertical: false)
        }
    }

    @objc func splitUp(_ sender: Any?) {
        split(vertical: false, newFirst: true)
    }

    private func split(vertical: Bool, newFirst: Bool = false) {
        guard let session = focusedSession() else { return }
        split(session: session, vertical: vertical, newFirst: newFirst)
    }

    @discardableResult
    private func split(
        session: TerminalSession,
        vertical: Bool,
        newFirst: Bool
    ) -> TerminalSession? {
        restorePaneZoom(containing: session, refocus: false)
        guard let win = session.view.window else { return nil }
        let newSession = createSession(
            scale: win.backingScaleFactor,
            usesSharedWindowSurface: terminalChromes[ObjectIdentifier(win)] != nil)
        // Splits land in the source pane's live folder, same as new tabs.
        newSession.workingDirectory = session.currentDirectory()

        let old = session.view
        let container = old.superview
        let frame = old.frame

        let splitView = PaneSplitView(frame: frame)
        splitView.isVertical = vertical
        splitView.dividerStyle = .thin
        splitView.autoresizingMask = [.width, .height]

        if win.contentView === old {
            win.contentView = splitView
        } else if let parent = container as? NSSplitView {
            let idx = parent.arrangedSubviews.firstIndex(of: old) ?? 0
            old.removeFromSuperview()
            splitView.autoresizingMask = []
            parent.insertArrangedSubview(splitView, at: idx)
        } else if let parent = container {
            splitView.frame = old.frame
            parent.replaceSubview(old, with: splitView)
        } else {
            recordPaneLedgerFailure(
                in: win, paneID: paneLedgerTerminalID(newSession), reason: "split-insert-failed",
                origin: "split-command")
            newSession.shutdown()
            sessions.removeAll { $0 === newSession }
            return nil
        }
        old.autoresizingMask = []
        newSession.view.autoresizingMask = []
        if newFirst {
            splitView.addArrangedSubview(newSession.view)
            splitView.addArrangedSubview(old)
        } else {
            splitView.addArrangedSubview(old)
            splitView.addArrangedSubview(newSession.view)
        }
        applyTabTint(to: win)
        recordPaneLedgerTerminalAdded(
            newSession, in: win,
            reason: vertical
                ? (newFirst ? "split-left" : "split-right")
                : (newFirst ? "split-up" : "split-down"),
            origin: "split-command", sourceView: old, vertical: vertical)

        DispatchQueue.main.async {
            let mid = vertical ? splitView.bounds.width / 2 : splitView.bounds.height / 2
            splitView.setPosition(mid, ofDividerAt: 0)
            win.makeFirstResponder(newSession.view)
            self.refreshPets()
            self.updateTitle(for: win)
            self.refreshShortcutHints()
        }
        newSession.launch()
        return newSession
    }

    @objc func closePane(_ sender: Any?) {
        if let session = focusedSession() {
            if let win = session.view.window {
                recordPaneLedgerNote(
                    in: win, paneID: paneLedgerTerminalID(session), reason: "close-requested",
                    origin: "pane-command")
            }
            session.terminate() // EOF path handles pane/tab teardown
        } else if let win = NSApp.keyWindow,
                  let pane = focusedPaneLeaf(in: win) as? UtilityPaneView,
                  let record = utilityRecord(forPane: pane) {
            closeUtilityPanel(record, in: win)
        } else {
            NSApp.keyWindow?.performClose(sender)
        }
    }

    @objc func closeWindow(_ sender: Any?) {
        if NSApp.keyWindow === quickTerminal.window {
            quickTerminal.hide()
            return
        }
        NSApp.keyWindow?.performClose(sender)
    }

    @objc func toggleQuickTerminal(_ sender: Any?) {
        quickTerminal.toggle()
    }

    // MARK: - code view

    /// Independent utility leaves mixed into each tab's pane tree, in
    /// creation order. Files stays one-per-window; Chat, Channel, and Browser
    /// may have multiple instances, so records are a list rather than keyed
    /// by kind.
    private var utilityPanels: [ObjectIdentifier: [UtilityPanelRecord]] = [:]
    /// Monotonic counters behind per-instance "browser-N" / "chat-N" ledger IDs.
    private var nextBrowserLedgerID = 1
    private var nextChatLedgerID = 1
    private var nextSurfaceLedgerID = 1
    /// Agent surfaces opened as standalone windows: the controller must stay
    /// alive (it is the WKWebView's script-message handler) until close.
    private var surfaceWindowControllers: [ObjectIdentifier: SurfacePaneController] = [:]
    /// surface id → its standalone window, for agent-driven surface-close.
    private var surfaceWindows: [String: NSWindow] = [:]

    private func utilityRecords(in win: NSWindow) -> [UtilityPanelRecord] {
        utilityPanels[ObjectIdentifier(win)] ?? []
    }

    /// Quick Terminal keeps every internal tab attached to one panel window.
    /// Scope records by their actual page ancestry whenever a lifecycle
    /// operation belongs to one of those internal tabs.
    private func utilityRecords(
        in win: NSWindow, rootedAt root: NSView?
    ) -> [UtilityPanelRecord] {
        guard let root else { return utilityRecords(in: win) }
        return utilityRecords(in: win).filter {
            $0.pane === root || $0.pane.isDescendant(of: root)
        }
    }

    /// The most recently created panel of `kind` in `win`. For Files that is
    /// the only one; for Chat/Browser it is the last instance opened, which
    /// plain "open" focuses.
    private func utilityRecord(
        _ kind: UtilityPanelKind, in win: NSWindow, rootedAt root: NSView? = nil
    ) -> UtilityPanelRecord? {
        utilityRecords(in: win, rootedAt: root).last { $0.kind == kind }
    }

    /// Resolve a pane leaf back to its record by identity — required once two
    /// panes of the same kind can coexist in one window.
    private func utilityRecord(forPane view: NSView) -> UtilityPanelRecord? {
        for records in utilityPanels.values {
            if let record = records.first(where: { $0.pane === view }) { return record }
        }
        return nil
    }

    private func browserRecord(withID browserID: String) -> UtilityPanelRecord? {
        for records in utilityPanels.values {
            if let record = records.first(where: { $0.browser?.browserID == browserID }) {
                return record
            }
        }
        return nil
    }

    private func chatRecord(withID chatID: String) -> UtilityPanelRecord? {
        for records in utilityPanels.values {
            if let record = records.first(where: {
                $0.kind == .chat && $0.ledgerID == chatID
            }) {
                return record
            }
        }
        return nil
    }

    /// Scope-bound Chat MCP processes know their conversation identity even
    /// when the model has never had to discover a Chat id. Resolve that
    /// identity directly so plan updates stay a one-tool operation.
    private func chatRecord(withAssistantScopeID scopeID: String) -> UtilityPanelRecord? {
        for records in utilityPanels.values {
            if let record = records.first(where: {
                $0.kind == .chat && $0.assistant?.ownsAssistantScopeID(scopeID) == true
            }) {
                return record
            }
        }
        return nil
    }

    private func removeUtilityRecord(_ record: UtilityPanelRecord, windowKey id: ObjectIdentifier) {
        utilityPanels[id]?.removeAll { $0 === record }
        if utilityPanels[id]?.isEmpty == true { utilityPanels.removeValue(forKey: id) }
    }

    @objc func toggleCodeView(_ sender: Any?) {
        guard let win = NSApp.keyWindow else { return }
        _ = toggleCodeView(in: win)
    }

    @discardableResult
    func toggleCodeView(in win: NSWindow) -> Bool {
        guard win.tabbingIdentifier == "infinitty",
              win !== quickTerminal.window else { return false }
        let id = ObjectIdentifier(win)
        if let record = utilityRecord(.files, in: win) {
            guard closeUtilityPanel(record, in: win) else { return false }
            sidebarToggleAccessories[id]?.toggleView.setSidebarVisible(false)
            refocusTerminal(in: win)
            return true
        }
        return openUtilityPanel(.files, in: win) != nil
    }

    /// Context-menu form: show/focus Files without toggling an existing pane closed.
    @objc func openFilesPane(_ sender: Any?) {
        guard let win = standardKeyWindow() else { return }
        _ = openUtilityPanel(.files, in: win)
    }

    /// Open a new Chat pane (always a fresh leaf, like New Browser). Each pane
    /// owns its own assistant/threads.
    @objc func newChatPane(_ sender: Any?) {
        guard let win = standardKeyWindow(),
              let record = openUtilityPanel(
                  .chat, in: win, forceNewInstance: true)
        else { return }
        record.controller?.focusChatInput()
    }

    /// Open or focus the most recent Chat pane in the key window.
    @objc func openChatPane(_ sender: Any?) {
        guard let win = standardKeyWindow(),
              let record = openUtilityPanel(.chat, in: win) else { return }
        record.controller?.focusChatInput()
    }

    /// Open (or focus the most recent) Browser pane in the key window.
    @objc func openBrowserPane(_ sender: Any?) {
        guard let win = standardKeyWindow() else { return }
        _ = openUtilityPanel(.browser, in: win)
    }

    /// Always create an additional Browser pane, even when one already exists.
    @objc func newBrowserPane(_ sender: Any?) {
        guard let win = standardKeyWindow() else { return }
        _ = openUtilityPanel(.browser, in: win, forceNewInstance: true)
    }

    private func standardKeyWindow() -> NSWindow? {
        guard let win = NSApp.keyWindow,
              win.tabbingIdentifier == "infinitty",
              win !== quickTerminal.window else { return nil }
        return win
    }

    /// The view that hosts a window's terminal panes/splits. For standard
    /// windows that's the chrome body (below the custom tab strip); the
    /// quick terminal uses its own tab page; fall back to contentView.
    private func terminalRoot(
        of win: NSWindow, containing view: NSView? = nil
    ) -> NSView? {
        if let chrome = terminalChromes[ObjectIdentifier(win)] { return chrome.body }
        if win === quickTerminal.window {
            if let view, let root = quickTerminal.rootView(containing: view) {
                return root
            }
            return quickTerminal.activeRootView
        }
        return win.contentView
    }

    /// A real pane host has stable plain-container ownership. The content-view
    /// fallback above exists for lightweight tests and legacy sidebar callers;
    /// it must not be interpreted as TerminalChromeView.body when the content
    /// view itself is an NSSplitView.
    private func paneLayoutHost(
        of win: NSWindow, containing view: NSView? = nil
    ) -> NSView? {
        if let chrome = terminalChromes[ObjectIdentifier(win)] { return chrome.body }
        if win === quickTerminal.window {
            if let view, let root = quickTerminal.paneLayoutHost(containing: view) {
                return root
            }
            if let activeRoot = quickTerminal.activeRootView {
                return quickTerminal.paneLayoutHost(containing: activeRoot) ?? activeRoot
            }
            return nil
        }
        return nil
    }

    /// Refresh the custom tab strip in every window of `win`'s tab group so
    /// each shows the shared title list with its own tab highlighted. The
    /// native tab bar stays hidden; reference chrome keeps our strip visible
    /// even for a single tab.
    private func refreshTabStrips(in win: NSWindow) {
        // The quick terminal renders its own QuickTerminalTabStripView in a
        // borderless panel. Querying AppKit titlebar accessories on that panel
        // raises an NSInternalInconsistencyException.
        guard win !== quickTerminal.window else { return }
        let tabs = tabWindows(for: win)
        let titles = tabs.map { self.tabTitle(for: $0) }
        let presentation = tabPresentation(for: tabs)
        let selectedWindow = selectedTabWindow(for: win)
        let selectedIndex = tabs.firstIndex(where: { $0 === selectedWindow }) ?? 0
        let groupID = tabGroupID(for: win)
        let previousIndex = groupID.flatMap { lastSelectedTabIndex[$0] }
        if let groupID { lastSelectedTabIndex[groupID] = selectedIndex }
        for (index, tabWin) in tabs.enumerated() {
            tabWin.hideNativeTabBar()
            guard let chrome = terminalChromes[ObjectIdentifier(tabWin)] else { continue }
            chrome.sideTabs = config.sideTabs
            chrome.showsStrip = true
            chrome.strip.update(
                titles: titles, selectedIndex: index,
                pins: presentation.pins, icons: presentation.icons,
                tints: presentation.tints,
                animateFromIndex: tabWin === selectedWindow ? previousIndex : nil)
            applyTabTint(to: tabWin)
        }
    }

    private func tabPresentation(
        for tabs: [NSWindow]
    ) -> (pins: [Int: TerminalTabStripView.Pin], icons: [Int: NSImage],
          tints: [Int: NSColor]) {
        var pins: [Int: TerminalTabStripView.Pin] = [:]
        var icons: [Int: NSImage] = [:]
        var tints: [Int: NSColor] = [:]
        for (index, window) in tabs.enumerated() {
            let id = ObjectIdentifier(window)
            if var pin = tabPins[id] {
                pin.color = tabTints[id] ?? CodePalette.paneFocusAccent
                pins[index] = pin
            }
            if let tint = tabTints[id] { tints[index] = tint }
            let inWindow = activeSessions(in: window)
            let focused = inWindow.first { window.firstResponder === $0.view } ?? inWindow.first
            if let focused,
               let process = focused.processTracker?.current,
               let icon = tabIcon(for: process, shellPID: focused.pty.pid) {
                icons[index] = icon
            }
        }
        return (pins, icons, tints)
    }

    private func tabIcon(
        for process: ForegroundProcessInfo, shellPID: pid_t
    ) -> NSImage? {
        if let asset = tabIconAssetName(forProcessName:
            "\(process.displayName) \(process.rawName)"),
           let image = bundledTabIcon(named: asset) {
            return image
        }
        // An idle shell keeps the terminal glyph; foreground CLI/GUI apps use
        // their executable or bundle icon.
        return process.pid == shellPID ? nil : process.icon()
    }

    private func bundledTabIcon(named asset: String) -> NSImage? {
        guard let url = Bundle.infinittyResourceURL(
            forResource: asset, withExtension: "svg", subdirectory: "Logos"),
            let data = try? Data(contentsOf: url),
            let image = NSImage(data: data), image.isValid
        else { return nil }
        image.size = NSSize(width: 24, height: 24)
        // The logo SVGs draw with currentColor (usually black). Template mode
        // lets the tab strip tint them via contentTintColor — without it the
        // glyph renders as a solid black blob on the dark strip.
        image.isTemplate = true
        return image
    }

    /// Provider logo asset for a foreground process, keyed by the agent CLIs
    /// we recognize. Assets are the models.dev brand SVGs in Resources/Logos.
    static let agentLogoAssets: [(match: String, asset: String)] = [
        ("claude", "anthropic"),
        ("codex", "openai"),
        ("gemini", "google"),
        ("qwen", "qwen"),
        ("grok", "xai"),
        ("copilot", "github-copilot"),
        ("ollama", "ollama"),
        ("opencode", "opencode"),
        ("cursor", "cursor"),
        ("droid", "factory"),
        ("kimi", "moonshotai"),
        ("mistral", "mistral"),
        ("deepseek", "deepseek"),
        ("amp", "amp"),
    ]

    private func tabIconAssetName(forProcessName name: String) -> String? {
        let value = name.lowercased()
        // Short names (amp, grok…) must match a whole word so they don't fire
        // inside unrelated process names; longer ones may match as substrings
        // ("claude-code", "cursor-agent").
        let tokens = Set(
            value.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        return AppDelegate.agentLogoAssets.first {
            tokens.contains($0.match) || ($0.match.count >= 5 && value.contains($0.match))
        }?.asset
    }

    func tabIconAssetNameForTesting(_ processName: String) -> String? {
        tabIconAssetName(forProcessName: processName)
    }

    func bundledTabIconForTesting(_ asset: String) -> NSImage? {
        bundledTabIcon(named: asset)
    }

    private func applyTabTint(to win: NSWindow) {
        // No explicit tab tint means no assigned color: the pane border falls
        // back to a lit edge of its own background.
        let color = tabTints[ObjectIdentifier(win)]
        for pane in paneLeafViews(in: win) {
            (pane as? TerminalView)?.setPaneAccent(color)
            (pane as? UtilityPaneView)?.setPaneAccent(color)
        }
    }

    func setTabTintForTesting(_ color: NSColor, in window: NSWindow) {
        tabTints[ObjectIdentifier(window)] = color
        applyTabTint(to: window)
    }

    func insertPaneViewForTesting(
        _ newView: NSView, relativeTo oldView: NSView, vertical: Bool
    ) -> Bool {
        insertPaneView(newView, relativeTo: oldView, vertical: vertical)
    }

    func installPaneHostForTesting(_ chrome: TerminalChromeView, in window: NSWindow) {
        terminalChromes[ObjectIdentifier(window)] = chrome
        window.contentView = chrome
    }

    func openUtilityPaneForTesting(
        _ kind: UtilityPanelKind,
        in window: NSWindow,
        relativeTo source: NSView,
        vertical: Bool = true,
        forceNewInstance: Bool = false
    ) -> UtilityPaneView? {
        openUtilityPanel(
            kind, in: window, relativeTo: source,
            vertical: vertical, forceNewInstance: forceNewInstance)?.pane
    }

    @discardableResult
    func closeUtilityPaneForTesting(
        _ pane: UtilityPaneView,
        in window: NSWindow
    ) -> Bool {
        guard let record = utilityRecord(forPane: pane) else { return false }
        return closeUtilityPanel(record, in: window)
    }

    func utilityPaneCountForTesting(in window: NSWindow) -> Int {
        utilityRecords(in: window).count
    }

    @MainActor
    func setVoiceWorkerPaneVisibleForTesting(
        _ pane: UtilityPaneView,
        visible: Bool,
        restoring responder: NSResponder? = nil
    ) {
        guard let record = utilityRecord(forPane: pane) else { return }
        setVoiceWorkerChatVisible(
            record, visible: visible, restoring: responder)
    }

    var collaborationInstanceIDForTesting: String {
        collaborationInstanceID
    }

    func executeCollaborationForTesting(
        _ encoded: String
    ) -> CollaborationSnapshot? {
        collaborationQueue.sync {
            collaborationCoordinator.execute(encoded).snapshot
        }
    }

    func decideChannelProposalForTesting(
        proposalID: String,
        digest: String,
        approved: Bool
    ) {
        decideChannelProposal(
            proposalID: proposalID,
            digest: digest,
            approved: approved)
    }

    func collaborationSnapshotForTesting() -> CollaborationSnapshot {
        authoritativeCollaborationSnapshot()
    }

    func utilityPaneCountForTesting(in window: NSWindow, rootedAt root: NSView) -> Int {
        utilityRecords(in: window, rootedAt: root).count
    }

    func ensureQuickTerminalForTesting() -> (NSWindow, TerminalSession)? {
        guard let (window, session) = quickTerminal.ensureWindow(),
              let session else { return nil }
        return (window, session)
    }

    func newQuickTerminalTabForTesting() -> TerminalSession? {
        quickTerminal.newTab()
    }

    func selectQuickTerminalTabForTesting(containing session: TerminalSession) -> Bool {
        quickTerminal.selectTab(containing: session)
    }

    func quickTerminalRootForTesting(containing session: TerminalSession) -> NSView? {
        quickTerminal.rootView(inTabContaining: session)
    }

    func quickTerminalLayoutHostForTesting(containing view: NSView) -> NSView? {
        quickTerminal.paneLayoutHost(containing: view)
    }

    @discardableResult
    func closeQuickTerminalTabForTesting(containing view: NSView) -> Bool {
        guard let root = quickTerminal.rootView(containing: view) else { return false }
        return quickTerminal.requestCloseTab(rootView: root)
    }

    var quickTerminalActiveRootForTesting: NSView? {
        quickTerminal.activeRootView
    }

    var quickTerminalTabCountForTesting: Int {
        quickTerminal.tabCount
    }

    func quickTerminalTitleForTesting(
        containing session: TerminalSession
    ) -> String? {
        quickTerminal.displayTitle(containing: session)
    }

    @discardableResult
    func splitTerminalForTesting(
        relativeTo source: NSView, vertical: Bool
    ) -> TerminalSession? {
        splitTerminal(relativeTo: source, vertical: vertical)
    }

    func sourceSessionForSplitForTesting(relativeTo source: NSView) -> TerminalSession? {
        guard let window = source.window else { return nil }
        return sourceSession(relativeTo: source, in: window)
    }

    func petAssistantForTesting(_ session: TerminalSession) -> PetAssistant {
        petAssistant(for: session)
    }

    func installPetAssistantForTesting(
        _ assistant: PetAssistant, for session: TerminalSession
    ) {
        if let previous = petAssistants.updateValue(assistant, forKey: session.id),
           previous !== assistant {
            previous.invalidate()
        }
        bindAssistant(assistant, to: session)
    }

    func utilityPaneAssistantForTesting(_ pane: UtilityPaneView) -> PetAssistant? {
        utilityRecord(forPane: pane)?.assistant
    }

    func installUtilityPaneAssistantForTesting(
        _ assistant: PetAssistant,
        in pane: UtilityPaneView
    ) {
        guard let record = utilityRecord(forPane: pane) else { return }
        if let previous = record.assistant,
           previous !== assistant,
           !petAssistants.values.contains(where: { $0 === previous }) {
            previous.invalidate()
        }
        record.assistant = assistant
        configureCollaboration(for: record, assistant: assistant)
        record.controller?.attachAssistant(assistant)
    }

    func linkCollaborationPanesForTesting(
        source: NSView,
        target: NSView,
        completion: @escaping (Result<CollaborationSnapshot, Error>) -> Void
    ) {
        linkCollaborationPanes(
            source: source, target: target, completion: completion)
    }

    /// Which kind-specific side-effect a connection resolves to, in either
    /// drag direction. Nil when the pair carries no extra meaning.
    func connectionRoutingForTesting(
        source: NSView, target: NSView
    ) -> String? {
        if filesConnection(source, target) != nil { return "files-sync" }
        if browserConnection(source, target) != nil { return "browser-tool" }
        return nil
    }

    func applyConnectionSideEffectsForTesting(
        source: NSView, target: NSView
    ) {
        applyConnectionSideEffects(source: source, target: target)
    }

    func collaborationContextForTesting(
        pane: UtilityPaneView
    ) -> CollaborationChatContext? {
        let endpointID = collaborationEndpoint(for: pane).id
        return CollaborationChatContext(
            snapshot: authoritativeCollaborationSnapshot(),
            endpointID: endpointID)
    }

    func handleAppRequestForTesting(_ request: String) -> String {
        handleAppRequest(request)
    }

    func utilityPaneControllerForTesting(_ pane: UtilityPaneView) -> CodeViewController? {
        utilityRecord(forPane: pane)?.controller
    }

    func offerProjectFolderSwitchForTesting(
        from files: UtilityPaneView, path: String
    ) {
        offerProjectFolderSwitch(from: files, path: path)
    }

    func sessionDidExitForTesting(_ session: TerminalSession) {
        sessionDidExit(session)
    }

    private func tabTitle(for win: NSWindow) -> String {
        if let override = titleOverrides[ObjectIdentifier(win)], !override.isEmpty {
            return override
        }
        let inWindow = activeSessions(in: win)
        if let registeredName = inWindow.compactMap({
            $0.channelRegistration?.displayName
        }).first {
            return registeredName
        }
        if let agentName = inWindow.compactMap(\.agentSessionName).first {
            return agentName
        }
        return inWindow.first?.title ?? "infinitty"
    }

    /// Wire a chrome's strip callbacks to native tab-group operations.
    private func wireStrip(_ chrome: TerminalChromeView, for win: NSWindow) {
        chrome.strip.onSelect = { [weak self, weak win] index in
            guard let self, let win else { return }
            let tabs = self.tabWindows(for: win)
            guard tabs.indices.contains(index) else { return }
            let target = tabs[index]
            self.selectTabWindow(target, from: win)
            target.makeKeyAndOrderFront(nil)
            self.updateRendererVisibility(in: win)
            self.refocusTerminal(in: target)
        }
        chrome.strip.onRename = { [weak self, weak win] index in
            guard let self, let win else { return }
            let tabs = self.tabWindows(for: win)
            guard tabs.indices.contains(index) else { return }
            let target = tabs[index]
            self.selectTabWindow(target, from: win)
            target.makeKeyAndOrderFront(nil)
            self.beginStripRename(for: target)
        }
        chrome.strip.onClose = { [weak self, weak win] index in
            guard let self, let win else { return }
            let tabs = self.tabWindows(for: win)
            guard tabs.indices.contains(index) else { return }
            tabs[index].performClose(nil)
        }
        chrome.strip.onNewTab = { [weak self] in self?.newTab(nil) }
        chrome.strip.onRenameCommit = { [weak self, weak win] name in
            guard let self, let win else { return }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            self.titleOverrides[ObjectIdentifier(win)] = trimmed.isEmpty ? nil : trimmed
            self.updateTitle(for: win)
            self.refreshTabStrips(in: win)
            self.refocusTerminal(in: win)
        }
        chrome.strip.onRenameCancel = { [weak self, weak win] in
            guard let self, let win else { return }
            self.refocusTerminal(in: win)
        }
        chrome.strip.onReorder = { [weak self, weak win] from, to in
            guard let self, let win, self.canUseNativeWindowTabs else { return }
            let tabs = self.tabWindows(for: win)
            guard tabs.indices.contains(from), tabs.indices.contains(to),
                  from != to else { return }
            let moving = tabs[from]
            let anchor = tabs[to]
            // Reposition within the native group: re-add the moving window
            // before/after the anchor depending on drag direction.
            moving.tabGroup?.removeWindow(moving)
            anchor.addTabbedWindow(moving, ordered: from < to ? .above : .below)
            self.selectTabWindow(moving, from: win)
            self.refreshTabStrips(in: win)
        }
        chrome.strip.onTearOut = { [weak self, weak win] index in
            guard let self, let win, self.canUseNativeWindowTabs else { return }
            let tabs = self.tabWindows(for: win)
            guard tabs.count > 1, tabs.indices.contains(index) else { return }
            let torn = tabs[index]
            torn.tabGroup?.removeWindow(torn)
            torn.makeKeyAndOrderFront(nil)
            var frame = torn.frame
            frame.origin.x += 40
            frame.origin.y -= 40
            torn.setFrame(frame, display: true)
            self.refreshTabStrips(in: win)
            self.refreshTabStrips(in: torn)
            self.refocusTerminal(in: torn)
        }
        chrome.strip.onContextMenu = { [weak self, weak win] index, button in
            guard let self, let win else { return }
            let tabs = self.tabWindows(for: win)
            guard tabs.indices.contains(index) else { return }
            self.showTabPinMenu(for: tabs[index], anchor: button)
        }
    }

    /// Context menu for a tab: pin/unpin and pick a pin color.
    private func showTabPinMenu(for tabWin: NSWindow, anchor: NSView) {
        let menu = makeTabPinMenu(for: tabWin)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height), in: anchor)
    }

    private func makeTabPinMenu(for tabWin: NSWindow) -> NSMenu {
        let id = ObjectIdentifier(tabWin)
        let menu = NSMenu()
        if tabPins[id] == nil {
            let pin = menu.addItem(withTitle: "Pin Tab", action: #selector(pinTabAction(_:)), keyEquivalent: "")
            pin.target = self
            pin.representedObject = tabWin
        } else {
            let unpin = menu.addItem(withTitle: "Unpin Tab", action: #selector(unpinTabAction(_:)), keyEquivalent: "")
            unpin.target = self
            unpin.representedObject = tabWin
        }
        menu.addItem(.separator())
        let colors: [(String, NSColor?)] = [
            ("Default Blue", nil),
            ("Indigo", CodePalette.selectionAccent),
            ("Red", .systemRed), ("Orange", .systemOrange),
            ("Green", .systemGreen), ("Blue", .systemBlue),
            ("Purple", .systemPurple), ("Gray", .systemGray),
        ]
        for (name, color) in colors {
            let item = menu.addItem(
                withTitle: name, action: #selector(setPinColorAction(_:)), keyEquivalent: "")
            item.target = self
            let swatch = NSImage(size: NSSize(width: 12, height: 12))
            swatch.lockFocus()
            (color ?? CodePalette.paneFocusAccent).setFill()
            NSBezierPath(
                roundedRect: NSRect(x: 0, y: 0, width: 12, height: 12),
                xRadius: 3, yRadius: 3).fill()
            swatch.unlockFocus()
            item.image = swatch
            item.state = color == nil
                ? (tabTints[id] == nil ? .on : .off)
                : (color?.isEqual(tabTints[id]) == true ? .on : .off)
            item.representedObject = TabPinColorChoice(window: tabWin, color: color)
        }
        menu.applyInterfaceFontRecursively(config.interfaceFontFace)
        return menu
    }

    func tabPinMenuForTesting(for window: NSWindow) -> NSMenu {
        makeTabPinMenu(for: window)
    }

    private final class TabPinColorChoice: NSObject {
        let window: NSWindow
        let color: NSColor?
        init(window: NSWindow, color: NSColor?) { self.window = window; self.color = color }
    }

    @objc private func pinTabAction(_ sender: NSMenuItem) {
        guard let win = sender.representedObject as? NSWindow else { return }
        let color = tabTints[ObjectIdentifier(win)] ?? CodePalette.paneFocusAccent
        tabPins[ObjectIdentifier(win)] = TerminalTabStripView.Pin(
            icon: "pin.fill", color: color)
        refreshTabStrips(in: win)
    }

    @objc private func unpinTabAction(_ sender: NSMenuItem) {
        guard let win = sender.representedObject as? NSWindow else { return }
        tabPins.removeValue(forKey: ObjectIdentifier(win))
        refreshTabStrips(in: win)
    }

    @objc private func setPinColorAction(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? TabPinColorChoice else { return }
        let id = ObjectIdentifier(choice.window)
        if let color = choice.color {
            tabTints[id] = color
        } else {
            tabTints.removeValue(forKey: id)
        }
        if var pin = tabPins[id] {
            pin.color = choice.color ?? CodePalette.paneFocusAccent
            tabPins[id] = pin
        }
        refreshTabStrips(in: choice.window)
    }

    /// Begin an inline rename in the window's own custom strip.
    private func beginStripRename(for win: NSWindow) {
        let tabs = tabWindows(for: win)
        guard let chrome = terminalChromes[ObjectIdentifier(win)],
              let index = tabs.firstIndex(where: { $0 === win }) else { return }
        chrome.showsStrip = true
        let presentation = tabPresentation(for: tabs)
        chrome.strip.update(
            titles: tabs.map { self.tabTitle(for: $0) }, selectedIndex: index,
            pins: presentation.pins, icons: presentation.icons,
            tints: presentation.tints)
        _ = chrome.strip.beginRename(at: index, currentName: tabTitle(for: win))
    }

    /// Compatibility entry point: the former sidebar is now the Files pane,
    /// whose own compact switch still contains Files and Changes.
    @discardableResult
    private func openCodeView(in win: NSWindow) -> CodeViewController? {
        openUtilityPanel(.files, in: win)?.controller ?? nil
    }

    @discardableResult
    private func openUtilityPanel(
        _ kind: UtilityPanelKind,
        in win: NSWindow,
        relativeTo requestedSource: NSView? = nil,
        vertical: Bool = true,
        forceNewInstance: Bool = false,
        chatConfiguration: AppConfig? = nil,
        chatWorkspaceDirectory: String? = nil,
        chatTitle: String? = nil,
        chatRole: String? = nil,
        chatBackendRunner: PetAssistant.BackendRunner? = nil,
        chatConversationReleaser:
            ((String) -> Void)? = nil
    ) -> UtilityPanelRecord? {
        let id = ObjectIdentifier(win)
        // Files stays one-per-window. Chat and Browser support extra instances
        // when forceNewInstance is set; a plain "open" focuses the newest
        // existing pane of that kind.
        let allowsMultiple = kind == .browser || kind == .chat
        let wantsNewInstance = forceNewInstance && allowsMultiple
        let requestedRoot = requestedSource.flatMap {
            terminalRoot(of: win, containing: $0)
        } ?? (win === quickTerminal.window ? quickTerminal.activeRootView : nil)
        if !wantsNewInstance,
           let existing = utilityRecord(kind, in: win, rootedAt: requestedRoot) {
            restorePaneZoom(revealing: existing.pane)
            win.makeFirstResponder(existing.pane)
            // Focusing Chat again: never leave the pet popover stacked on it.
            if kind == .chat {
                existing.assistant?.dismissPopover()
            }
            recordPaneLedgerNote(
                in: win, paneID: existing.ledgerID, reason: "pane-focused", origin: "utility-open")
            return existing
        }
        guard let anchorView = requestedSource
                ?? focusedPaneLeaf(in: win)
                ?? activeSessions(in: win).first?.view
                ?? paneLeafViews(in: win, rootedAt: requestedRoot).first
                ?? terminalRoot(of: win),
              anchorView.window === win else { return nil }

        let bg = Theme.dark.applying(config).background
        let background = NSColor(
            srgbRed: CGFloat(bg.x), green: CGFloat(bg.y), blue: CGFloat(bg.z),
            alpha: CGFloat(bg.w))
        let codeController: CodeViewController?
        let browserController: BrowserPaneController?
        let contentView: NSView
        switch kind {
        case .files, .chat:
            let controller = CodeViewController(config: config, panelKind: kind)
            codeController = controller
            browserController = nil
            contentView = controller.view
        case .browser:
            let controller = BrowserPaneController(config: config)
            codeController = nil
            browserController = controller
            contentView = controller.view
        case .surface:
            return nil // surfaces are agent-created via openSurfacePanel
        }
        let pane = UtilityPaneView(
            kind: kind,
            contentView: contentView,
            background: background,
            blurred: config.backgroundBlur,
            interfaceFontName: config.interfaceFontFace)
        let ledgerID: String
        switch kind {
        case .browser:
            ledgerID = "browser-\(nextBrowserLedgerID)"
            nextBrowserLedgerID += 1
        case .chat:
            ledgerID = "chat-\(nextChatLedgerID)"
            nextChatLedgerID += 1
            pane.paneHeader.title = "Chat \(ledgerID.dropFirst("chat-".count))"
        case .files, .surface:
            ledgerID = kind.rawValue
        }
        let record: UtilityPanelRecord
        if let controller = codeController {
            record = UtilityPanelRecord(controller: controller, pane: pane, ledgerID: ledgerID)
        } else if let controller = browserController {
            record = UtilityPanelRecord(browser: controller, pane: pane, ledgerID: ledgerID)
        } else {
            return nil
        }
        record.ownerWindow = win
        if kind == .chat {
            let chatConfig = chatConfiguration ?? config
            record.configuredProvider = chatConfig.aiProvider
            switch chatConfig.aiProvider.lowercased() {
            case "claude": record.configuredModel = chatConfig.claudeModel
            case "codex": record.configuredModel = chatConfig.codexModel
            case "opencode": record.configuredModel = chatConfig.opencodeModel
            case "hermes": record.configuredModel = chatConfig.hermesModel
            case "amp": record.configuredModel = chatConfig.ampModel
            default: record.configuredModel = nil
            }
        }
        utilityPanels[id, default: []].append(record)
        if let controller = codeController {
            controller.onPageChanged = { [weak self, weak win, weak record] page in
                guard let self, let win, let record,
                      self.utilityRecords(in: win).contains(where: { $0 === record })
                else { return }
                self.recordPaneLedgerNote(
                    in: win, paneID: record.ledgerID, reason: "page-\(page)", origin: "sidebar")
            }
            if kind == .files {
                controller.onProjectFolderOpened = { [weak self, weak pane] path in
                    guard let self, let pane else { return }
                    self.offerProjectFolderSwitch(from: pane, path: path)
                }
            }
        }
        if let browser = browserController {
            browser.onEvent = { [weak self, weak win] event in
                guard let self, let win else { return }
                self.appControl.broadcast(event)
                if let name = event["event"] as? String {
                    self.recordPaneLedgerNote(
                        in: win, paneID: ledgerID, reason: name, origin: "browser-pane")
                }
            }
            browser.onAnnotationsSubmitted = { [weak self, weak win] annotations in
                guard let self, let win else { return }
                self.submitBrowserAnnotations(annotations, in: win)
            }
        }

        wireUtilityPane(pane, record: record, in: win)

        let sourceSession = sourceSession(relativeTo: anchorView, in: win)
        if let controller = codeController {
            if let sourceSession { controller.track(session: sourceSession) }
            if kind == .chat {
                // Each Chat leaf owns its own assistant so multi-pane chats
                // don't share transcripts. The first pane opened without
                // forceNewInstance can still adopt the session's pet
                // assistant so pet-popover history continues in that leaf.
                let assistant: PetAssistant
                if forceNewInstance {
                    assistant = PetAssistant(
                        config: chatConfiguration ?? config,
                        backendRunner: chatBackendRunner,
                        conversationReleaser:
                            chatConversationReleaser,
                        conversationQualityLog: .shared)
                    if let chatWorkspaceDirectory {
                        assistant.setWorkspaceDirectory(
                            chatWorkspaceDirectory)
                    } else if let sourceSession {
                        assistant.attach(to: sourceSession)
                        bindAssistant(assistant, to: sourceSession)
                    }
                } else if let sourceSession {
                    assistant = petAssistant(for: sourceSession)
                } else {
                    assistant = PetAssistant(
                        config: chatConfiguration ?? config,
                        backendRunner: chatBackendRunner,
                        conversationReleaser:
                            chatConversationReleaser,
                        conversationQualityLog: .shared)
                }
                // This Chat surface owns the conversation — drop the pet bubble.
                assistant.dismissPopover()
                record.assistant = assistant
                assistant.onOpenLink = { [weak self, weak win, weak sourceSession, weak assistant] url in
                    guard let self, let win, let assistant else { return false }
                    return self.openAssistantFileLink(
                        url,
                        in: win,
                        session: sourceSession,
                        workspace: assistant.workspaceDirectoryForChat())
                }
                if let chatTitle {
                    let title = chatTitle.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                    if !title.isEmpty {
                        pane.paneHeader.title = String(title.prefix(80))
                    }
                }
                if let chatRole {
                    let role = chatRole.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                    if !role.isEmpty {
                        record.participantRole = String(role.prefix(120))
                    }
                }
                configureCollaboration(for: record, assistant: assistant)
                let paneLedger = ledgerID
                pane.onNewChat = { [weak self, weak win, weak assistant] in
                    if let self, let win {
                        self.recordPaneLedgerNote(
                            in: win, paneID: paneLedger, reason: "chat-new",
                            origin: "chat-header")
                    }
                    // Pane-header + starts a new *thread* in this pane.
                    assistant?.startNewChat()
                }
            }
        }
        guard insertPaneView(pane, relativeTo: anchorView, vertical: vertical)
        else {
            recordPaneLedgerFailure(
                in: win, paneID: ledgerID, reason: "utility-insert-failed",
                origin: requestedSource == nil ? "utility-open" : "split-chooser")
            removeUtilityRecord(record, windowKey: id)
            return nil
        }
        // Building the Shadcn transcript/composer installs required internal
        // constraints. Do that only after the pane has received its real split
        // geometry; attaching while the new UtilityPaneView is still `.zero`
        // produces a transient required-constraint break and can strand a
        // zero-width Chat.
        if kind == .chat, let assistant = record.assistant {
            codeController?.attachAssistant(assistant)
        }
        recordPaneLedgerUtilityAdded(
            paneID: ledgerID, in: win,
            reason: requestedSource == nil ? "utility-open" : "split-insert",
            origin: requestedSource == nil ? "utility-open" : "split-chooser",
            sourceView: anchorView, vertical: vertical)
        if let browser = record.browser {
            DispatchQueue.main.async { [weak browser] in browser?.paneDidBecomeVisible() }
        }
        sidebarToggleAccessories[id]?.toggleView.setSidebarVisible(
            utilityRecord(.files, in: win) != nil)
        win.makeFirstResponder(pane)
        refreshCollaborationProjection()
        return record
    }

    /// Standard pane-leaf interactions shared by every utility pane kind:
    /// splits, zoom, focus, close, and drag-to-rearrange.
    private func wireUtilityPane(
        _ pane: UtilityPaneView, record: UtilityPanelRecord, in win: NSWindow
    ) {
        pane.onSplitRight = { [weak self, weak pane] in
            guard let self, let pane else { return }
            self.splitTerminal(relativeTo: pane, vertical: true)
        }
        pane.onSplitDown = { [weak self, weak pane] in
            guard let self, let pane else { return }
            self.splitTerminal(relativeTo: pane, vertical: false)
        }
        pane.onChooseSplitRight = { [weak self, weak pane] in
            guard let self, let pane else { return }
            self.showSplitChooser(sourceView: pane, vertical: true)
        }
        pane.onChooseSplitDown = { [weak self, weak pane] in
            guard let self, let pane else { return }
            self.showSplitChooser(sourceView: pane, vertical: false)
        }
        pane.paneHeader.onToggleZoom = { [weak self, weak pane] in
            guard let self, let pane else { return }
            self.togglePaneZoom(for: pane)
        }
        pane.paneHeader.onRenameCommit = { [weak self, weak pane] _ in
            guard let self, let pane else { return }
            self.updateCollaborationMembership(for: pane)
        }
        pane.onFocus = { [weak self, weak win, weak pane] in
            guard let self, let win, let pane else { return }
            self.updatePaneSelection(in: win, focused: pane)
        }
        pane.onClose = { [weak self, weak win, weak record] in
            guard let self, let win, let record else { return }
            self.closeUtilityPanel(record, in: win)
        }
        pane.onDragBegan = { [weak self, weak pane] point in
            guard let self, let pane else { return }
            self.beginPaneDrag(sourceView: pane, title: pane.kind.title, at: point)
        }
        pane.onDragMoved = { [weak self] point in self?.updatePaneDrag(at: point) }
        pane.onDragEnded = { [weak self] point, cancelled in
            self?.endPaneDrag(at: point, cancelled: cancelled)
        }
        pane.onChannelActivate = { [weak self, weak pane] in
            guard let self, let pane else { return }
            self.activateChannel(for: pane)
        }
        pane.onChannelDragBegan = { [weak self, weak pane] point in
            guard let self, let pane else { return }
            self.beginChannelConnectorDrag(sourceView: pane, at: point)
        }
        pane.onChannelDragMoved = { [weak self] point in
            self?.updateChannelConnectorDrag(at: point)
        }
        pane.onChannelDragEnded = { [weak self] point, cancelled in
            self?.endChannelConnectorDrag(at: point, cancelled: cancelled)
        }
    }

    /// Agent-requested surface (markdown / MCP-UI HTML / URL) as a ratio'd
    /// split beside the requesting pane, or as its own plain window.
    /// Returns the surface's ledger id, or an error string.
    private func openSurfacePanel(
        _ request: AgentSurfaceRequest, for session: TerminalSession
    ) -> String {
        let controller = SurfacePaneController(
            request: request,
            interfaceFontName: config.interfaceFontFace,
            interfaceFontSize: config.interfaceFontSize)
        let ledgerID = "surface-\(nextSurfaceLedgerID)"
        nextSurfaceLedgerID += 1
        controller.onUIEvent = { [weak self] payload in
            self?.appControl.broadcast([
                "event": "ui", "surface": ledgerID, "payload": payload,
            ])
        }

        if request.target == .window {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 720),
                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered, defer: false)
            window.title = request.title ?? "Agent Surface"
            window.isReleasedWhenClosed = false
            window.contentView = controller.view
            window.center()
            // An agent opening a doc must not steal the user's keyboard focus.
            window.orderFront(nil)
            surfaceWindowControllers[ObjectIdentifier(window)] = controller
            surfaceWindows[ledgerID] = window
            // Box so the observer can remove itself without capturing a
            // mutating local (Sendable-closure diagnostic on `var token`).
            final class CloseObserver {
                var token: NSObjectProtocol?
            }
            let closeObserver = CloseObserver()
            closeObserver.token = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] note in
                if let token = closeObserver.token {
                    NotificationCenter.default.removeObserver(token)
                    closeObserver.token = nil
                }
                guard let closing = note.object as? NSWindow else { return }
                let key = ObjectIdentifier(closing)
                self?.surfaceWindowControllers[key]?.teardown()
                self?.surfaceWindowControllers.removeValue(forKey: key)
                self?.surfaceWindows.removeValue(forKey: ledgerID)
                self?.appControl.broadcast([
                    "event": "surface-closed", "surface": ledgerID,
                ])
            }
            return ledgerID
        }

        guard let win = session.view.window else { return "error: pane has no window" }
        let pane = UtilityPaneView(
            kind: .surface, contentView: controller.view,
            background: .clear, blurred: false,
            interfaceFontName: config.interfaceFontFace)
        if let title = request.title { pane.paneHeader.title = title }
        let record = UtilityPanelRecord(surface: controller, pane: pane, ledgerID: ledgerID)
        record.ownerWindow = win
        utilityPanels[ObjectIdentifier(win), default: []].append(record)
        wireUtilityPane(pane, record: record, in: win)
        guard insertPaneView(
            pane, relativeTo: session.view,
            vertical: request.isVertical, newFirst: request.newFirst)
        else {
            removeUtilityRecord(record, windowKey: ObjectIdentifier(win))
            return "error: could not insert surface split"
        }
        recordPaneLedgerUtilityAdded(
            paneID: ledgerID, in: win, reason: "surface-open", origin: "agent-surface",
            sourceView: session.view, vertical: request.isVertical)
        // insertPaneView centers the divider on the next runloop turn; queue
        // the requested ratio behind that so it wins.
        DispatchQueue.main.async { [weak pane] in
            guard let pane, let split = pane.superview as? NSSplitView,
                  split.arrangedSubviews.count == 2 else { return }
            let total = split.isVertical ? split.bounds.width : split.bounds.height
            let position = request.newFirst
                ? total * request.ratio
                : total * (1 - request.ratio)
            split.setPosition(position, ofDividerAt: 0)
        }
        return ledgerID
    }

    @discardableResult
    private func closeUtilityPanel(
        _ record: UtilityPanelRecord,
        in win: NSWindow
    ) -> Bool {
        let id = ObjectIdentifier(win)
        restorePaneZoom(containing: record.pane, refocus: false)
        let lifecycleRoot = paneLayoutHost(of: win, containing: record.pane)
        let tabRoot = win === quickTerminal.window
            ? quickTerminal.rootView(containing: record.pane)
            : lifecycleRoot
        if let root = lifecycleRoot {
            let didRemove = PaneLayoutController.removeLeaf(record.pane, from: root)
            if !didRemove {
                PaneLog.log(
                    "ERROR utility removal failed pane=\(record.ledgerID) "
                        + "tree=\(PaneLog.describe(root))")
                recordPaneLedgerFailure(
                    in: win, paneID: record.ledgerID,
                    reason: "utility-remove-failed", origin: "utility-pane")
                // The pane is still a live UI owner. Keep its controller,
                // assistant, and registry record intact so a structural
                // failure cannot turn it into an untracked black/orphan pane.
                return false
            }
        } else {
            if let split = record.pane.superview as? NSSplitView {
                record.pane.removeFromSuperview()
                collapse(split, in: win)
            } else {
                record.pane.removeFromSuperview()
            }
        }
        leaveCollaborationPane(record.pane)
        if let browser = record.browser {
            browser.cancelPendingAutomation()
            appControl.broadcast(["event": "browser-closed", "browserId": browser.browserID])
        }
        if let surface = record.surface {
            surface.teardown()
            appControl.broadcast(["event": "surface-closed", "surface": record.ledgerID])
        }
        if let cloudRuntimeAdapter = record.cloudRuntimeAdapter {
            Task {
                await cloudRuntimeAdapter.interrupt()
                await cloudRuntimeAdapter.close()
            }
            record.cloudRuntimeAdapter = nil
        }
        if let assistant = record.assistant {
            appControl.broadcast([
                "event": "chat-closed",
                "chatId": record.ledgerID,
            ])
            let remainsOwnedByPet = petAssistants.values.contains { $0 === assistant }
            // A Chat pane may share the terminal's pet assistant. Closing only
            // that presentation must not cancel a turn still owned by the pet;
            // final-owner invalidation performs cancellation and backend release.
            if !remainsOwnedByPet { assistant.invalidate() }
            record.assistant = nil
        }
        removeUtilityRecord(record, windowKey: id)
        recordPaneLedgerUtilityRemoved(
            paneID: record.ledgerID, in: win, reason: "utility-close", origin: "utility-pane")
        stabilizePaneTree(in: win, root: lifecycleRoot, reason: "utility-close")
        if PaneLifecyclePolicy.shouldCloseTab(
            remainingPaneCount: remainingTabLeafCount(in: win, rootedAt: tabRoot)
        ) {
            if win === quickTerminal.window, let tabRoot {
                if !quickTerminal.removeTab(rootView: tabRoot) {
                    PaneLog.log(
                        "ERROR quick tab removal failed after utility close "
                            + "pane=\(record.ledgerID)")
                }
            } else {
                win.close()
            }
            return true
        }
        sidebarToggleAccessories[id]?.toggleView.setSidebarVisible(
            utilityRecord(.files, in: win) != nil)
        let ownsActivePage = win !== quickTerminal.window
            || tabRoot == nil
            || quickTerminal.activeRootView === tabRoot
        guard ownsActivePage else { return true }
        let rootedSessions = sessions(in: win, rootedAt: tabRoot)
        if rootedSessions.isEmpty {
            if let remaining = paneLeafViews(in: win, rootedAt: tabRoot).first {
                win.makeFirstResponder(remaining)
                updatePaneSelection(in: win, focused: remaining, rootedAt: tabRoot)
            }
        } else {
            refocusTerminal(in: win)
        }
        return true
    }

    func installSidebarToggle(in win: NSWindow) {
        let id = ObjectIdentifier(win)
        if let existing = sidebarToggleAccessories[id] {
            existing.toggleView.setSidebarVisible(utilityRecord(.files, in: win) != nil)
            return
        }

        let accessory = SidebarToggleAccessory()
        accessory.toggleView.onClick = { [weak self, weak win] in
            guard let self, let win else { return }
            _ = self.toggleCodeView(in: win)
        }
        accessory.toggleView.setSidebarVisible(utilityRecord(.files, in: win) != nil)
        accessory.attach(to: win)
        sidebarToggleAccessories[id] = accessory
    }

    /// Keep keyboard input in the terminal after sidebar toggles.
    private func refocusTerminal(in win: NSWindow) {
        if win.firstResponder is TerminalView { return }
        let activeRoot = terminalRoot(of: win)
        let zoomed = paneZoomStates.values.first {
            guard let activeRoot else { return false }
            return $0.root === activeRoot
        }?.pane as? TerminalView
        if let target = zoomed ?? activeSessions(in: win).first?.view {
            win.makeFirstResponder(target)
        }
    }

    // MARK: - pet assistant

    /// One assistant per session (kept so the popover survives focus changes).
    private var petAssistants: [Int: PetAssistant] = [:]
    /// Mirrors `config.petHidden` so "Hide Until Needed" survives relaunch.
    private var petHiddenUntilNeeded: Bool {
        get { config.petHidden }
        set { config.petHidden = newValue }
    }
    private var temporarilyRevealedPetSessionID: Int?

    private func configureSessionNotch() {
        notch.configure(
            fontName: config.fontName, fontStyle: config.fontStyle,
            fontSize: config.fontSize, pet: config.pet)
        notch.onOpenSession = { [weak self] session, mode in
            self?.openDetectedSession(session, mode: mode)
        }
    }

    private func openDetectedSession(
        _ detected: AgentSession, mode: SessionOpenMode
    ) {
        switch mode {
        case .chat:
            recoverDetectedSessionInChat(detected)
        case .resume:
            if !resumeDetectedSession(detected) {
                recoverDetectedSessionInChat(detected)
            }
        case .automatic:
            if let processID = detected.processID,
               let owner = sessions.first(where: {
                   ForegroundProcessTracker.isProcess(
                       processID, ownedByShell: $0.pty.pid)
               }) {
                focusSession(owner)
                return
            }
            if detected.isLive, let processID = detected.processID,
               activateHostApplication(for: processID) {
                return
            }
            if !detected.isLive, resumeDetectedSession(detected) { return }
            recoverDetectedSessionInChat(detected)
        }
    }

    private func activateHostApplication(for processID: pid_t) -> Bool {
        var current = processID
        var visited = Set<pid_t>()
        for _ in 0..<32 {
            guard visited.insert(current).inserted else { break }
            if let app = NSRunningApplication(processIdentifier: current),
               app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
               app.activationPolicy == .regular {
                return app.activate(options: [.activateAllWindows])
            }
            guard let parent = ForegroundProcessTracker.parentProcessID(of: current),
                  parent > 1 else { break }
            current = parent
        }
        return false
    }

    @discardableResult
    private func resumeDetectedSession(_ detected: AgentSession) -> Bool {
        guard !detected.isLive else { return false }
        let kind: CLIExecutableKind = detected.kind == .claude ? .claude : .codex
        guard let executable = CLIExecutableResolver.resolve(kind),
              let command = detected.resumeCommand(executablePath: executable.path)
        else { return false }
        _ = openTab(cwd: detected.workingDirectory, launchCommand: command)
        return true
    }

    private func queueLaunchCommand(_ command: String, for session: TerminalSession) {
        pendingLaunchCommands[session.id] = command
        // OSC 133 A/B normally arrives first. This fallback supports shells
        // without Infinitty's integration and is cancelled by the first marker.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self, weak session] in
            guard let self, let session else { return }
            self.flushPendingLaunchCommand(for: session)
        }
    }

    private func flushPendingLaunchCommand(for session: TerminalSession) {
        guard let command = pendingLaunchCommands.removeValue(forKey: session.id) else { return }
        session.view.showAgentGlow()
        session.pty.write(Array(command.utf8) + [0x0D])
    }

    private func recoverDetectedSessionInChat(_ detected: AgentSession) {
        let source = focusedSession()
            ?? sessions.first(where: { !$0.view.isHiddenOrHasHiddenAncestor })
            ?? openTab(cwd: detected.workingDirectory)
        guard let win = source.view.window else { return }
        focusSession(source)
        guard let record = openUtilityPanel(
            .chat, in: win, relativeTo: source.view, vertical: true,
            forceNewInstance: true)
        else { return }
        let assistant = record.assistant ?? PetAssistant(
            config: config, conversationQualityLog: .shared)
        if record.assistant == nil {
            bindAssistant(assistant, to: source)
            record.assistant = assistant
            configureCollaboration(for: record, assistant: assistant)
        }
        assistant.prepareRecovery(
            context: detected.recoveryContext,
            provider: detected.kind == .claude ? .claude : .codex,
            transcriptPath: detected.id)
        record.controller?.track(session: source)
        record.controller?.attachAssistant(assistant)
        record.controller?.focusChatInput()
    }

    /// Legacy single-selection entry point. Browser feedback normally arrives
    /// through the batch callback so one Send becomes one normal chat request.
    private func submitBrowserAnnotation(_ annotation: BrowserAnnotation, in win: NSWindow) {
        submitBrowserAnnotations([annotation], in: win)
    }

    /// Browser feedback becomes a normal chat turn, rather than an opaque
    /// side channel. BrowserAnnotation.aiContext(for:) explicitly marks page
    /// content as untrusted before it reaches a model.
    private func submitBrowserAnnotations(_ annotations: [BrowserAnnotation], in win: NSWindow) {
        guard !annotations.isEmpty else { return }
        let sourceLedgerID = annotations.first
            .flatMap { browserRecord(withID: $0.browserID)?.ledgerID } ?? "browser"
        recordPaneLedgerNote(
            in: win, paneID: sourceLedgerID, reason: "browser-annotations",
            origin: "browser-inspector")
        guard let source = focusedSession(in: win) ?? activeSessions(in: win).first else {
            // A Browser-only tab is still valid after its last terminal exits.
            // Create or reuse a detached assistant: it can answer via the
            // app-level browser tools without pretending terminal context is
            // present, and will rebind if a terminal is later added.
            guard let record = openUtilityPanel(.chat, in: win) else { return }
            let assistant = record.assistant ?? PetAssistant(
                config: config, conversationQualityLog: .shared)
            record.assistant = assistant
            configureCollaboration(for: record, assistant: assistant)
            record.controller?.attachAssistant(assistant)
            let paneLedger = record.ledgerID
            record.pane.onNewChat = { [weak self, weak win, weak assistant] in
                if let self, let win {
                    self.recordPaneLedgerNote(
                        in: win, paneID: paneLedger, reason: "chat-new",
                        origin: "chat-header")
                }
                assistant?.startNewChat()
            }
            assistant.submitBrowserAnnotations(annotations)
            win.makeFirstResponder(record.pane)
            broadcastBrowserAnnotationSubmission(annotations)
            return
        }
        // Prefer an existing Chat pane; don't force a second leaf for browser
        // feedback — annotations join the focused/most-recent conversation.
        guard let record = openUtilityPanel(.chat, in: win) else { return }
        let assistant = record.assistant ?? petAssistant(for: source)
        if record.assistant == nil {
            bindAssistant(assistant, to: source)
            record.controller?.track(session: source)
        }
        record.assistant = assistant
        configureCollaboration(for: record, assistant: assistant)
        record.controller?.attachAssistant(assistant)
        assistant.submitBrowserAnnotations(annotations)
        win.makeFirstResponder(record.pane)
        broadcastBrowserAnnotationSubmission(annotations)
    }

    private func broadcastBrowserAnnotationSubmission(_ annotations: [BrowserAnnotation]) {
        guard let first = annotations.first else { return }
        appControl.broadcast([
            "event": "browser-annotation-submitted",
            "origin": URL(string: first.url)?.host ?? "",
            "documentId": first.documentID,
            "annotationCount": annotations.count,
        ])
    }

    private func petAssistant(for session: TerminalSession) -> PetAssistant {
        if let existing = petAssistants[session.id] { return existing }
        let created = PetAssistant(config: config, conversationQualityLog: .shared)
        bindAssistant(created, to: session)
        petAssistants[session.id] = created
        return created
    }

    private func bindAssistant(_ assistant: PetAssistant, to session: TerminalSession) {
        assistant.attach(to: session)
        assistant.onShowInSidePanel = { [weak self, weak session] paths, query in
            guard let self, let session else { return }
            self.showAssistantResults(paths, query: query, for: session)
        }
        assistant.onOpenLink = { [weak self, weak session] url in
            guard let self, let session else { return false }
            return self.openAssistantFileLink(url, for: session)
        }
        assistant.onPetMessage = { [weak self, weak session] answer in
            guard let self, let session else { return }
            self.presentPetMessage(PetSpeechText.notification(answer), for: session)
        }
    }

    /// A Chat created from a terminal can share that terminal's pet assistant.
    /// If the user then splits a new terminal from that Chat, move the existing
    /// pet ownership to the new terminal before rebinding it. Pane-only
    /// assistants from additional Chat leaves stay pane-owned.
    private func bindAssistantAfterChatSplit(
        _ assistant: PetAssistant, to session: TerminalSession
    ) {
        let previousOwnerIDs = petAssistants.compactMap { id, candidate in
            candidate === assistant && id != session.id ? id : nil
        }
        if !previousOwnerIDs.isEmpty {
            for id in previousOwnerIDs {
                petAssistants.removeValue(forKey: id)
            }
            petAssistants[session.id] = assistant
        }
        bindAssistant(assistant, to: session)
    }

    private func presentPetAssistant(for session: TerminalSession) {
        let assistant = petAssistant(for: session)
        // Any visible Chat pane → focus the most recent one. Never stack the
        // pet popover on top, and never overwrite that pane's assistant (each
        // multi-chat leaf owns its own transcript).
        if let win = session.view.window,
           let chat = utilityRecords(in: win).reversed().first(where: {
               $0.kind == .chat && !$0.pane.isHiddenOrHasHiddenAncestor
           }) {
            assistant.dismissPopover()
            chat.assistant?.dismissPopover()
            if let chatAssistant = chat.assistant {
                chat.controller?.attachAssistant(chatAssistant)
            }
            restorePaneZoom(revealing: chat.pane)
            chat.controller?.focusChatInput()
            win.makeFirstResponder(chat.pane)
            return
        }
        guard let anchor = session.renderer.petHitRect(in: session.view) else { return }
        assistant.presentInput(anchorRect: anchor, in: session.view)
    }

    private func changePetScale(to scale: CGFloat) {
        config.petScale = min(max(scale, 0.1), 2)
        petHiddenUntilNeeded = false
        temporarilyRevealedPetSessionID = nil
        do {
            try config.saveAll()
        } catch {
            FileHandle.standardError.write(
                Data("infinitty: could not save pet size: \(error)\n".utf8))
        }
        refreshPets()
    }

    private func hidePetUntilNeeded() {
        petHiddenUntilNeeded = true
        temporarilyRevealedPetSessionID = nil
        savePetVisibility()
        refreshPets()
    }

    private func keepPetVisible() {
        petHiddenUntilNeeded = false
        temporarilyRevealedPetSessionID = nil
        savePetVisibility()
        refreshPets()
    }

    /// Persist the hide/show choice so it is still in force next launch.
    private func savePetVisibility() {
        do {
            try config.saveAll()
        } catch {
            FileHandle.standardError.write(
                Data("infinitty: could not save pet visibility: \(error)\n".utf8))
        }
    }

    private func presentPetMessage(
        _ message: String, for session: TerminalSession,
        timeout: TimeInterval = 8, onClick: (() -> Void)? = nil
    ) {
        guard config.pet != nil, !message.isEmpty,
              !session.view.isHiddenOrHasHiddenAncestor else { return }
        if petHiddenUntilNeeded {
            temporarilyRevealedPetSessionID = session.id
            refreshPets()
        }
        session.view.showPetSpeech(message, timeout: timeout, onClick: onClick) {
            [weak self, weak session] in
            guard let self, let session, self.petHiddenUntilNeeded,
                  self.temporarilyRevealedPetSessionID == session.id else { return }
            self.temporarilyRevealedPetSessionID = nil
            self.refreshPets()
        }
    }

    /// Watch each pane's live cwd; the first time a pane lands in a repo,
    /// mine that repo for something genuinely useful (AGENTS.md/CLAUDE.md
    /// commands, package scripts, Makefile targets) and offer ONE tip.
    private func installRepoTipMonitor() {
        repoTipObserver = NotificationCenter.default.addObserver(
            forName: ForegroundProcessTracker.cwdDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let tracker = notification.object as? ForegroundProcessTracker,
                  let session = self.sessions.first(where: { $0.processTracker === tracker }),
                  let cwd = notification.userInfo?[ForegroundProcessTracker.cwdKey] as? String
            else { return }
            self.maybeShowRepoTip(for: session, cwd: cwd)
        }
    }

    private func maybeShowRepoTip(for session: TerminalSession, cwd: String) {
        guard config.pet != nil,
              Date().timeIntervalSince(lastPetTipAt) > 90 else { return }
        let sessionID = session.id
        DispatchQueue.global(qos: .utility).async { [weak self, weak session] in
            guard let root = PetTipScanner.repoRoot(for: cwd) else { return }
            let tips = PetTipScanner.scan(directory: root)
            guard !tips.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self, let session,
                      !(self.petTipShownRoots[sessionID]?.contains(root) ?? false),
                      Date().timeIntervalSince(self.lastPetTipAt) > 90 else { return }
                self.petTipShownRoots[sessionID, default: []].insert(root)
                let index = self.petTipRotation[root, default: 0]
                self.petTipRotation[root] = index + 1
                self.lastPetTipAt = Date()
                let tip = tips[index % tips.count]
                self.presentPetMessage(
                    PetSpeechText.tip(tip), for: session, timeout: 12,
                    onClick: tip.command.map { command in
                        { [weak self, weak session] in
                            guard let self, let session else { return }
                            self.insertSuggestedCommand(command, into: session)
                        }
                    })
            }
        }
    }

    /// Type a suggested command at the pane's prompt — no newline, the user
    /// reviews and hits return. Refuses when something other than the shell
    /// is foreground so we never type into a running TUI.
    private func insertSuggestedCommand(_ command: String, into session: TerminalSession) {
        let foreground = ForegroundProcessTracker.foregroundProcess(of: session.pty.pid)
        guard foreground == nil || foreground?.pid == session.pty.pid else { return }
        session.terminal.userDidInput()
        session.pty.write(Array(command.utf8))
        session.view.window?.makeFirstResponder(session.view)
    }

    /// "Show in Side Panel" from the pet's result bubble: open the code view
    /// if needed and load the assistant's file results into it.
    private func showAssistantResults(
        _ paths: [String], query: String?, for session: TerminalSession
    ) {
        guard let win = session.view.window,
              win.tabbingIdentifier == "infinitty",
              win !== quickTerminal.window else { return }
        guard let controller = openCodeView(in: win) else { return }
        controller.track(session: session)
        controller.showSearchResults(paths, query: query)
    }

    /// Handle a local markdown link from Chat without leaving the app. The
    /// Files pane owns both ordinary source previews and git's diff viewer;
    /// HTTP and other non-file URLs deliberately stay with SwiftUI's default
    /// browser handling.
    private func openAssistantFileLink(_ url: URL, for session: TerminalSession) -> Bool {
        guard let win = session.view.window else { return false }
        return openAssistantFileLink(
            url,
            in: win,
            session: session,
            workspace: session.currentDirectory())
    }

    private func openAssistantFileLink(
        _ url: URL,
        in win: NSWindow,
        session: TerminalSession?,
        workspace: String?
    ) -> Bool {
        guard url.isFileURL, !url.path.isEmpty,
              win.tabbingIdentifier == "infinitty",
              win !== quickTerminal.window else { return false }

        let rawPath = (url.path as NSString).expandingTildeInPath
        let targetPath: String
        if rawPath.hasPrefix("/") {
            targetPath = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        } else if let cwd = workspace {
            targetPath = URL(fileURLWithPath: cwd, isDirectory: true)
                .appendingPathComponent(rawPath).standardizedFileURL.path
        } else {
            return false
        }

        guard let controller = openCodeView(in: win) else { return false }
        if let session { controller.track(session: session) }
        return controller.openFileLink(URL(fileURLWithPath: targetPath))
    }

    public func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleCodeView(_:)) {
            let standard = standardKeyWindow()
            item.state = standard.flatMap {
                utilityRecord(.files, in: $0)
            } != nil ? .on : .off
            return standard != nil
        }
        if item.action == #selector(openBrowserPane(_:))
            || item.action == #selector(newBrowserPane(_:)) {
            return standardKeyWindow() != nil
        }
        if item.action == #selector(openFilesPane(_:)) {
            guard let window = standardKeyWindow() else { return false }
            let root = focusedPaneLeaf(in: window).flatMap {
                terminalRoot(of: window, containing: $0)
            }
            let hasFiles = utilityRecord(
                .files, in: window, rootedAt: root) != nil
            item.toolTip = hasFiles
                ? "This tab already has a Files pane"
                : "Open Files"
            return !hasFiles
        }
        return true
    }

    // MARK: - app control API (external apps / MCP)

    private func handleContextualAppRequest(
        _ context: AppControlRequestContext,
        _ request: String
    ) -> String {
        let prefix = "assistant-approval "
        guard request.hasPrefix(prefix) else { return handleAppRequest(request) }
        guard let expectedPath = MCPConfiguration.mcpExecutablePath(),
              let peerPath = AppControlServer.executablePath(
                for: context.peerProcessID),
              Self.sameExecutable(peerPath, expectedPath) else {
            return AssistantApprovalControlCodec.response(
                error: "Approval requests are accepted only from Infinitty's bundled MCP bridge.")
        }
        let encoded = String(request.dropFirst(prefix.count))
        let approvalRequest: AssistantApprovalRequest
        switch AssistantApprovalControlCodec.decodeRequest(encoded) {
        case .success(let decoded): approvalRequest = decoded
        case .failure(let error):
            return AssistantApprovalControlCodec.response(
                error: error.localizedDescription)
        }
        let decision = AssistantApprovalBroker.shared.requestBlocking(
            approvalRequest)
        return AssistantApprovalControlCodec.response(decision: decision)
    }

    private static func sameExecutable(_ lhs: String, _ rhs: String) -> Bool {
        let canonical: (String) -> String = {
            URL(fileURLWithPath: $0)
                .resolvingSymlinksInPath()
                .standardizedFileURL.path
        }
        return canonical(lhs) == canonical(rhs)
    }

    /// Run work on the main thread from a socket thread, with a deadline.
    /// `cursor` control verb: drive an agent's virtual pointer inside the app.
    ///
    /// Payload: {"action":"show"|"hide"|"hide-all"|"remove", "agent":"id",
    ///           "name":"Label", "pane":"handle", "x":0..1, "y":0..1,
    ///           "note":"this button", "sticky":false}
    private func handleAgentCursorControl(_ arg: String) -> String {
        let object = (try? JSONSerialization.jsonObject(
            with: Data(arg.utf8))) as? [String: Any] ?? [:]
        let action = (object["action"] as? String ?? "show").lowercased()
        let agentID = (object["agent"] as? String).flatMap {
            $0.isEmpty ? nil : $0
        } ?? "agent"

        let result = onMain { () -> String in
            MainActor.assumeIsolated {
                switch action {
                case "hide":
                    self.hideAgentCursor(agentID: agentID)
                    return "ok"
                case "hide-all":
                    self.hideAllAgentCursors()
                    return "ok"
                case "remove":
                    self.removeAgentCursor(agentID: agentID)
                    return "ok"
                case "show":
                    var point: CGPoint?
                    if let x = object["x"] as? Double,
                       let y = object["y"] as? Double
                    {
                        point = CGPoint(x: x, y: y)
                    }
                    let outcome = self.pointAgentCursor(
                        agentID: agentID,
                        agentName: object["name"] as? String ?? agentID,
                        paneID: object["pane"] as? String,
                        callerScope: object["scope"] as? String,
                        point: point,
                        note: object["note"] as? String,
                        sticky: object["sticky"] as? Bool ?? false)
                    if let failure = outcome["error"] as? String {
                        return "error: \(failure)"
                    }
                    let data = (try? JSONSerialization.data(
                        withJSONObject: outcome)) ?? Data("{}".utf8)
                    return String(decoding: data, as: UTF8.self)
                default:
                    return "error: unknown cursor action \(action)"
                }
            }
        }
        return result ?? "error: timed out"
    }

    private func onMain<T>(_ work: @escaping () -> T) -> T? {
        if Thread.isMainThread { return work() }
        var result: T?
        let sem = DispatchSemaphore(value: 0)
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
            result = work()
            sem.signal()
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
        return sem.wait(timeout: .now() + 3) == .success ? result : nil
    }

    /// AppKit provisioning is required work, not a best-effort control query.
    /// Await the main actor instead of timing out while its run loop is busy;
    /// a timed-out block remains queued and can otherwise create panes after
    /// the proposal has already been marked failed.
    private func onMainAsync<T>(
        _ work: @escaping @MainActor () -> T
    ) async -> T {
        await MainActor.run {
            work()
        }
    }

    private func session(withID id: Int) -> TerminalSession? {
        onMain { self.sessions.first { $0.id == id } } ?? nil
    }

    /// Browser actions are asynchronous WebKit work.  The app-control socket
    /// runs on a worker thread, schedules the UI mutation on AppKit's main
    /// thread, then waits only on that worker for the browser completion.
    /// This deliberately avoids blocking the main run loop during navigation.
    private func handleBrowserControl(_ encoded: String) -> String {
        let request: [String: Any]
        switch BrowserControlCodec.decode(encoded) {
        case let .success(value): request = value
        case let .failure(error):
            return BrowserControlCodec.response(
                error: "invalid_request", message: error.localizedDescription)
        }
        if let version = request["v"] as? Int, version != 1 {
            return BrowserControlCodec.response(
                error: "unsupported_version", message: "Browser request version \(version) is unsupported.")
        }

        let done = DispatchSemaphore(value: 0)
        let operationState = BrowserControlOperation()
        var response = BrowserControlCodec.response(
            error: "browser_unavailable", message: "Browser control did not start.")
        let started = onMain { () -> Bool in
            guard !operationState.isCancelled else { return false }
            let operation = request["op"] as? String ?? ""
            let finish: (String) -> Void = { value in
                guard operationState.claimCompletion() else { return }
                response = value
                done.signal()
            }

            if operation == "list" {
                let browsers = self.utilityPanels.values
                    .flatMap { $0 }
                    .compactMap(\.browser)
                    .map { $0.controlState() }
                finish(BrowserControlCodec.response(result: ["browsers": browsers]))
                return true
            }

            if operation == "open" {
                var browserRequest = request
                if let url = request["url"] as? String, !url.isEmpty {
                    browserRequest["op"] = "navigate"
                } else {
                    browserRequest["op"] = "state"
                }

                // Optional target: focus (and optionally navigate) a specific
                // existing instance instead of the most recent one.
                if let browserID = request["browserId"] as? String, !browserID.isEmpty {
                    guard let record = self.browserRecord(withID: browserID),
                          let browser = record.browser else {
                        finish(BrowserControlCodec.response(
                            error: "unknown_browser",
                            message: "No live browser has id \(browserID)."))
                        return true
                    }
                    self.restorePaneZoom(revealing: record.pane)
                    record.pane.window?.makeFirstResponder(record.pane)
                    browser.performAutomation(
                        browserRequest, isCancelled: { operationState.isCancelled },
                        completion: finish)
                    return true
                }

                let host: NSWindow?
                if let anchor = request["anchorPane"] as? Int,
                   let session = self.sessions.first(where: { $0.id == anchor }) {
                    host = session.view.window
                } else {
                    host = NSApp.keyWindow.flatMap {
                        $0.tabbingIdentifier == "infinitty" && $0 !== self.quickTerminal.window ? $0 : nil
                    } ?? NSApp.windows.first(where: {
                        $0.tabbingIdentifier == "infinitty" && $0 !== self.quickTerminal.window
                    })
                }

                let window: NSWindow
                if let host {
                    window = host
                } else {
                    // A browser needs a real native main-tab host.  Keep the
                    // initial terminal visible instead of creating a hidden
                    // process; it also supplies the local AI/chat context.
                    let created = self.makeTerminalWindow()
                    window = created.0
                    window.orderFront(nil)
                    created.1.launch()
                }
                let wantsNewInstance = request["newPane"] as? Bool ?? false
                guard let record = self.openUtilityPanel(
                          .browser, in: window, forceNewInstance: wantsNewInstance),
                      let browser = record.browser else {
                    finish(BrowserControlCodec.response(
                        error: "open_failed", message: "Could not create a browser pane."))
                    return true
                }
                browser.performAutomation(
                    browserRequest, isCancelled: { operationState.isCancelled }, completion: finish)
                self.appControl.broadcast([
                    "event": "browser-opened", "browserId": browser.browserID,
                ])
                return true
            }

            guard let browserID = request["browserId"] as? String, !browserID.isEmpty else {
                finish(BrowserControlCodec.response(
                    error: "missing_browser", message: "browserId is required."))
                return true
            }
            guard let browser = self.browserRecord(withID: browserID)?.browser else {
                finish(BrowserControlCodec.response(
                    error: "unknown_browser", message: "No live browser has id \(browserID)."))
                return true
            }
            browser.performAutomation(
                request, isCancelled: { operationState.isCancelled }, completion: finish)
            return true
        } ?? false

        guard started else {
            operationState.cancel()
            return BrowserControlCodec.response(
                error: "main_thread_timeout", message: "Could not schedule browser control on the main thread.")
        }
        guard done.wait(timeout: .now() + 40) == .success else {
            operationState.cancel()
            return BrowserControlCodec.response(
                error: "timeout", message: "Browser operation timed out.")
        }
        return response
    }

    private func handleCollaborationControl(_ encoded: String) -> String {
        return collaborationQueue.sync {
            let result = collaborationCoordinator.execute(encoded)
            if let snapshot = result.snapshot {
                DispatchQueue.main.async { [weak self] in
                    self?.applyCollaborationProjection(snapshot)
                }
            }
            return result.response
        }
    }

    private func chatControlState(
        _ record: UtilityPanelRecord
    ) -> [String: Any]? {
        guard let assistant = record.assistant else { return nil }
        var state = assistant.controlState().jsonObject()
        state["chatId"] = record.ledgerID
        state["paneId"] = collaborationEndpoint(for: record.pane).id
        state["title"] = record.pane.paneHeader.title
        state["role"] = record.participantRole
        let owner = record.pane.window ?? record.ownerWindow
        state["focused"] = owner?.firstResponder === record.pane
        state["open"] = record.pane.superview != nil && owner != nil
        state["channelId"] = channelID(for: record.pane) ?? NSNull()
        let participant = collaborationParticipant(for: record.pane)
        state["provider"] =
            participant?.provider ?? record.configuredProvider ?? NSNull()
        state["model"] =
            participant?.modelID ?? record.configuredModel ?? NSNull()
        return state
    }

    private func chatTodoState(
        _ record: UtilityPanelRecord,
        threadID: String?,
        todos: [ChatTodo]
    ) -> [String: Any] {
        let resolvedThreadID = threadID
            ?? record.assistant?.controlState().activeThreadID
            ?? ""
        return [
            "chatId": record.ledgerID,
            "threadId": resolvedThreadID,
            "todos": todos.map { todo -> [String: Any] in
                var value: [String: Any] = [
                    "id": todo.id,
                    "content": todo.text,
                    "status": todo.status.canonicalValue,
                ]
                value["assignee"] = todo.assignee ?? NSNull()
                return value
            },
        ]
    }

    private enum ChatConfigurationResult {
        case success(AppConfig)
        case failure(String)
    }

    private func configuredChat(
        provider rawProvider: String?,
        model: String?
    ) -> ChatConfigurationResult {
        guard let rawProvider else { return .success(config) }
        let provider = rawProvider
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let supported = Set(
            InfinittyAIProvider.allCases.map(\.rawValue) + ["auto"])
        guard supported.contains(provider) else {
            return .failure(
                "Unknown provider '\(rawProvider)'. Use auto, claude, codex, "
                    + "opencode, hermes, amp, or apple.")
        }
        var value = config
        value.aiProvider = provider
        let model = model?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        switch provider {
        case "claude": value.claudeModel = model
        case "codex": value.codexModel = model
        case "opencode": value.opencodeModel = model
        case "hermes": value.hermesModel = model
        case "amp": value.ampModel = model
        default: break
        }
        return .success(value)
    }

    private func handleChatControl(_ encoded: String) -> String {
        let request: [String: Any]
        switch BrowserControlCodec.decode(encoded) {
        case .success(let value):
            request = value
        case .failure(let error):
            return BrowserControlCodec.response(
                error: "invalid_request",
                message: error.localizedDescription)
        }
        guard request["v"] as? Int == 1 else {
            return BrowserControlCodec.response(
                error: "unsupported_version",
                message: "Chat requests require version 1.")
        }
        let operation = request["op"] as? String ?? ""
        let response = onMain { () -> String in
            if operation == "list" {
                let chats = self.utilityPanels.values
                    .flatMap { $0 }
                    .filter { $0.kind == .chat }
                    .compactMap(self.chatControlState)
                    .sorted {
                        ($0["chatId"] as? String ?? "")
                            < ($1["chatId"] as? String ?? "")
                    }
                return BrowserControlCodec.response(
                    result: ["chats": chats])
            }

            if operation == "create" {
                let chatConfiguration: AppConfig
                switch self.configuredChat(
                    provider: request["provider"] as? String,
                    model: request["model"] as? String)
                {
                case .success(let value):
                    chatConfiguration = value
                case .failure(let message):
                    return BrowserControlCodec.response(
                        error: "invalid_provider", message: message)
                }
                let workspace: String?
                if let rawWorkspace = request["workspace"] as? String {
                    let resolved = URL(fileURLWithPath: rawWorkspace)
                        .resolvingSymlinksInPath().standardizedFileURL
                    var isDirectory: ObjCBool = false
                    guard FileManager.default.fileExists(
                        atPath: resolved.path,
                        isDirectory: &isDirectory),
                          isDirectory.boolValue
                    else {
                        return BrowserControlCodec.response(
                            error: "invalid_workspace",
                            message:
                                "workspace must be an existing directory.")
                    }
                    workspace = resolved.path
                } else {
                    workspace = nil
                }
                let existingWindow = self.standardKeyWindow()
                    ?? NSApp.windows.first(where: {
                        $0.tabbingIdentifier == "infinitty"
                            && $0 !== self.quickTerminal.window
                    })
                let window: NSWindow
                if let existingWindow {
                    window = existingWindow
                } else {
                    let created = self.makeTerminalWindow(cwd: workspace)
                    window = created.0
                    window.orderFront(nil)
                    created.1.launch()
                }
                guard let record = self.openUtilityPanel(
                          .chat,
                          in: window,
                          forceNewInstance: true,
                          chatConfiguration: chatConfiguration,
                          chatWorkspaceDirectory: workspace,
                          chatTitle: request["name"] as? String,
                          chatRole: request["role"] as? String),
                      let state = self.chatControlState(record)
                else {
                    return BrowserControlCodec.response(
                        error: "create_failed",
                        message: "Could not create the Chat pane.")
                }
                self.appControl.broadcast([
                    "event": "chat-opened",
                    "chatId": record.ledgerID,
                    "paneId": self.collaborationEndpoint(
                        for: record.pane).id,
                ])
                return BrowserControlCodec.response(result: state)
            }

            guard let chatID = request["chatId"] as? String,
                  let record = self.chatRecord(withID: chatID),
                  let assistant = record.assistant
            else {
                return BrowserControlCodec.response(
                    error: "unknown_chat",
                    message: "chatId must identify an open Chat.")
            }
            switch operation {
            case "snapshot":
                guard let state = self.chatControlState(record) else {
                    return BrowserControlCodec.response(
                        error: "chat_unavailable",
                        message: "The Chat assistant is unavailable.")
                }
                return BrowserControlCodec.response(result: state)
            case "focus":
                self.restorePaneZoom(revealing: record.pane)
                (record.pane.window ?? record.ownerWindow)?
                    .makeFirstResponder(record.pane)
            case "close":
                guard let window = record.pane.window ?? record.ownerWindow,
                      self.closeUtilityPanel(record, in: window)
                else {
                    return BrowserControlCodec.response(
                        error: "close_failed",
                        message: "The Chat could not be closed.")
                }
                return BrowserControlCodec.response(result: [
                    "chatId": chatID,
                    "open": false,
                ])
            case "submit":
                guard let rawText = request["text"] as? String,
                      !rawText.trimmingCharacters(
                          in: .whitespacesAndNewlines).isEmpty
                else {
                    return BrowserControlCodec.response(
                        error: "missing_text",
                        message: "text is required.")
                }
                assistant.submitFromControl(
                    rawText,
                    model: "Auto",
                    effort: request["effort"] as? String ?? "Auto")
            case "cancel":
                assistant.cancelConversationWork()
            case "new_thread":
                assistant.startNewChat()
            case "select_thread":
                guard let threadID = request["threadId"] as? String,
                      assistant.selectThreadFromControl(threadID)
                else {
                    return BrowserControlCodec.response(
                        error: "unknown_thread",
                        message:
                            "threadId must identify a thread in this Chat.")
                }
            case "rename":
                guard let rawName = request["name"] as? String else {
                    return BrowserControlCodec.response(
                        error: "missing_name",
                        message: "name is required.")
                }
                let name = rawName.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                guard !name.isEmpty else {
                    return BrowserControlCodec.response(
                        error: "missing_name",
                        message: "name must not be empty.")
                }
                record.pane.paneHeader.title = String(name.prefix(80))
                self.updateCollaborationMembership(for: record.pane)
                self.appControl.broadcast([
                    "event": "chat-renamed",
                    "chatId": chatID,
                    "name": record.pane.paneHeader.title,
                ])
            case "set_workspace":
                guard let rawWorkspace = request["workspace"] as? String else {
                    return BrowserControlCodec.response(
                        error: "invalid_workspace",
                        message: "workspace is required.")
                }
                let workspace = URL(fileURLWithPath: rawWorkspace)
                    .resolvingSymlinksInPath().standardizedFileURL
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(
                    atPath: workspace.path,
                    isDirectory: &isDirectory),
                      isDirectory.boolValue
                else {
                    return BrowserControlCodec.response(
                        error: "invalid_workspace",
                        message:
                            "workspace must be an existing directory.")
                }
                assistant.setWorkspaceDirectory(workspace.path)
            default:
                return BrowserControlCodec.response(
                    error: "unknown_operation",
                    message: "Unknown Chat operation '\(operation)'.")
            }
            guard let state = self.chatControlState(record) else {
                return BrowserControlCodec.response(
                    error: "chat_unavailable",
                    message: "The Chat assistant is unavailable.")
            }
            return BrowserControlCodec.response(result: state)
        }
        return response ?? BrowserControlCodec.response(
            error: "main_thread_timeout",
            message: "Could not schedule Chat control.")
    }

    /// Compatibility adapter for the former Channel pane control route.
    /// Room data and mutations remain available, but visual lifecycle actions
    /// fail explicitly because Channel is no longer an AppKit pane type.
    private func handleChannelPanelControl(_ encoded: String) -> String {
        let request: [String: Any]
        switch BrowserControlCodec.decode(encoded) {
        case let .success(value):
            request = value
        case let .failure(error):
            return BrowserControlCodec.response(
                error: "invalid_request",
                message: error.localizedDescription)
        }
        guard request["v"] as? Int == 1 else {
            return BrowserControlCodec.response(
                error: "unsupported_version",
                message: "Channel room requests require version 1.")
        }
        let operation = request["op"] as? String ?? ""
        let snapshot = authoritativeCollaborationSnapshot()

        if ["open", "focus", "close", "select_thread"].contains(operation) {
            return BrowserControlCodec.response(
                error: "channel_panel_removed",
                message:
                    "The Channel pane has been removed. Use connector badges "
                    + "for room membership and Chat for conversation.")
        }

        if operation == "list" {
            let states = snapshot.channels.map {
                ChannelPanelProjection(channel: $0, selectedThreadID: nil)
                    .controlState(isOpen: false)
            }
            return BrowserControlCodec.response(result: ["channels": states])
        }

        guard let channelID = request["channelId"] as? String,
              !channelID.isEmpty
        else {
            return BrowserControlCodec.response(
                error: "missing_channel",
                message: "channelId is required.")
        }
        guard let channel = snapshot.channels.first(where: {
            $0.id == channelID
        }) else {
            return BrowserControlCodec.response(
                error: "unknown_channel",
                message: "No Channel has id \(channelID).")
        }

        let selectedThreadID = request["threadId"] as? String
        if let selectedThreadID,
           !channel.messages.contains(where: {
               $0.threadID == selectedThreadID
           })
        {
            return BrowserControlCodec.response(
                error: "unknown_thread",
                message: "No Channel thread has id \(selectedThreadID).")
        }

        if operation == "post_message" {
            guard let rawText = request["text"] as? String else {
                return BrowserControlCodec.response(
                    error: "missing_text",
                    message: "text is required.")
            }
            let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                return BrowserControlCodec.response(
                    error: "missing_text",
                    message: "text must not be empty.")
            }
            let messageID = UUID().uuidString.lowercased()
            let actor = CollaborationActor(
                id: "local-user:\(NSUserName())",
                kind: .human,
                displayName: NSFullUserName().isEmpty
                    ? NSUserName()
                    : NSFullUserName())
            let message = CollaborationMessage(
                id: messageID,
                threadID: selectedThreadID,
                authorID: actor.id,
                text: CollaborationMessage.boundedChannelText(text))
            let mutation = CollaborationControlRequest(
                op: .postMessage,
                actor: actor,
                idempotencyKey: "channel-room:\(messageID)",
                channelID: channelID,
                message: message)
            guard let encodedMutation = CollaborationControlCodec.encode(mutation)
            else {
                return BrowserControlCodec.response(
                    error: "encode_failed",
                    message: "Could not encode the Channel message.")
            }
            let response = handleCollaborationControl(encodedMutation)
            guard let committed = CollaborationControlCodec.snapshot(
                fromResponse: response),
                  let updated = committed.channels.first(where: {
                      $0.id == channelID
                  })
            else { return response }
            return BrowserControlCodec.response(result:
                ChannelPanelProjection(
                    channel: updated,
                    selectedThreadID: selectedThreadID)
                    .controlState(isOpen: false))
        }

        if operation == "assign_role" {
            guard let participantID = request["participantId"] as? String,
                  let rawRole = request["role"] as? String
            else {
                return BrowserControlCodec.response(
                    error: "missing_role",
                    message: "participantId and role are required.")
            }
            let role = rawRole.trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard !role.isEmpty else {
                return BrowserControlCodec.response(
                    error: "missing_role",
                    message: "role must not be empty.")
            }
            guard let participant = channel.participants.first(where: {
                $0.id == participantID
            }), let endpoint = channel.endpoints.first(where: {
                $0.participantID == participantID
            }) else {
                return BrowserControlCodec.response(
                    error: "unknown_participant",
                    message: "No connected participant has id \(participantID).")
            }
            let updatedParticipant = CollaborationParticipant(
                id: participant.id,
                displayName: participant.displayName,
                role: role,
                provider: participant.provider,
                modelID: participant.modelID,
                capabilities: participant.capabilities)
            let actor = CollaborationActor(
                id: "local-user:\(NSUserName())",
                kind: .human,
                displayName: NSFullUserName().isEmpty
                    ? NSUserName()
                    : NSFullUserName())
            let mutation = CollaborationControlRequest(
                op: .updateMembership,
                actor: actor,
                idempotencyKey:
                    "channel-role:\(participantID):\(UUID().uuidString)",
                channelID: channelID,
                endpoint: endpoint,
                participant: updatedParticipant)
            guard let encodedMutation = CollaborationControlCodec.encode(mutation)
            else {
                return BrowserControlCodec.response(
                    error: "encode_failed",
                    message: "Could not encode the role update.")
            }
            let response = handleCollaborationControl(encodedMutation)
            guard let committed = CollaborationControlCodec.snapshot(
                fromResponse: response),
                  let updated = committed.channels.first(where: {
                      $0.id == channelID
                  })
            else { return response }
            return BrowserControlCodec.response(result:
                ChannelPanelProjection(
                    channel: updated,
                    selectedThreadID: selectedThreadID)
                    .controlState(isOpen: false))
        }

        switch operation {
        case "snapshot":
            return BrowserControlCodec.response(result:
                ChannelPanelProjection(
                    channel: channel,
                    selectedThreadID: selectedThreadID)
                    .controlState(isOpen: false))
        default:
            return BrowserControlCodec.response(
                error: "unknown_operation",
                message: "Unknown Channel room operation '\(operation)'.")
        }
    }

    /// Execute the versioned semantic command contract used by grouped MCP
    /// tools and voice. The line protocol carries base64url JSON so arbitrary
    /// text never leaks into command tokenization.
    private func handleCanonicalAppCommand(_ encoded: String) -> String {
        let typedRequest: InfinittyCommandRequest
        do {
            typedRequest = try InfinittyCommandCodec.decodeRequestBase64URL(encoded)
        } catch {
            return canonicalCommandResponse(
                requestID: "invalid", revision: currentAppCommandRevision(),
                results: [], partial: false,
                error: canonicalError(
                    code: "INVALID_REQUEST", category: "validation",
                    message: error.localizedDescription,
                    remediation: "Send a valid base64url-encoded v1 command request."))
        }
        let request: [String: Any]
        do {
            let data = try InfinittyCommandCodec.encodeRequest(typedRequest)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { throw InfinittyCommandCodecError.invalidJSON("Expected a JSON object.") }
            request = object
        } catch {
            return canonicalCommandResponse(
                requestID: typedRequest.requestId,
                revision: currentAppCommandRevision(),
                results: [], partial: false,
                error: canonicalError(
                    code: "INVALID_REQUEST", category: "validation",
                    message: error.localizedDescription,
                    remediation: "Send a base64url-encoded v1 command request."))
        }

        let requestID = (request["requestId"] as? String).flatMap {
            $0.isEmpty ? nil : String($0.prefix(128))
        } ?? UUID().uuidString.lowercased()
        guard request["v"] as? Int == 1 else {
            return canonicalCommandResponse(
                requestID: requestID, revision: currentAppCommandRevision(),
                results: [], partial: false,
                error: canonicalError(
                    code: "UNSUPPORTED_VERSION", category: "validation",
                    message: "Infinitty app commands require v=1.",
                    remediation: "Set v to 1 and retry."))
        }
        guard let actions = request["actions"] as? [[String: Any]],
              !actions.isEmpty, actions.count <= 32 else {
            return canonicalCommandResponse(
                requestID: requestID, revision: currentAppCommandRevision(),
                results: [], partial: false,
                error: canonicalError(
                    code: "INVALID_ACTIONS", category: "validation",
                    message: "actions must contain between 1 and 32 command steps.",
                    remediation: "Provide at least one action and split larger batches."))
        }

        let fingerprint = canonicalFingerprint(request)
        var reservedIdempotencyKey: String?
        if let idempotencyKey = request["idempotencyKey"] as? String,
           !idempotencyKey.isEmpty {
            appCommandStateLock.lock()
            let cached = appCommandReplays[idempotencyKey]
            let inFlightFingerprint = appCommandInFlight[idempotencyKey]
            if cached == nil && inFlightFingerprint == nil {
                appCommandInFlight[idempotencyKey] = fingerprint
                reservedIdempotencyKey = idempotencyKey
            }
            appCommandStateLock.unlock()
            if let cached {
                guard cached.fingerprint == fingerprint else {
                    return canonicalCommandResponse(
                        requestID: requestID,
                        revision: currentAppCommandRevision(),
                        results: [], partial: false,
                        error: canonicalError(
                            code: "IDEMPOTENCY_CONFLICT", category: "conflict",
                            message: "That idempotency key was already used for different input.",
                            remediation: "Reuse the original payload or choose a new idempotency key."))
                }
                return canonicalResponseMarkingReplay(cached.response)
            }
            if let inFlightFingerprint {
                return canonicalCommandResponse(
                    requestID: requestID,
                    revision: currentAppCommandRevision(),
                    results: [], partial: false,
                    error: canonicalError(
                        code: inFlightFingerprint == fingerprint
                            ? "IDEMPOTENCY_IN_FLIGHT" : "IDEMPOTENCY_CONFLICT",
                        category: "conflict",
                        message: inFlightFingerprint == fingerprint
                            ? "That idempotent command is already executing."
                            : "That idempotency key is executing with different input.",
                        remediation: "Wait for the in-flight request to finish, then retry."))
            }
        }
        defer {
            if let reservedIdempotencyKey {
                appCommandStateLock.lock()
                appCommandInFlight.removeValue(forKey: reservedIdempotencyKey)
                appCommandStateLock.unlock()
            }
        }

        if let preconditions = request["preconditions"] as? [String: Any] {
            if let expectedInstance = preconditions["instanceId"] as? String,
               expectedInstance != collaborationInstanceID {
                return canonicalCommandResponse(
                    requestID: requestID, revision: currentAppCommandRevision(),
                    results: [], partial: false,
                    error: canonicalError(
                        code: "INSTANCE_MISMATCH", category: "precondition",
                        message: "The command targets another Infinitty instance.",
                        remediation: "Refresh infinitty_inspect and use this instance id."))
            }
            if let number = preconditions["stateRevision"] as? NSNumber,
               number.uint64Value != currentAppCommandRevision() {
                return canonicalCommandResponse(
                    requestID: requestID, revision: currentAppCommandRevision(),
                    results: [], partial: false,
                    error: canonicalError(
                        code: "STALE_STATE", category: "precondition",
                        message: "Infinitty state changed after the caller inspected it.",
                        remediation: "Inspect current state and retry with the new revision."))
            }
            if let expectedPane = preconditions["focusedPaneId"] as? String {
                let actualPane = onMain { self.canonicalFocusedPaneID() }
                if actualPane != expectedPane {
                    return canonicalCommandResponse(
                        requestID: requestID, revision: currentAppCommandRevision(),
                        results: [], partial: false,
                        error: canonicalError(
                            code: "FOCUS_MISMATCH", category: "precondition",
                            message: "The focused pane no longer matches the inspected pane.",
                            remediation: "Inspect pane state and retry with the current focused pane id."))
                }
            }
            if let expectedURL = preconditions["currentURL"] as? String {
                let actualURL = onMain { self.canonicalFocusedBrowserURL() }
                if actualURL != expectedURL {
                    return canonicalCommandResponse(
                        requestID: requestID, revision: currentAppCommandRevision(),
                        results: [], partial: false,
                        error: canonicalError(
                            code: "URL_MISMATCH", category: "precondition",
                            message: "The focused browser URL no longer matches the inspected URL.",
                            remediation: "Inspect browser state and retry with the current URL."))
                }
            }
            if let revisions = preconditions["resourceRevisions"] as? [String: Any] {
                let current = currentAppCommandRevision()
                for resourceID in revisions.keys {
                    guard onMain({ self.canonicalResourceExists(resourceID) }) == true else {
                        return canonicalCommandResponse(
                            requestID: requestID, revision: current,
                            results: [], partial: false,
                            error: canonicalError(
                                code: "STALE_RESOURCE", category: "precondition",
                                message: "Resource \(resourceID) is missing.",
                                remediation: "Inspect the resource and retry."))
                    }
                }
            }
        }

        let continueOnError = typedRequest.execution?.failureMode == .continue
        let dryRun = typedRequest.execution?.dryRun == true
        if !dryRun {
            let approvalBoundary = actions.lazy.compactMap { action -> String? in
                let operation = (action["op"] as? String ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                var arguments = action["arguments"] as? [String: Any] ?? [:]
                for (key, value) in action
                where !["id", "op", "arguments"].contains(key) {
                    arguments[key] = value
                }
                if operation == "system.settings_set",
                   self.canonicalSensitiveSettingKeys(in: arguments).isEmpty == false {
                    return "\(operation) changes authorization policy and requires a trusted user in Settings."
                }
                if InfinittyCommandOperationCatalog.operation(named: operation)?
                    .effects.requiresApproval == true,
                   ProviderPermissionPolicy.mode.automaticDecision == nil {
                    return "\(operation) requires explicit user approval."
                }
                return nil
            }.first
            if let approvalBoundary {
                return canonicalCommandResponse(
                    requestID: requestID, revision: currentAppCommandRevision(),
                    results: [], partial: false,
                    error: canonicalError(
                        code: "APPROVAL_REQUIRED", category: "permission",
                        message: approvalBoundary,
                        remediation: "Approve the action through a trusted Infinitty user interface, then retry."))
            }
        }
        var results: [[String: Any]] = []
        var topError: [String: Any]?
        var changed = false
        for (index, action) in actions.enumerated() {
            let stepID = (action["id"] as? String).flatMap {
                $0.isEmpty ? nil : String($0.prefix(128))
            } ?? "step-\(index + 1)"
            let operation = (action["op"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            var arguments = action["arguments"] as? [String: Any] ?? [:]
            for (key, value) in action
            where !["id", "op", "arguments"].contains(key) {
                arguments[key] = value
            }
            let execution: CanonicalActionExecution
            if dryRun {
                execution = validateCanonicalAction(
                    operation: operation, arguments: arguments)
            } else {
                execution = executeCanonicalAction(
                    operation: operation, arguments: arguments)
            }
            changed = changed || execution.changed
            if let error = execution.error {
                results.append([
                    "id": stepID, "status": "failed",
                    "error": error,
                ])
                topError = error
                if !continueOnError { break }
            } else {
                results.append([
                    "id": stepID, "status": "succeeded",
                    "data": execution.value ?? NSNull(),
                ])
            }
        }

        let revision = changed ? advanceAppCommandRevision() : currentAppCommandRevision()
        let partial = results.count < actions.count || (
            topError != nil && results.contains { $0["status"] as? String == "succeeded" })
        let response = canonicalCommandResponse(
            requestID: requestID, revision: revision, results: results,
            partial: partial, error: topError)
        if let idempotencyKey = request["idempotencyKey"] as? String,
           !idempotencyKey.isEmpty,
           topError?["code"] as? String != "APPROVAL_REQUIRED" {
            cacheCanonicalResponse(
                response, fingerprint: fingerprint, key: idempotencyKey)
        }
        return response
    }

    private typealias CanonicalActionExecution = (
        value: Any?, error: [String: Any]?, changed: Bool)

    private func executeCanonicalAction(
        operation: String, arguments: [String: Any]
    ) -> CanonicalActionExecution {
        func requiredHandle(_ keys: [String]) -> String? {
            for key in keys {
                if let value = arguments[key] as? String, !value.isEmpty { return value }
                if let value = arguments[key] as? Int { return String(value) }
            }
            return nil
        }
        func legacy(_ command: String, changed: Bool) -> CanonicalActionExecution {
            canonicalLegacyExecution(handleAppRequest(command), changed: changed)
        }
        func missing(_ field: String) -> CanonicalActionExecution {
            (nil, canonicalError(
                code: "MISSING_FIELD", category: "validation",
                message: "\(field) is required for \(operation).", field: field,
                remediation: "Inspect current state and pass its stable identifier."), false)
        }

        if let reason = canonicalUnavailableOperationReasons[operation] {
            return (nil, canonicalError(
                code: "OPERATION_UNAVAILABLE", category: "state",
                message: reason, field: "op",
                remediation: "Use an advertised capability or the visible UI control."), false)
        }

        switch operation {
        case "app.capabilities", "capabilities.list":
            return (canonicalCapabilitySnapshot(), nil, false)
        case "app.snapshot", "pane.list":
            return legacy("list", changed: false)
        case "window.list":
            return (onMain { self.canonicalWindowSnapshot() } ?? [], nil, false)
        case "tab.list":
            return (onMain { self.canonicalTabSnapshot() } ?? [], nil, false)
        case "window.focus":
            guard let windowID = requiredHandle(["windowId", "window"]) else {
                return missing("windowId")
            }
            return onMain { () -> CanonicalActionExecution in
                guard let member = self.canonicalWindow(withID: windowID) else {
                    return self.canonicalResourceNotFound("window", id: windowID)
                }
                let selected = self.selectedTabWindow(for: member)
                let changed = NSApp.keyWindow !== selected || !selected.isVisible
                self.selectTabWindow(selected, from: member)
                selected.makeKeyAndOrderFront(nil)
                self.updateRendererVisibility(in: selected)
                return (["windowId": windowID, "focused": true], nil, changed)
            } ?? (nil, canonicalTimeoutError(), false)
        case "window.minimize":
            guard let windowID = requiredHandle(["windowId", "window"]) else {
                return missing("windowId")
            }
            guard let requested = arguments["minimized"] as? Bool else {
                return missing("minimized")
            }
            return onMain { () -> CanonicalActionExecution in
                guard let member = self.canonicalWindow(withID: windowID) else {
                    return self.canonicalResourceNotFound("window", id: windowID)
                }
                let selected = self.selectedTabWindow(for: member)
                let changed = selected.isMiniaturized != requested
                if changed {
                    requested ? selected.miniaturize(nil) : selected.deminiaturize(nil)
                }
                return (["windowId": windowID, "minimized": requested], nil, changed)
            } ?? (nil, canonicalTimeoutError(), false)
        case "window.geometry", "window.geometry_set":
            guard let windowID = requiredHandle(["windowId", "window"]) else {
                return missing("windowId")
            }
            guard let requestedFrame = canonicalRequestedFrame(arguments) else {
                return (nil, canonicalError(
                    code: "INVALID_FRAME", category: "validation",
                    message: "frame must contain finite x, y, width, and height values; width and height must be positive.",
                    field: "frame"), false)
            }
            return onMain { () -> CanonicalActionExecution in
                guard let member = self.canonicalWindow(withID: windowID) else {
                    return self.canonicalResourceNotFound("window", id: windowID)
                }
                let window = self.selectedTabWindow(for: member)
                let changed = !NSEqualRects(window.frame, requestedFrame)
                if changed { window.setFrame(requestedFrame, display: true) }
                return ([
                    "windowId": windowID,
                    "frame": self.canonicalFrame(window.frame),
                ], nil, changed)
            } ?? (nil, canonicalTimeoutError(), false)
        case "window.close":
            guard let windowID = requiredHandle(["windowId", "window"]) else {
                return missing("windowId")
            }
            return onMain { () -> CanonicalActionExecution in
                guard let member = self.canonicalWindow(withID: windowID) else {
                    return self.canonicalResourceNotFound("window", id: windowID)
                }
                let tabs = self.tabWindows(for: member)
                tabs.forEach { $0.performClose(nil) }
                let remaining = tabs.filter(\.isVisible).count
                guard remaining == 0 else {
                    return (nil, self.canonicalError(
                        code: "CLOSE_VETOED", category: "permission",
                        message: "The window close was not approved.",
                        remediation: "Approve the running-process close prompt and retry."), false)
                }
                return (["windowId": windowID, "closed": true], nil, true)
            } ?? (nil, canonicalTimeoutError(), false)
        case "tab.select":
            guard let tabID = requiredHandle(["tabId", "tab"]) else {
                return missing("tabId")
            }
            return onMain { () -> CanonicalActionExecution in
                guard let tab = self.canonicalTab(withID: tabID) else {
                    return self.canonicalResourceNotFound("tab", id: tabID)
                }
                let changed = self.selectedTabWindow(for: tab) !== tab
                    || NSApp.keyWindow !== tab
                self.selectTabWindow(tab, from: tab)
                tab.makeKeyAndOrderFront(nil)
                self.updateRendererVisibility(in: tab)
                return (self.canonicalTabDescriptor(tab, selected: true), nil, changed)
            } ?? (nil, canonicalTimeoutError(), false)
        case "tab.rename":
            guard let tabID = requiredHandle(["tabId", "tab"]) else {
                return missing("tabId")
            }
            guard let rawTitle = arguments["title"] as? String else {
                return missing("title")
            }
            let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else {
                return (nil, canonicalError(
                    code: "INVALID_TITLE", category: "validation",
                    message: "title must not be empty.", field: "title"), false)
            }
            return onMain { () -> CanonicalActionExecution in
                guard let tab = self.canonicalTab(withID: tabID) else {
                    return self.canonicalResourceNotFound("tab", id: tabID)
                }
                let changed = self.titleOverrides[ObjectIdentifier(tab)] != title
                if changed {
                    self.titleOverrides[ObjectIdentifier(tab)] = title
                    self.updateTitle(for: tab)
                    self.refreshTabStrips(in: tab)
                }
                return (self.canonicalTabDescriptor(
                    tab, selected: self.selectedTabWindow(for: tab) === tab), nil, changed)
            } ?? (nil, canonicalTimeoutError(), false)
        case "tab.pin", "tab.unpin":
            guard let tabID = requiredHandle(["tabId", "tab"]) else {
                return missing("tabId")
            }
            let requested = operation == "tab.pin"
            return onMain { () -> CanonicalActionExecution in
                guard let tab = self.canonicalTab(withID: tabID) else {
                    return self.canonicalResourceNotFound("tab", id: tabID)
                }
                let key = ObjectIdentifier(tab)
                let current = self.tabPins[key] != nil
                if current != requested {
                    if requested {
                        self.tabPins[key] = TerminalTabStripView.Pin(
                            icon: "pin.fill",
                            color: self.tabTints[key] ?? CodePalette.paneFocusAccent)
                    } else {
                        self.tabPins.removeValue(forKey: key)
                    }
                    self.refreshTabStrips(in: tab)
                }
                return (["tabId": tabID, "pinned": requested], nil,
                        current != requested)
            } ?? (nil, canonicalTimeoutError(), false)
        case "tab.close":
            guard let tabID = requiredHandle(["tabId", "tab"]) else {
                return missing("tabId")
            }
            return onMain { () -> CanonicalActionExecution in
                guard let tab = self.canonicalTab(withID: tabID) else {
                    return self.canonicalResourceNotFound("tab", id: tabID)
                }
                tab.performClose(nil)
                guard !tab.isVisible else {
                    return (nil, self.canonicalError(
                        code: "CLOSE_VETOED", category: "permission",
                        message: "The tab close was not approved."), false)
                }
                return (["tabId": tabID, "closed": true], nil, true)
            } ?? (nil, canonicalTimeoutError(), false)
        case "pane.focus":
            guard let paneID = requiredHandle(["paneId", "pane"]) else {
                return missing("paneId")
            }
            return onMain { () -> CanonicalActionExecution in
                guard let pane = self.controlPane(withHandle: paneID),
                      let window = pane.window else {
                    return self.canonicalResourceNotFound("pane", id: paneID)
                }
                let changed = window.firstResponder !== pane || NSApp.keyWindow !== window
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(pane)
                self.updatePaneSelection(in: window, focused: pane)
                return (["paneId": paneID, "focused": true], nil, changed)
            } ?? (nil, canonicalTimeoutError(), false)
        case "pane.close":
            guard let paneID = requiredHandle(["paneId", "pane"]) else {
                return missing("paneId")
            }
            return onMain { () -> CanonicalActionExecution in
                guard let pane = self.controlPane(withHandle: paneID),
                      let window = pane.window else {
                    return self.canonicalResourceNotFound("pane", id: paneID)
                }
                if let session = self.sessions.first(where: { $0.view === pane }) {
                    session.terminate()
                } else if let utility = pane as? UtilityPaneView,
                          let record = self.utilityRecord(forPane: utility) {
                    self.closeUtilityPanel(record, in: window)
                } else {
                    return (nil, self.canonicalError(
                        code: "CLOSE_UNSUPPORTED", category: "state",
                        message: "This pane cannot be closed independently."), false)
                }
                return (["paneId": paneID, "closeRequested": true], nil, true)
            } ?? (nil, canonicalTimeoutError(), false)
        case "pane.split":
            guard let pane = requiredHandle(["paneId", "pane"]) else {
                return missing("paneId")
            }
            let direction = arguments["direction"] as? String ?? "right"
            guard ["right", "left", "down", "up"].contains(direction) else {
                return (nil, canonicalError(
                    code: "INVALID_DIRECTION", category: "validation",
                    message: "direction must be right, left, down, or up.",
                    field: "direction"), false)
            }
            return legacy("split \(pane) \(direction)", changed: true)
        case "pane.rename":
            guard let paneID = requiredHandle(["paneId", "pane"]) else {
                return missing("paneId")
            }
            guard let rawTitle = arguments["title"] as? String else {
                return missing("title")
            }
            let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else {
                return (nil, canonicalError(
                    code: "INVALID_TITLE", category: "validation",
                    message: "title must not be empty.", field: "title"), false)
            }
            return onMain { () -> CanonicalActionExecution in
                guard let pane = self.controlPane(withHandle: paneID) else {
                    return self.canonicalResourceNotFound("pane", id: paneID)
                }
                guard let session = self.sessions.first(where: { $0.view === pane }) else {
                    return (nil, self.canonicalError(
                        code: "RENAME_UNSUPPORTED", category: "state",
                        message: "Only terminal panes currently support custom names."), false)
                }
                let changed = session.paneTitleOverride != title
                if changed {
                    session.paneTitleOverride = title
                    session.view.paneTitle = self.paneHeaderTitle(for: session)
                    self.updateCollaborationMembership(for: session.view)
                }
                return (["paneId": paneID, "title": title], nil, changed)
            } ?? (nil, canonicalTimeoutError(), false)
        case "pane.open", "pane.create":
            return canonicalOpenPane(arguments)
        case "pane.zoom", "pane.zoom_set":
            guard let paneID = requiredHandle(["paneId", "pane"]) else {
                return missing("paneId")
            }
            let outcome = onMain { () -> CanonicalActionExecution in
                guard let pane = self.controlPane(withHandle: paneID),
                      let window = pane.window,
                      let root = self.terminalRoot(of: window, containing: pane)
                else {
                    return (nil, self.canonicalError(
                        code: "PANE_NOT_FOUND", category: "not_found",
                        message: "No pane has id \(paneID).",
                        remediation: "Call pane.list and retry with a live id."), false)
                }
                let isZoomed = self.paneZoomStates[ObjectIdentifier(root)] != nil
                guard let requested = arguments["zoomed"] as? Bool else {
                    return self.missingCanonicalField(
                        "zoomed", operation: operation)
                }
                if requested != isZoomed { self.togglePaneZoom(for: pane) }
                let actual = self.paneZoomStates[ObjectIdentifier(root)] != nil
                guard actual == requested else {
                    return (nil, self.canonicalError(
                        code: "ZOOM_UNAVAILABLE", category: "state",
                        message: "The pane cannot enter the requested zoom state.",
                        remediation: "Zoom requires a pane in a multi-pane layout."), false)
                }
                return (["paneId": paneID, "zoomed": actual], nil, actual != isZoomed)
            }
            return outcome ?? (nil, canonicalTimeoutError(), false)
        case "pane.move":
            guard let paneID = requiredHandle(["paneId", "pane"]) else {
                return missing("paneId")
            }
            guard let targetID = requiredHandle(["relativeTo", "targetPaneId"]) else {
                return missing("relativeTo")
            }
            let zoneName = (arguments["zone"] as? String ?? "right").lowercased()
            let zone: PaneDropZone?
            switch zoneName {
            case "left": zone = .left
            case "right": zone = .right
            case "top", "up": zone = .top
            case "bottom", "down": zone = .bottom
            case "center", "swap": zone = .center
            default: zone = nil
            }
            guard let zone else {
                return (nil, canonicalError(
                    code: "INVALID_ZONE", category: "validation",
                    message: "zone must be left, right, top, bottom, or center.",
                    field: "zone"), false)
            }
            let moved = onMain { () -> Bool in
                guard let source = self.controlPane(withHandle: paneID),
                      let target = self.controlPane(withHandle: targetID),
                      source.window === target.window else { return false }
                return self.movePaneView(source, relativeTo: target, zone: zone)
            }
            return moved == true
                ? (["paneId": paneID, "relativeTo": targetID, "zone": zoneName], nil, true)
                : (nil, canonicalError(
                    code: "MOVE_FAILED", category: "state",
                    message: "Both panes must exist in the same layout.",
                    remediation: "Inspect pane ids and choose panes in the same tab."), false)
        case "pane.resize":
            guard let paneID = requiredHandle(["paneId", "pane"]) else {
                return missing("paneId")
            }
            guard let ratio = (arguments["ratio"] as? NSNumber)?.doubleValue,
                  ratio >= 0.1, ratio <= 0.9 else {
                return (nil, canonicalError(
                    code: "INVALID_RATIO", category: "validation",
                    message: "ratio must be between 0.1 and 0.9.", field: "ratio"), false)
            }
            let resized = onMain { () -> (Bool, Bool) in
                guard let pane = self.controlPane(withHandle: paneID),
                      let split = pane.superview as? NSSplitView,
                      let index = split.arrangedSubviews.firstIndex(where: { $0 === pane }),
                      split.arrangedSubviews.count == 2 else { return (false, false) }
                split.layoutSubtreeIfNeeded()
                let length = split.isVertical ? split.bounds.width : split.bounds.height
                guard length > 0 else { return (false, false) }
                let currentPosition = split.isVertical
                    ? split.arrangedSubviews[0].frame.width
                    : split.arrangedSubviews[0].frame.height
                let requestedPosition = index == 0
                    ? length * ratio : length * (1 - ratio)
                let changed = abs(currentPosition - requestedPosition) > 0.5
                if !changed { return (true, false) }
                split.setPosition(
                    requestedPosition,
                    ofDividerAt: 0)
                return (true, true)
            }
            return resized?.0 == true
                ? (["paneId": paneID, "ratio": ratio], nil, resized?.1 == true)
                : (nil, canonicalError(
                    code: "RESIZE_FAILED", category: "state",
                    message: "The pane is not in a resizable two-pane split."), false)
        case "window.open", "window.create":
            let cwd = (arguments["cwd"] as? String)?.nilIfBlank
            return onMain { () -> CanonicalActionExecution in
                let session = self.openWindow(cwd: cwd)
                guard let window = session.view.window else {
                    return (nil, self.canonicalError(
                        code: "WINDOW_CREATE_FAILED", category: "state",
                        message: "The terminal window was created without a live AppKit window."), false)
                }
                return (self.canonicalWindowDescriptor(for: window), nil, true)
            } ?? (nil, canonicalTimeoutError(), false)
        case "tab.open", "tab.create":
            let cwd = (arguments["cwd"] as? String)?.nilIfBlank
            let requestedWindowID = requiredHandle(["windowId", "window"])
            return onMain { () -> CanonicalActionExecution in
                let host: NSWindow?
                if let requestedWindowID {
                    guard let resolved = self.canonicalWindow(withID: requestedWindowID) else {
                        return self.canonicalResourceNotFound(
                            "window", id: requestedWindowID)
                    }
                    host = resolved
                } else {
                    host = self.standardKeyWindow()
                        ?? NSApp.windows.first(where: {
                            $0.tabbingIdentifier == "infinitty"
                                && $0 !== self.quickTerminal.window
                        })
                }
                guard let host, self.canUseNativeWindowTabs else {
                    let session = self.openWindow(cwd: cwd)
                    guard let window = session.view.window else {
                        return (nil, self.canonicalError(
                            code: "TAB_CREATE_FAILED", category: "state",
                            message: "The terminal tab could not be created."), false)
                    }
                    return (self.canonicalTabDescriptor(window, selected: true), nil, true)
                }
                let (window, session) = self.makeTerminalWindow(cwd: cwd)
                host.addTabbedWindow(window, ordered: .above)
                self.recordPaneLedgerNote(
                    in: window, reason: "tab-joined", origin: "canonical-tab-create")
                window.makeKeyAndOrderFront(nil)
                session.launch()
                self.updateRendererVisibility(in: host)
                self.refreshTabStrips(in: window)
                return (self.canonicalTabDescriptor(window, selected: true), nil, true)
            } ?? (nil, canonicalTimeoutError(), false)
        case "terminal.run":
            guard let pane = requiredHandle(["paneId", "pane"]) else {
                return missing("paneId")
            }
            guard let command = arguments["command"] as? String, !command.isEmpty else {
                return missing("command")
            }
            return legacy("run \(pane) \(command)", changed: true)
        case "terminal.send":
            guard let pane = requiredHandle(["paneId", "pane"]) else {
                return missing("paneId")
            }
            guard let text = arguments["text"] as? String else { return missing("text") }
            let submit = arguments["submit"] as? Bool ?? true
            return legacy("\(submit ? "send-line" : "send") \(pane) \(text)", changed: true)
        case "terminal.cancel":
            guard let paneID = requiredHandle(["paneId", "pane"]) else {
                return missing("paneId")
            }
            return onMain { () -> CanonicalActionExecution in
                guard let session = self.canonicalTerminalSession(withHandle: paneID) else {
                    return self.canonicalResourceNotFound("terminal pane", id: paneID)
                }
                guard let queue = self.runQueues[session.id], !queue.isEmpty else {
                    return (["paneId": paneID, "cancelled": false], nil, false)
                }
                let count = queue.count
                queue.cancelAll()
                self.runQueues.removeValue(forKey: session.id)
                session.pty.write([0x03])
                return (["paneId": paneID, "cancelled": true, "count": count], nil, true)
            } ?? (nil, canonicalTimeoutError(), false)
        case "terminal.reset":
            guard let paneID = requiredHandle(["paneId", "pane"]) else {
                return missing("paneId")
            }
            return onMain { () -> CanonicalActionExecution in
                guard let session = self.canonicalTerminalSession(withHandle: paneID) else {
                    return self.canonicalResourceNotFound("terminal pane", id: paneID)
                }
                session.view.resetTerminal(nil)
                return (["paneId": paneID, "reset": true], nil, true)
            } ?? (nil, canonicalTimeoutError(), false)
        case "terminal.screen", "terminal.capture":
            guard let pane = requiredHandle(["paneId", "pane"]) else {
                return missing("paneId")
            }
            return legacy("screen \(pane)", changed: false)
        case "terminal.history":
            guard let pane = requiredHandle(["paneId", "pane"]) else {
                return missing("paneId")
            }
            let lines = arguments["lines"] as? Int ?? 100
            guard (1...10_000).contains(lines) else {
                return (nil, canonicalError(
                    code: "INVALID_LINES", category: "validation",
                    message: "lines must be between 1 and 10000.", field: "lines"), false)
            }
            return legacy("history \(pane) \(lines)", changed: false)
        case "terminal.last_output":
            guard let pane = requiredHandle(["paneId", "pane"]) else {
                return missing("paneId")
            }
            return legacy("last-output \(pane)", changed: false)
        case "terminal.last_command":
            guard let pane = requiredHandle(["paneId", "pane"]) else {
                return missing("paneId")
            }
            return legacy("last-command \(pane)", changed: false)
        case "terminal.exit_code":
            guard let pane = requiredHandle(["paneId", "pane"]) else {
                return missing("paneId")
            }
            return legacy("exit-code \(pane)", changed: false)
        case "browser.list", "browser.snapshot", "browser.screenshot",
             "browser.open", "browser.navigate", "browser.click", "browser.type",
             "browser.press", "browser.scroll":
            let browserOperation: String
            switch operation {
            case "browser.list": browserOperation = "list"
            case "browser.snapshot": browserOperation = "snapshot"
            case "browser.screenshot": browserOperation = "screenshot"
            default: browserOperation = String(operation.dropFirst("browser.".count))
            }
            return canonicalControllerExecution(
                canonicalControllerRequest(
                    arguments, operation: browserOperation,
                    handler: handleBrowserControl),
                changed: !["browser.list", "browser.snapshot", "browser.screenshot"]
                    .contains(operation))
        case "chat.list", "chat.snapshot", "chat.create", "chat.submit",
             "chat.new_thread", "chat.focus", "chat.close", "chat.cancel",
             "chat.select_thread", "chat.rename", "chat.workspace_set":
            let chatOperation: String
            switch operation {
            case "chat.list": chatOperation = "list"
            case "chat.snapshot": chatOperation = "snapshot"
            case "chat.workspace_set": chatOperation = "set_workspace"
            default: chatOperation = String(operation.dropFirst("chat.".count))
            }
            return canonicalControllerExecution(
                canonicalControllerRequest(
                    arguments, operation: chatOperation,
                    handler: handleChatControl),
                changed: !["chat.list", "chat.snapshot"].contains(operation))
        case "chat.todos_get", "chat.todos_set", "chat.todo_update":
            let explicitChatID = requiredHandle(["chatId", "chat"])
            let scopeID = requiredHandle(["_assistantScopeId"])
            let explicitThreadID = requiredHandle(["threadId", "thread"])
            let scopedThreadID = scopeID.flatMap {
                $0.split(separator: "#", maxSplits: 1).first.map(String.init)
            }
            let threadID = explicitThreadID ?? scopedThreadID
            return onMain { () -> CanonicalActionExecution in
                let record: UtilityPanelRecord?
                if let explicitChatID {
                    record = self.chatRecord(withID: explicitChatID)
                } else {
                    record = scopeID.flatMap(self.chatRecord(withAssistantScopeID:))
                }
                guard let record, let assistant = record.assistant else {
                    if let explicitChatID {
                        return self.canonicalResourceNotFound("chat", id: explicitChatID)
                    }
                    return (nil, self.canonicalError(
                        code: "CHAT_SCOPE_NOT_FOUND", category: "state",
                        message: "The calling agent is not bound to a live Chat.",
                        field: "chatId",
                        remediation: "Run this from an Infinitty Chat or pass chatId explicitly."), false)
                }

                switch operation {
                case "chat.todos_get":
                    guard let todos = assistant.todosFromControl(threadID: threadID) else {
                        return self.canonicalResourceNotFound(
                            "chat thread", id: threadID ?? "active")
                    }
                    return (self.chatTodoState(record, threadID: threadID, todos: todos), nil, false)

                case "chat.todos_set":
                    guard let rawTodos = arguments["todos"] as? [[String: Any]] else {
                        return (nil, self.canonicalError(
                            code: "INVALID_TODOS", category: "validation",
                            message: "todos must be an array of todo objects.",
                            field: "todos"), false)
                    }
                    var todos: [ChatTodo] = []
                    todos.reserveCapacity(rawTodos.count)
                    for (index, rawTodo) in rawTodos.enumerated() {
                        guard let content = rawTodo["content"] as? String,
                              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                              let rawStatus = rawTodo["status"] as? String,
                              let status = ChatTodo.Status(canonicalValue: rawStatus) else {
                            return (nil, self.canonicalError(
                                code: "INVALID_TODO", category: "validation",
                                message: "Todo \(index) requires non-empty content and status pending, in_progress, or completed.",
                                field: "todos"), false)
                        }
                        todos.append(ChatTodo(
                            id: rawTodo["id"] as? String ?? "",
                            text: content,
                            status: status,
                            assignee: rawTodo["assignee"] as? String))
                    }
                    let previous = assistant.todosFromControl(threadID: threadID) ?? []
                    guard let saved = assistant.replaceTodosFromControl(
                        todos, threadID: threadID) else {
                        return self.canonicalResourceNotFound(
                            "chat thread", id: threadID ?? "active")
                    }
                    return (
                        self.chatTodoState(record, threadID: threadID, todos: saved),
                        nil, saved != previous)

                default:
                    guard let rawStatus = arguments["status"] as? String,
                          let status = ChatTodo.Status(canonicalValue: rawStatus) else {
                        return (nil, self.canonicalError(
                            code: "INVALID_TODO_STATUS", category: "validation",
                            message: "status must be pending, in_progress, or completed.",
                            field: "status"), false)
                    }
                    let update = assistant.updateTodosFromControl(
                        threadID: threadID,
                        todoID: arguments["todoId"] as? String,
                        content: arguments["content"] as? String,
                        index: arguments["index"] as? Int,
                        all: arguments["all"] as? Bool == true,
                        status: status)
                    guard let update else {
                        return self.canonicalResourceNotFound(
                            "chat thread", id: threadID ?? "active")
                    }
                    let hasSelector = arguments["all"] as? Bool == true
                        || arguments["todoId"] != nil
                        || arguments["content"] != nil
                        || arguments["index"] != nil
                    guard hasSelector else {
                        return (nil, self.canonicalError(
                            code: "MISSING_TODO_SELECTOR", category: "validation",
                            message: "todoId, content, index, or all:true is required.",
                            field: "todoId"), false)
                    }
                    if !update.matched, arguments["all"] as? Bool != true {
                        return (nil, self.canonicalError(
                            code: "TODO_NOT_FOUND", category: "state",
                            message: "No visible Chat todo matched the selector.",
                            remediation: "Read chat.todos_get and retry with a current id, content, or index."), false)
                    }
                    return (
                        self.chatTodoState(record, threadID: threadID, todos: update.todos),
                        nil, update.changed)
                }
            } ?? (nil, canonicalTimeoutError(), false)
        case "chat.model_set", "chat.effort_set":
            guard let chatID = requiredHandle(["chatId", "chat"]) else {
                return missing("chatId")
            }
            let field = operation == "chat.effort_set" ? "effort" : "model"
            guard let value = arguments[field] as? String, !value.isEmpty else {
                return missing(field)
            }
            return onMain { () -> CanonicalActionExecution in
                guard let record = self.chatRecord(withID: chatID),
                      let controller = record.controller else {
                    return self.canonicalResourceNotFound("chat", id: chatID)
                }
                let changed: Bool
                if operation == "chat.effort_set" {
                    changed = controller.setChatEffort(value)
                } else {
                    changed = controller.setChatModel(value)
                }
                guard changed else {
                    return (nil, self.canonicalError(
                        code: "CHAT_OPTION_NOT_FOUND", category: "validation",
                        message: "No Chat \(field) matches \(value).", field: field), false)
                }
                record.configuredModel = operation == "chat.model_set"
                    ? value : record.configuredModel
                return (self.chatControlState(record), nil, true)
            } ?? (nil, canonicalTimeoutError(), false)
        case "channel.snapshot", "channel.context", "channel.register",
             "channel.unregister", "channel.link", "channel.role_assign",
             "channel.post", "channel.propose", "channel.apply",
             "channel.audit_export", "channel.audit_query", "channel.audit_verify":
            return canonicalChannelExecution(operation: operation, arguments: arguments)
        case "workspace.snapshot":
            return onMain {
                self.canonicalWorkspaceSnapshot(arguments)
            } ?? (nil, canonicalTimeoutError(), false)
        case "workspace.todos_get":
            guard let paneID = requiredHandle(["paneId", "pane"]) else {
                return missing("paneId")
            }
            guard let session = onMain({ self.canonicalTerminalSession(withHandle: paneID) })
                    ?? nil else {
                return canonicalResourceNotFound("terminal pane", id: paneID)
            }
            return canonicalLegacyExecution(
                handleAppRequest("todos \(session.id)"), changed: false)
        case "workspace.todos_set":
            guard let paneID = requiredHandle(["paneId", "pane"]) else {
                return missing("paneId")
            }
            guard let todos = arguments["todos"],
                  JSONSerialization.isValidJSONObject(todos),
                  let data = try? JSONSerialization.data(withJSONObject: todos),
                  let json = String(data: data, encoding: .utf8) else {
                return missing("todos")
            }
            guard let session = onMain({ self.canonicalTerminalSession(withHandle: paneID) })
                    ?? nil else {
                return canonicalResourceNotFound("terminal pane", id: paneID)
            }
            return canonicalLegacyExecution(
                handleAppRequest("todos \(session.id) \(json)"), changed: true)
        case "workspace.sidebar_visibility_set", "workspace.page_select",
             "workspace.folder_open", "workspace.diff_mode_set",
             "workspace.stage", "workspace.unstage", "workspace.stage_all",
             "workspace.commit", "workspace.branch_checkout",
             "workspace.file_create":
            return canonicalWorkspaceMutation(operation, arguments: arguments)
        case "surface.list":
            return (onMain { self.canonicalSurfaceSnapshot() } ?? [], nil, false)
        case "surface.present":
            guard let paneID = requiredHandle(["paneId", "pane", "anchorPaneId"]) else {
                return missing("paneId")
            }
            guard let session = onMain({ self.canonicalTerminalSession(withHandle: paneID) })
                    ?? nil else {
                return canonicalResourceNotFound("terminal pane", id: paneID)
            }
            var payload = arguments
            ["paneId", "pane", "anchorPaneId"].forEach { payload.removeValue(forKey: $0) }
            guard let data = try? JSONSerialization.data(withJSONObject: payload),
                  let json = String(data: data, encoding: .utf8) else {
                return (nil, canonicalError(
                    code: "INVALID_SURFACE", category: "validation",
                    message: "Surface arguments could not be encoded."), false)
            }
            switch AgentSurfaceRequest.parse(json) {
            case .failure(let error):
                return (nil, canonicalError(
                    code: "INVALID_SURFACE", category: "validation",
                    message: error.message), false)
            case .success(let request):
                let result = onMain { self.openSurfacePanel(request, for: session) }
                guard let result, !result.hasPrefix("error:") else {
                    return canonicalLegacyExecution(result ?? "error: surface unavailable", changed: false)
                }
                return (["surfaceId": result], nil, true)
            }
        case "surface.close":
            guard let surfaceID = requiredHandle(["surfaceId", "surface"]) else {
                return missing("surfaceId")
            }
            return canonicalLegacyExecution(
                handleAppRequest("surface-close \(surfaceID)"), changed: true)
        case "presence.activity", "presence.activity_show":
            guard let text = arguments["text"] as? String else { return missing("text") }
            return legacy("activity \(text)", changed: true)
        case "presence.agent_park":
            guard let agent = (arguments["agent"] as? String)?.nilIfBlank else {
                return missing("agent")
            }
            guard let task = (arguments["task"] as? String)?.nilIfBlank else {
                return missing("task")
            }
            let sourcePaneID = (arguments["_sourcePaneId"] as? String)?.nilIfBlank
            let sourceProcessID = (arguments["_sourceProcessId"] as? NSNumber)
                .map { pid_t($0.int32Value) }
            let openSource: @MainActor () -> Void = { [weak self] in
                self?.openParkedAgentSource(
                    paneID: sourcePaneID, processID: sourceProcessID)
            }
            return onMain { () -> CanonicalActionExecution in
                MainActor.assumeIsolated {
                    let sourceName = (arguments["_sourceDisplayName"] as? String)?
                        .nilIfBlank ?? agent
                    let source: VoiceAgentDockSource = sourcePaneID == nil
                        ? .external(displayName: sourceName)
                        : .infinittyTerminal
                    let store = VoiceHub.shared.agentStore
                    let id = store.park(
                        agentName: agent, task: task, source: source,
                        binding: .init(open: openSource))
                    let status = (arguments["status"] as? String)
                        .flatMap(VoiceAgentDockStatus.init(rawValue:)) ?? .running
                    store.update(
                        id, status: status,
                        detail: (arguments["detail"] as? String)?.nilIfBlank,
                        recentOutput: (arguments["recentOutput"] as? String)?.nilIfBlank)
                    return ([
                        "agentId": id.uuidString.lowercased(),
                        "source": source.accessibilityTarget,
                        "status": status.rawValue,
                    ], nil, true)
                }
            } ?? (nil, canonicalTimeoutError(), false)
        case "presence.agent_update":
            guard let rawID = (arguments["agentId"] as? String)?.nilIfBlank,
                  let id = UUID(uuidString: rawID) else {
                return missing("agentId")
            }
            return onMain { () -> CanonicalActionExecution in
                MainActor.assumeIsolated {
                    let store = VoiceHub.shared.agentStore
                    guard store.items.contains(where: { $0.id == id }) else {
                        return self.canonicalResourceNotFound(
                            "parked agent", id: rawID)
                    }
                    let status = (arguments["status"] as? String)
                        .flatMap(VoiceAgentDockStatus.init(rawValue:))
                    store.update(
                        id, status: status,
                        detail: (arguments["detail"] as? String)?.nilIfBlank,
                        recentOutput: (arguments["recentOutput"] as? String)?.nilIfBlank)
                    return ([
                        "agentId": id.uuidString.lowercased(),
                        "status": store.items.first(where: { $0.id == id })?
                            .status.rawValue ?? "running",
                    ], nil, true)
                }
            } ?? (nil, canonicalTimeoutError(), false)
        case "presence.agent_dismiss":
            guard let rawID = (arguments["agentId"] as? String)?.nilIfBlank,
                  let id = UUID(uuidString: rawID) else {
                return missing("agentId")
            }
            return onMain { () -> CanonicalActionExecution in
                MainActor.assumeIsolated {
                    let store = VoiceHub.shared.agentStore
                    guard let item = store.items.first(where: { $0.id == id }) else {
                        return self.canonicalResourceNotFound(
                            "parked agent", id: rawID)
                    }
                    guard [.done, .failed, .stopped].contains(item.status) else {
                        return (nil, self.canonicalError(
                            code: "AGENT_STILL_RUNNING", category: "state",
                            message: "Stop or finish the agent before dismissing it."), false)
                    }
                    store.dismiss(id)
                    return (["agentId": id.uuidString.lowercased()], nil, true)
                }
            } ?? (nil, canonicalTimeoutError(), false)
        case "presence.cursor", "presence.cursor_set", "presence.cursor_remove":
            var adapted = arguments
            if operation == "presence.cursor_remove" { adapted["action"] = "remove" }
            return onMain { () -> CanonicalActionExecution in
                let result = MainActor.assumeIsolated {
                    self.performAgentCursorOperation(adapted)
                }
                if result["ok"] as? Bool == false {
                    return (nil, self.canonicalError(
                        code: "CURSOR_OPERATION_FAILED", category: "state",
                        message: result["error"] as? String
                            ?? "The cursor operation failed."), false)
                }
                return (result, nil, true)
            } ?? (nil, canonicalTimeoutError(), false)
        case "presence.annotation_add":
            return onMain { () -> CanonicalActionExecution in
                guard let paneID = requiredHandle(["paneId", "pane"]),
                      let pane = self.controlPane(withHandle: paneID),
                      let window = pane.window else {
                    return self.canonicalResourceNotFound(
                        "pane", id: requiredHandle(["paneId", "pane"]) ?? "")
                }
                guard window.isVisible, !window.isMiniaturized,
                      !pane.isHiddenOrHasHiddenAncestor else {
                    return (nil, self.canonicalError(
                        code: "PANE_NOT_VISIBLE", category: "state",
                        message: "Annotations require a visible pane."), false)
                }
                guard let rawPoints = arguments["points"] as? [[String: Any]],
                      rawPoints.count >= 2 else {
                    return (nil, self.canonicalError(
                        code: "INVALID_ANNOTATION_POINTS", category: "validation",
                        message: "points must contain at least two normalized pane points.",
                        field: "points"), false)
                }
                var screenPoints: [CGPoint] = []
                for raw in rawPoints {
                    guard let x = (raw["x"] as? NSNumber)?.doubleValue,
                          let y = (raw["y"] as? NSNumber)?.doubleValue,
                          x.isFinite, y.isFinite,
                          (0...1).contains(x), (0...1).contains(y) else {
                        return (nil, self.canonicalError(
                            code: "INVALID_ANNOTATION_POINTS", category: "validation",
                            message: "Every annotation point needs x and y from 0 through 1.",
                            field: "points"), false)
                    }
                    let local = CGPoint(
                        x: pane.bounds.minX + pane.bounds.width * x,
                        y: pane.isFlipped
                            ? pane.bounds.minY + pane.bounds.height * y
                            : pane.bounds.maxY - pane.bounds.height * y)
                    screenPoints.append(window.convertPoint(
                        toScreen: pane.convert(local, to: nil)))
                }
                let shape = arguments["shape"] as? String ?? "rectangle"
                do {
                    try MainActor.assumeIsolated {
                        FloatingCursorIntegration.installIn(window)
                        try FloatingCursorIntegration.annotate(
                            appKitScreenPoints: screenPoints, shape: shape,
                            caption: arguments["label"] as? String)
                    }
                    return ([
                        "paneId": paneID, "shape": shape,
                        "pointCount": screenPoints.count,
                    ], nil, true)
                } catch {
                    return (nil, self.canonicalError(
                        code: "ANNOTATION_FAILED", category: "state",
                        message: error.localizedDescription), false)
                }
            } ?? (nil, canonicalTimeoutError(), false)
        case "presence.annotation_clear":
            return canonicalSemanticExecution(changed: true) {
                try await VoiceHub.shared.toolHandler
                    .performSemanticPresenceOperation(operation, arguments: arguments)
            }
        case "pet.list", "system.pet_list":
            return (onMain { self.canonicalPetSnapshot() }
                ?? ["available": []], nil, false)
        case "pet.select", "system.pet_select":
            guard let rawName = arguments["name"] as? String else { return missing("name") }
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            let selected: String? = ["", "none", "off"].contains(name.lowercased())
                ? nil : name
            if let selected, Pet.resolveImagePath(selected) == nil {
                return (nil, canonicalError(
                    code: "PET_NOT_FOUND", category: "not_found",
                    message: "No pet named \(selected) is installed.", field: "name"), false)
            }
            return onMain { self.applyCanonicalPetChange {
                let changed = self.config.pet != selected
                self.config.pet = selected
                return changed
            } } ?? (nil, canonicalTimeoutError(), false)
        case "pet.visibility_set", "system.pet_visibility_set":
            guard let rawVisibility = arguments["visibility"] as? String else {
                return missing("visibility")
            }
            let visibility = rawVisibility.lowercased()
            guard ["shown", "show", "hidden", "hide"].contains(visibility) else {
                return (nil, canonicalError(
                    code: "INVALID_VISIBILITY", category: "validation",
                    message: "visibility must be shown or hidden.", field: "visibility"), false)
            }
            let hidden = visibility == "hidden" || visibility == "hide"
            return onMain { self.applyCanonicalPetChange {
                let changed = self.config.petHidden != hidden
                self.config.petHidden = hidden
                return changed
            } } ?? (nil, canonicalTimeoutError(), false)
        case "pet.placement_set", "system.pet_mode_set":
            guard let mode = (arguments["mode"] as? String)?.lowercased() else {
                return missing("mode")
            }
            guard ["window", "pane"].contains(mode) else {
                return (nil, canonicalError(
                    code: "INVALID_PET_MODE", category: "validation",
                    message: "mode must be window or pane.", field: "mode"), false)
            }
            return onMain { self.applyCanonicalPetChange {
                let changed = self.config.petMode != mode
                self.config.petMode = mode
                return changed
            } } ?? (nil, canonicalTimeoutError(), false)
        case "pet.scale_set", "system.pet_scale_set":
            guard let scale = (arguments["scale"] as? NSNumber)?.doubleValue,
                  (0.1...2.0).contains(scale) else {
                return (nil, canonicalError(
                    code: "INVALID_PET_SCALE", category: "validation",
                    message: "scale must be between 0.1 and 2.0.", field: "scale"), false)
            }
            return onMain { self.applyCanonicalPetChange {
                let value = CGFloat(scale)
                let changed = abs(self.config.petScale - value) > 0.0001
                self.config.petScale = value
                return changed
            } } ?? (nil, canonicalTimeoutError(), false)
        case "system.quick_terminal", "quick_terminal.visibility_set":
            let visibility = (arguments["visibility"] as? String ?? "toggle").lowercased()
            let updated = onMain { () -> (valid: Bool, visible: Bool, changed: Bool) in
                let visible = self.quickTerminal.window?.isVisible == true
                switch visibility {
                case "shown", "show": if !visible { self.quickTerminal.show() }
                case "hidden", "hide": if visible { self.quickTerminal.hide() }
                case "toggle": self.quickTerminal.toggle()
                default: return (false, visible, false)
                }
                let actual = self.quickTerminal.window?.isVisible == true
                return (true, actual, actual != visible)
            } ?? (valid: false, visible: false, changed: false)
            return updated.valid
                ? (["visibility": updated.visible ? "shown" : "hidden"], nil,
                   updated.changed)
                : (nil, canonicalError(
                    code: "INVALID_VISIBILITY", category: "validation",
                    message: "visibility must be shown, hidden, or toggle.",
                    field: "visibility"), false)
        case "system.accessibility_audit":
            return onMain {
                MainActor.assumeIsolated {
                    (AppAccessibilitySemantics.auditVisibleWindows().dictionary, nil, false)
                }
            } ?? (nil, canonicalTimeoutError(), false)
        case "system.settings_get":
            let requestedKeys = arguments["keys"] as? [String]
            return onMain { () -> CanonicalActionExecution in
                let snapshot = self.canonicalSettingsSnapshot()
                guard let requestedKeys else { return (snapshot, nil, false) }
                let unknown = requestedKeys.filter { snapshot[$0] == nil }
                guard unknown.isEmpty else {
                    return (nil, self.canonicalError(
                        code: "UNKNOWN_SETTING", category: "validation",
                        message: "Unknown setting keys: \(unknown.joined(separator: ", ")).",
                        field: "keys"), false)
                }
                return (Dictionary(uniqueKeysWithValues: requestedKeys.map {
                    ($0, snapshot[$0]!)
                }), nil, false)
            } ?? (nil, canonicalTimeoutError(), false)
        case "system.settings_set":
            guard let values = (arguments["values"] as? [String: Any])
                ?? (arguments["settings"] as? [String: Any]), !values.isEmpty else {
                return missing("values")
            }
            return onMain {
                self.applyCanonicalSettings(values)
            } ?? (nil, canonicalTimeoutError(), false)
        case "system.settings.open", "system.settings_open":
            return onMain { () -> CanonicalActionExecution in
                let wasVisible = self.settings?.window?.isVisible == true
                self.openSettings(nil)
                guard self.settings?.window?.isVisible == true else {
                    return (nil, self.canonicalError(
                        code: "SETTINGS_UNAVAILABLE", category: "state",
                        message: "The Settings window could not be opened."), false)
                }
                return (["opened": true], nil, !wasVisible)
            } ?? (nil, canonicalTimeoutError(), false)
        case "system.about.open", "system.about_open":
            _ = onMain { self.showAbout(nil) }
            return (["opened": true], nil, true)
        case "system.permission.open", "system.permission_open",
             "system.permission_status", "system.permission_request":
            guard let rawPermission = arguments["permission"] as? String else {
                return missing("permission")
            }
            var adapted = arguments
            adapted["permission"] = rawPermission
            let semanticOperation = operation.hasSuffix("status")
                ? "system.permission_status"
                : (operation.hasSuffix("request")
                    ? "system.permission_request" : "system.permission_open")
            return canonicalSemanticExecution(
                changed: semanticOperation != "system.permission_status") {
                try await VoiceHub.shared.toolHandler.performSemanticPermissionOperation(
                    semanticOperation, arguments: adapted)
            }
        case "system.config.reload", "system.config_reload":
            _ = onMain { self.reloadConfig() }
            return (["reloaded": true], nil, true)
        case "system.voice", "system.voice_set":
            guard let requested = arguments["enabled"] as? Bool else {
                return missing("enabled")
            }
            return onMain { () -> CanonicalActionExecution in
                MainActor.assumeIsolated {
                    let hub = VoiceHub.shared
                    hub.wire(to: self)
                    hub.refreshComputerUseConfiguration()
                    let previous = self.canonicalVoiceDesiredEnabled
                        ?? hub.controller.isListening
                    self.canonicalVoiceDesiredEnabled = requested
                    guard previous != requested else {
                        return (["desiredEnabled": requested], nil, false)
                    }
                    if requested {
                        if VoiceSettingsStore.shared.cursorEnabled,
                           let window = NSApp.keyWindow {
                            FloatingCursorIntegration.installIn(window)
                        }
                        Task { @MainActor in
                            do {
                                try await hub.controller.startSession()
                            } catch {
                                self.canonicalVoiceDesiredEnabled = false
                            }
                        }
                    } else {
                        hub.controller.stopSession()
                    }
                    return ([
                        "desiredEnabled": requested,
                        "transition": requested ? "starting" : "stopped",
                    ], nil, true)
                }
            } ?? (nil, canonicalTimeoutError(), false)
        case "system.updates.check", "system.updates_check":
            _ = onMain { self.checkForUpdates(nil) }
            return (["checkStarted": true], nil, true)
        case "system.app.quit", "system.app_quit":
            _ = onMain {
                DispatchQueue.main.async { NSApp.terminate(nil) }
            }
            return (["quitRequested": true], nil, true)
        default:
            return (nil, canonicalError(
                code: "UNKNOWN_OPERATION", category: "validation",
                message: "Unknown Infinitty operation '\(operation)'.",
                field: "op",
                remediation: "Call app.capabilities and use one of its operation names."), false)
        }
    }

    private func canonicalOpenPane(
        _ arguments: [String: Any]
    ) -> CanonicalActionExecution {
        let kind = (arguments["kind"] as? String ?? "terminal").lowercased()
        let anchor = (arguments["relativeTo"] as? String)
            ?? (arguments["paneId"] as? String)
        let direction = (arguments["direction"] as? String ?? "right").lowercased()
        if kind == "terminal" {
            if let anchor {
                return canonicalLegacyExecution(
                    handleAppRequest("split \(anchor) \(direction)"), changed: true)
            }
            let cwd = arguments["cwd"] as? String ?? ""
            return canonicalLegacyExecution(
                handleAppRequest(cwd.isEmpty ? "new-tab" : "new-tab \(cwd)"),
                changed: true)
        }
        if kind == "chat" {
            var payload = arguments
            payload["v"] = 1
            payload["op"] = "create"
            payload.removeValue(forKey: "kind")
            payload.removeValue(forKey: "relativeTo")
            payload.removeValue(forKey: "paneId")
            payload.removeValue(forKey: "direction")
            guard let encoded = BrowserControlCodec.encode(payload) else {
                return (nil, canonicalError(
                    code: "INVALID_CHAT", category: "validation",
                    message: "Chat arguments could not be encoded."), false)
            }
            return canonicalLegacyExecution(
                handleAppRequest("chat \(encoded)"), changed: true)
        }
        if kind == "browser" {
            var payload: [String: Any] = ["v": 1, "op": "open"]
            if let url = arguments["url"] { payload["url"] = url }
            if let newPane = arguments["new"] { payload["newPane"] = newPane }
            guard let encoded = BrowserControlCodec.encode(payload) else {
                return (nil, canonicalError(
                    code: "INVALID_BROWSER", category: "validation",
                    message: "Browser arguments could not be encoded."), false)
            }
            return canonicalLegacyExecution(
                handleAppRequest("browser \(encoded)"), changed: true)
        }
        guard ["files", "changes"].contains(kind) else {
            return (nil, canonicalError(
                code: "INVALID_PANE_KIND", category: "validation",
                message: "kind must be terminal, chat, files, changes, or browser.",
                field: "kind"), false)
        }
        let result = onMain { () -> [String: Any]? in
            guard let window = anchor.flatMap({ self.controlPane(withHandle: $0)?.window })
                    ?? self.standardKeyWindow()
                    ?? NSApp.windows.first(where: { $0.tabbingIdentifier == "infinitty" })
            else { return nil }
            let source = anchor.flatMap(self.controlPane(withHandle:))
            guard let record = self.openUtilityPanel(
                .files, in: window, relativeTo: source,
                vertical: direction == "left" || direction == "right")
            else { return nil }
            if kind == "changes" { _ = record.controller?.selectPage(named: "changes") }
            return ["paneId": record.ledgerID, "kind": kind]
        }
        return result != nil
            ? (result!, nil, true)
            : (nil, canonicalError(
                code: "OPEN_FAILED", category: "state",
                message: "Infinitty could not open the requested pane."), false)
    }

    func executeCanonicalActionForTesting(
        operation: String, arguments: [String: Any]
    ) -> [String: Any] {
        let execution = executeCanonicalAction(
            operation: operation, arguments: arguments)
        var result: [String: Any] = ["changed": execution.changed]
        if let value = execution.value { result["data"] = value }
        if let error = execution.error { result["error"] = error }
        return result
    }

    func validateCanonicalActionForTesting(
        operation: String, arguments: [String: Any]
    ) -> [String: Any] {
        let execution = validateCanonicalAction(
            operation: operation, arguments: arguments)
        var result: [String: Any] = ["changed": execution.changed]
        if let value = execution.value { result["data"] = value }
        if let error = execution.error { result["error"] = error }
        return result
    }

    func handleCanonicalRequestForTesting(
        _ request: InfinittyCommandRequest
    ) throws -> [String: Any] {
        let response = try dispatchCanonicalCommand(request)
        let data = Data(response.utf8)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    func dispatchCanonicalCommand(_ request: InfinittyCommandRequest) throws -> String {
        let encoded = try InfinittyCommandCodec.encodeRequestBase64URL(request)
        return handleCanonicalAppCommand(encoded)
    }

    func canonicalWindowIDForTesting(_ tokens: [NSObject]) -> String {
        canonicalWindowID(forTabKeys: tokens.map(ObjectIdentifier.init))
    }

    func canonicalOperationClassificationForTesting(
        _ operation: String
    ) -> [String: Any] {
        if canonicalHandledOperationNames.contains(operation) {
            return ["classification": "handled"]
        }
        if let reason = canonicalUnavailableOperationReasons[operation] {
            return ["classification": "unavailable", "reason": reason]
        }
        return ["classification": "unknown"]
    }

    private func validateCanonicalAction(
        operation: String, arguments: [String: Any]
    ) -> CanonicalActionExecution {
        if let reason = canonicalUnavailableOperationReasons[operation] {
            return (nil, canonicalError(
                code: "OPERATION_UNAVAILABLE", category: "state",
                message: reason, field: "op"), false)
        }
        guard canonicalHandledOperationNames.contains(operation) else {
            return (nil, canonicalError(
                code: "UNKNOWN_OPERATION", category: "validation",
                message: "Unknown or unavailable Infinitty operation '\(operation)'.",
                field: "op"), false)
        }
        func string(_ keys: [String]) -> String? {
            for key in keys {
                if let value = arguments[key] as? String, !value.isEmpty { return value }
                if let value = arguments[key] as? Int { return String(value) }
            }
            return nil
        }
        func missing(_ field: String) -> CanonicalActionExecution {
            missingCanonicalField(field, operation: operation)
        }
        func validTarget(
            _ kind: String, keys: [String], resolver: @escaping (String) -> Bool
        ) -> CanonicalActionExecution? {
            guard let id = string(keys) else { return missing(keys[0]) }
            guard onMain({ resolver(id) }) == true else {
                return canonicalResourceNotFound(kind, id: id)
            }
            return nil
        }

        switch operation {
        case "capabilities.list", "app.snapshot", "pane.list": break
        case "window.create", "tab.create":
            if let cwd = (arguments["cwd"] as? String)?.nilIfBlank,
               !FileManager.default.fileExists(atPath: cwd) {
                return (nil, canonicalError(
                    code: "INVALID_DIRECTORY", category: "validation",
                    message: "cwd does not exist.", field: "cwd"), false)
            }
            if operation == "tab.create", string(["windowId", "window"]) != nil,
               let failure = validTarget("window", keys: ["windowId", "window"],
                    resolver: { self.canonicalWindow(withID: $0) != nil }) {
                return failure
            }
        case "window.focus", "window.minimize", "window.close", "window.geometry_set":
            if let failure = validTarget("window", keys: ["windowId", "window"],
                resolver: { self.canonicalWindow(withID: $0) != nil }) { return failure }
            if operation == "window.minimize", arguments["minimized"] as? Bool == nil {
                return missing("minimized")
            }
            if operation == "window.geometry_set",
               canonicalRequestedFrame(arguments) == nil {
                return (nil, canonicalError(
                    code: "INVALID_FRAME", category: "validation",
                    message: "frame must contain x, y, width, and height.",
                    field: "frame"), false)
            }
        case "tab.select", "tab.pin", "tab.unpin", "tab.close":
            if let failure = validTarget("tab", keys: ["tabId", "tab"],
                resolver: { self.canonicalTab(withID: $0) != nil }) { return failure }
        case "tab.rename":
            if let failure = validTarget("tab", keys: ["tabId", "tab"],
                resolver: { self.canonicalTab(withID: $0) != nil }) { return failure }
            guard let title = (arguments["title"] as? String)?.nilIfBlank else {
                return missing("title")
            }
            _ = title
        case "pane.create":
            let kind = (arguments["kind"] as? String ?? "terminal").lowercased()
            guard ["terminal", "chat", "browser", "files", "changes"].contains(kind) else {
                return (nil, canonicalError(
                    code: "INVALID_PANE_KIND", category: "validation",
                    message: "kind must be terminal, chat, browser, files, or changes.",
                    field: "kind"), false)
            }
        case "pane.split", "pane.focus", "pane.close", "pane.move",
             "pane.zoom_set", "pane.resize", "pane.rename":
            if let failure = validTarget("pane", keys: ["paneId", "pane"],
                resolver: { self.controlPane(withHandle: $0) != nil }) { return failure }
            if operation == "pane.move" {
                if let failure = validTarget("pane", keys: ["relativeTo", "targetPaneId"],
                    resolver: { self.controlPane(withHandle: $0) != nil }) { return failure }
            } else if operation == "pane.zoom_set",
                      arguments["zoomed"] as? Bool == nil {
                return missing("zoomed")
            } else if operation == "pane.resize" {
                guard let ratio = (arguments["ratio"] as? NSNumber)?.doubleValue,
                      (0.1...0.9).contains(ratio) else {
                    return (nil, canonicalError(
                        code: "INVALID_RATIO", category: "validation",
                        message: "ratio must be between 0.1 and 0.9.", field: "ratio"), false)
                }
            } else if operation == "pane.rename",
                      (arguments["title"] as? String)?.nilIfBlank == nil {
                return missing("title")
            }
        case "terminal.capture", "terminal.history", "terminal.last_output",
             "terminal.last_command", "terminal.exit_code", "terminal.cancel",
             "terminal.reset", "terminal.send", "terminal.run":
            if let failure = validTarget("terminal pane", keys: ["paneId", "pane"],
                resolver: { self.canonicalTerminalSession(withHandle: $0) != nil }) {
                return failure
            }
            if operation == "terminal.run",
               (arguments["command"] as? String)?.isEmpty != false {
                return missing("command")
            }
            if operation == "terminal.send", arguments["text"] as? String == nil {
                return missing("text")
            }
        case "browser.list": break
        case "browser.open":
            if let raw = arguments["url"] as? String,
               URL(string: raw)?.scheme == nil {
                return (nil, canonicalError(
                    code: "INVALID_URL", category: "validation",
                    message: "url must be absolute or browser-normalizable.", field: "url"), false)
            }
        case "browser.snapshot", "browser.screenshot", "browser.navigate",
             "browser.click", "browser.type", "browser.press", "browser.scroll":
            guard let browserID = string(["browserId", "browser"]) else {
                return missing("browserId")
            }
            guard onMain({ self.browserRecord(withID: browserID) != nil }) == true else {
                return canonicalResourceNotFound("browser", id: browserID)
            }
            if operation == "browser.navigate", arguments["url"] as? String == nil {
                return missing("url")
            }
        case "chat.list": break
        case "chat.create":
            if let workspace = arguments["workspace"] as? String {
                var directory: ObjCBool = false
                guard FileManager.default.fileExists(
                    atPath: workspace, isDirectory: &directory), directory.boolValue else {
                    return (nil, canonicalError(
                        code: "INVALID_WORKSPACE", category: "validation",
                        message: "workspace must be an existing directory.",
                        field: "workspace"), false)
                }
            }
        case "chat.todos_get", "chat.todos_set", "chat.todo_update":
            let chatID = string(["chatId", "chat"])
            let scopeID = string(["_assistantScopeId"])
            guard chatID != nil || scopeID != nil else { return missing("chatId") }
            let record = onMain { () -> UtilityPanelRecord? in
                if let chatID { return self.chatRecord(withID: chatID) }
                return scopeID.flatMap(self.chatRecord(withAssistantScopeID:))
            } ?? nil
            guard let record, let assistant = record.assistant else {
                return canonicalResourceNotFound("chat", id: chatID ?? scopeID ?? "current")
            }
            let threadID = string(["threadId", "thread"])
                ?? scopeID?.split(separator: "#", maxSplits: 1).first.map(String.init)
            guard onMain({ assistant.todosFromControl(threadID: threadID) != nil }) == true else {
                return canonicalResourceNotFound("chat thread", id: threadID ?? "active")
            }
            if operation == "chat.todos_set", arguments["todos"] == nil {
                return missing("todos")
            }
            if operation == "chat.todo_update" {
                guard let status = arguments["status"] as? String,
                      ChatTodo.Status(canonicalValue: status) != nil else {
                    return missing("status")
                }
                guard arguments["all"] as? Bool == true
                        || arguments["todoId"] != nil
                        || arguments["content"] != nil
                        || arguments["index"] != nil else {
                    return (nil, canonicalError(
                        code: "MISSING_TODO_SELECTOR", category: "validation",
                        message: "todoId, content, index, or all:true is required.",
                        field: "todoId"), false)
                }
            }
        case "chat.snapshot", "chat.submit", "chat.new_thread", "chat.focus",
             "chat.close", "chat.cancel", "chat.select_thread", "chat.rename",
             "chat.workspace_set", "chat.provider_set", "chat.model_set",
             "chat.effort_set":
            guard let chatID = string(["chatId", "chat"]) else { return missing("chatId") }
            guard onMain({ self.chatRecord(withID: chatID) != nil }) == true else {
                return canonicalResourceNotFound("chat", id: chatID)
            }
        case "channel.snapshot", "channel.context", "channel.register",
             "channel.unregister", "channel.link", "channel.role_assign",
             "channel.post", "channel.propose", "channel.apply",
             "channel.audit_export", "channel.audit_query", "channel.audit_verify":
            if operation == "channel.audit_verify",
               string(["exportId", "exportID"]) == nil { return missing("exportId") }
        case "workspace.snapshot":
            guard (onMain({ self.canonicalWorkspaceRoot(arguments) }) ?? nil) != nil else {
                return canonicalResourceNotFound("workspace", id: "current")
            }
        case "workspace.todos_get", "workspace.todos_set":
            guard let paneID = string(["paneId", "pane"]) else { return missing("paneId") }
            guard (onMain({ self.canonicalTerminalSession(withHandle: paneID) }) ?? nil) != nil else {
                return canonicalResourceNotFound("terminal pane", id: paneID)
            }
            if operation == "workspace.todos_set", arguments["todos"] == nil {
                return missing("todos")
            }
        case "workspace.sidebar_visibility_set":
            guard let value = (arguments["visibility"] as? String)?.lowercased(),
                  ["shown", "show", "hidden", "hide", "toggle"].contains(value) else {
                return missing("visibility")
            }
        case "workspace.page_select", "workspace.folder_open",
             "workspace.diff_mode_set", "workspace.stage", "workspace.unstage",
             "workspace.stage_all", "workspace.commit", "workspace.branch_checkout",
             "workspace.file_create":
            guard (onMain({ self.canonicalWorkspaceRoot(arguments) }) ?? nil) != nil else {
                return canonicalResourceNotFound("workspace", id: "current")
            }
        case "surface.list": break
        case "surface.present":
            guard let paneID = string(["paneId", "pane", "anchorPaneId"]) else {
                return missing("paneId")
            }
            guard (onMain({ self.canonicalTerminalSession(withHandle: paneID) }) ?? nil) != nil else {
                return canonicalResourceNotFound("terminal pane", id: paneID)
            }
            var payload = arguments
            ["paneId", "pane", "anchorPaneId"].forEach { payload.removeValue(forKey: $0) }
            guard let data = try? JSONSerialization.data(withJSONObject: payload),
                  let json = String(data: data, encoding: .utf8),
                  case .success = AgentSurfaceRequest.parse(json) else {
                return (nil, canonicalError(
                    code: "INVALID_SURFACE", category: "validation",
                    message: "Surface arguments are invalid."), false)
            }
        case "surface.close":
            guard let surfaceID = string(["surfaceId", "surface"]) else {
                return missing("surfaceId")
            }
            guard onMain({ self.surfaceWindows[surfaceID] != nil
                || self.utilityPanels.values.flatMap({ $0 }).contains(where: {
                    $0.ledgerID == surfaceID && $0.surface != nil
                }) }) == true else {
                return canonicalResourceNotFound("surface", id: surfaceID)
            }
        case "quick_terminal.visibility_set":
            let value = (arguments["visibility"] as? String ?? "toggle").lowercased()
            guard ["shown", "show", "hidden", "hide", "toggle"].contains(value) else {
                return (nil, canonicalError(
                    code: "INVALID_VISIBILITY", category: "validation",
                    message: "visibility must be shown, hidden, or toggle.",
                    field: "visibility"), false)
            }
        case "presence.activity_show":
            if arguments["text"] as? String == nil { return missing("text") }
        case "presence.agent_park":
            if (arguments["agent"] as? String)?.nilIfBlank == nil {
                return missing("agent")
            }
            if (arguments["task"] as? String)?.nilIfBlank == nil {
                return missing("task")
            }
            if let status = arguments["status"] as? String,
               VoiceAgentDockStatus(rawValue: status) == nil {
                return (nil, canonicalError(
                    code: "INVALID_AGENT_STATUS", category: "validation",
                    message: "status must be starting, running, done, failed, or stopped.",
                    field: "status"), false)
            }
        case "presence.agent_update":
            guard let rawID = (arguments["agentId"] as? String)?.nilIfBlank,
                  UUID(uuidString: rawID) != nil else { return missing("agentId") }
            if let status = arguments["status"] as? String,
               VoiceAgentDockStatus(rawValue: status) == nil {
                return (nil, canonicalError(
                    code: "INVALID_AGENT_STATUS", category: "validation",
                    message: "status must be starting, running, done, failed, or stopped.",
                    field: "status"), false)
            }
        case "presence.agent_dismiss":
            guard let rawID = (arguments["agentId"] as? String)?.nilIfBlank,
                  UUID(uuidString: rawID) != nil else { return missing("agentId") }
        case "presence.cursor_set", "presence.cursor_remove":
            guard arguments["agent_id"] as? String != nil
                    || arguments["agentId"] as? String != nil else {
                return missing("agent_id")
            }
        case "presence.annotation_add":
            if let failure = validTarget("pane", keys: ["paneId", "pane"],
                resolver: { self.controlPane(withHandle: $0) != nil }) { return failure }
            guard let shape = arguments["shape"] as? String,
                  ["circle", "rectangle", "line", "scribble"].contains(shape),
                  let points = arguments["points"] as? [[String: Any]],
                  points.count >= 2,
                  points.allSatisfy({ point in
                      guard let x = (point["x"] as? NSNumber)?.doubleValue,
                            let y = (point["y"] as? NSNumber)?.doubleValue else {
                          return false
                      }
                      return x.isFinite && y.isFinite
                          && (0...1).contains(x) && (0...1).contains(y)
                  }) else {
                return (nil, canonicalError(
                    code: "INVALID_ANNOTATION", category: "validation",
                    message: "shape and at least two normalized points are required."), false)
            }
        case "presence.annotation_clear": break
        case "system.accessibility_audit": break
        case "system.settings_get":
            if let keys = arguments["keys"] as? [String] {
                let known = Set(canonicalSettingsSnapshot().keys)
                if let unknown = keys.first(where: { !known.contains($0) }) {
                    return (nil, canonicalError(
                        code: "UNKNOWN_SETTING", category: "validation",
                        message: "Unknown setting key \(unknown).", field: "keys"), false)
                }
            } else if arguments["keys"] != nil {
                return (nil, canonicalError(
                    code: "INVALID_SETTING_KEYS", category: "validation",
                    message: "keys must be an array of strings.", field: "keys"), false)
            }
        case "system.settings_set":
            guard let values = (arguments["values"] as? [String: Any])
                    ?? (arguments["settings"] as? [String: Any]), !values.isEmpty else {
                return missing("values")
            }
            let validation = applyCanonicalSettings(values, persist: false)
            if validation.error != nil { return validation }
        case "system.pet_list": break
        case "system.pet_select":
            guard let name = arguments["name"] as? String else { return missing("name") }
            if !["", "none", "off"].contains(name.lowercased()),
               Pet.resolveImagePath(name) == nil {
                return canonicalResourceNotFound("pet", id: name)
            }
        case "system.pet_visibility_set":
            guard let value = (arguments["visibility"] as? String)?.lowercased(),
                  ["shown", "show", "hidden", "hide"].contains(value) else {
                return (nil, canonicalError(
                    code: "INVALID_VISIBILITY", category: "validation",
                    message: "visibility must be shown or hidden.",
                    field: "visibility"), false)
            }
        case "system.pet_mode_set":
            guard let value = (arguments["mode"] as? String)?.lowercased(),
                  ["window", "pane"].contains(value) else {
                return (nil, canonicalError(
                    code: "INVALID_PET_MODE", category: "validation",
                    message: "mode must be window or pane.", field: "mode"), false)
            }
        case "system.pet_scale_set":
            guard let value = (arguments["scale"] as? NSNumber)?.doubleValue,
                  (0.1...2).contains(value) else {
                return (nil, canonicalError(
                    code: "INVALID_PET_SCALE", category: "validation",
                    message: "scale must be between 0.1 and 2.", field: "scale"), false)
            }
        case "system.permission_open", "system.permission_status",
             "system.permission_request":
            guard let permission = (arguments["permission"] as? String)?
                .lowercased().replacingOccurrences(of: "-", with: "_") else {
                return missing("permission")
            }
            guard ["screen", "screen_recording", "accessibility", "camera",
                   "microphone", "full_disk", "full_disk_access"].contains(permission) else {
                return (nil, canonicalError(
                    code: "INVALID_PERMISSION", category: "validation",
                    message: "Unsupported permission.", field: "permission"), false)
            }
        case "system.voice_set":
            if arguments["enabled"] as? Bool == nil { return missing("enabled") }
        case "system.settings_open", "system.about_open", "system.config_reload",
             "system.updates_check", "system.app_quit": break
        default:
            return (nil, canonicalError(
                code: "UNKNOWN_OPERATION", category: "validation",
                message: "Unknown or unavailable Infinitty operation '\(operation)'.",
                field: "op"), false)
        }
        return ([
            "dryRun": true,
            "operation": operation,
            "requiresApproval": InfinittyCommandOperationCatalog
                .operation(named: operation)?.effects.requiresApproval == true,
        ], nil, false)
    }

    private func canonicalLegacyExecution(
        _ text: String, changed: Bool
    ) -> CanonicalActionExecution {
        if text.hasPrefix("error:") {
            return (nil, canonicalError(
                code: "COMMAND_FAILED", category: "state",
                message: String(text.dropFirst("error:".count))
                    .trimmingCharacters(in: .whitespaces),
                remediation: "Inspect current state and retry with live identifiers."), false)
        }
        if let data = text.data(using: .utf8),
           let value = try? JSONSerialization.jsonObject(with: data) {
            if let object = value as? [String: Any], object["ok"] as? Bool == false,
               let error = object["error"] as? [String: Any] {
                return (nil, canonicalError(
                    code: error["code"] as? String ?? "COMMAND_FAILED",
                    category: error["category"] as? String ?? "state",
                    message: error["message"] as? String ?? "The command failed.",
                    field: error["field"] as? String,
                    remediation: error["remediation"] as? String), false)
            }
            return (value, nil, changed)
        }
        return (text, nil, changed)
    }

    private func canonicalControllerRequest(
        _ arguments: [String: Any], operation: String,
        handler: (String) -> String
    ) -> String {
        var payload = arguments
        payload["v"] = 1
        payload["op"] = operation
        guard let encoded = BrowserControlCodec.encode(payload) else {
            return BrowserControlCodec.response(
                error: "invalid_request", message: "Arguments could not be encoded.")
        }
        return handler(encoded)
    }

    private func canonicalControllerExecution(
        _ response: String, changed: Bool
    ) -> CanonicalActionExecution {
        guard let data = response.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return canonicalLegacyExecution(response, changed: changed) }
        if object["ok"] as? Bool == false {
            let error = object["error"] as? [String: Any] ?? [:]
            return (nil, canonicalError(
                code: (error["code"] as? String ?? "CONTROLLER_FAILED").uppercased(),
                category: "state",
                message: error["message"] as? String ?? "The controller operation failed."), false)
        }
        return (object["result"] ?? object, nil, changed)
    }

    private func canonicalChannelExecution(
        operation: String, arguments: [String: Any]
    ) -> CanonicalActionExecution {
        if operation == "channel.audit_query" || operation == "channel.audit_verify"
            || operation == "channel.audit_export" {
            let request: CollaborationAuditControlRequest
            if operation == "channel.audit_verify" {
                guard let exportID = (arguments["exportId"] as? String)
                    ?? (arguments["exportID"] as? String) else {
                    return missingCanonicalField("exportId", operation: operation)
                }
                request = CollaborationAuditControlRequest(op: .verify, exportID: exportID)
            } else if operation == "channel.audit_export" {
                request = CollaborationAuditControlRequest(op: .export)
            } else {
                let parser = ISO8601DateFormatter()
                let query = CollaborationAuditQuery(
                    cursor: arguments["cursor"] as? String,
                    channelID: arguments["channelId"] as? String,
                    actorID: arguments["actorId"] as? String,
                    eventKinds: arguments["eventKinds"] as? [String] ?? [],
                    from: (arguments["from"] as? String).flatMap(parser.date),
                    through: (arguments["through"] as? String).flatMap(parser.date),
                    limit: arguments["limit"] as? Int ?? 100)
                request = CollaborationAuditControlRequest(op: .query, query: query)
            }
            guard let encoded = CollaborationAuditControlCodec.encode(request) else {
                return (nil, canonicalError(
                    code: "AUDIT_ENCODE_FAILED", category: "validation",
                    message: "Audit arguments could not be encoded."), false)
            }
            return canonicalControllerExecution(
                collaborationCoordinator.executeAudit(encoded),
                changed: operation == "channel.audit_export")
        }

        if operation == "channel.post" || operation == "channel.role_assign" {
            let panelOperation = operation == "channel.post"
                ? "post_message" : "assign_role"
            return canonicalControllerExecution(
                canonicalControllerRequest(
                    arguments, operation: panelOperation,
                    handler: handleChannelPanelControl), changed: true)
        }

        let mapped: CollaborationControlRequest.Operation
        switch operation {
        case "channel.snapshot", "channel.context": mapped = .snapshot
        case "channel.register": mapped = .join
        case "channel.unregister": mapped = .leave
        case "channel.link": mapped = .link
        case "channel.propose": mapped = .prepareProposal
        case "channel.apply": mapped = .approveProposal
        default:
            return (nil, canonicalError(
                code: "UNKNOWN_OPERATION", category: "validation",
                message: "Unknown Channel operation \(operation)."), false)
        }
        var payload = arguments
        payload["v"] = 1
        payload["op"] = mapped.rawValue
        if mapped != .snapshot, payload["actor"] == nil {
            payload["actor"] = [
                "id": "local-user:\(NSUserName())", "kind": "human",
                "displayName": NSFullUserName().isEmpty ? NSUserName() : NSFullUserName(),
            ]
        }
        if mapped != .snapshot, payload["idempotencyKey"] == nil {
            payload["idempotencyKey"] = "canonical:\(UUID().uuidString.lowercased())"
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: payload)
            let request = try CollaborationJSON.decoder.decode(
                CollaborationControlRequest.self, from: data)
            guard let encoded = CollaborationControlCodec.encode(request) else {
                throw NSError(domain: "InfinittyChannel", code: 1)
            }
            return canonicalControllerExecution(
                handleCollaborationControl(encoded), changed: mapped != .snapshot)
        } catch {
            return (nil, canonicalError(
                code: "INVALID_CHANNEL_ARGUMENTS", category: "validation",
                message: error.localizedDescription), false)
        }
    }

    private func canonicalWorkspaceController(
        _ arguments: [String: Any]
    ) -> CodeViewController? {
        if let paneID = (arguments["paneId"] as? String)
            ?? (arguments["workspacePaneId"] as? String),
           let pane = controlPane(withHandle: paneID) as? UtilityPaneView {
            return utilityRecord(forPane: pane)?.controller
        }
        guard let window = standardKeyWindow()
                ?? NSApplication.shared.windows.first(where: {
                    $0.tabbingIdentifier == "infinitty" && $0 !== quickTerminal.window
                }) else { return nil }
        return utilityRecord(.files, in: window)?.controller
    }

    private func canonicalWorkspaceRoot(
        _ arguments: [String: Any]
    ) -> (root: String, controller: CodeViewController?)? {
        let controller = canonicalWorkspaceController(arguments)
        let raw = (arguments["workspace"] as? String)
            ?? (arguments["root"] as? String)
            ?? controller?.connectedRootPath
        guard let raw else { return nil }
        let root = URL(fileURLWithPath: raw, isDirectory: true)
            .resolvingSymlinksInPath().standardizedFileURL.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: root, isDirectory: &isDirectory), isDirectory.boolValue else {
            return nil
        }
        return (root, controller)
    }

    private func canonicalWorkspaceSnapshot(
        _ arguments: [String: Any]
    ) -> CanonicalActionExecution {
        guard let resolved = canonicalWorkspaceRoot(arguments) else {
            return (nil, canonicalError(
                code: "WORKSPACE_NOT_FOUND", category: "not_found",
                message: "No live Files workspace or valid workspace path was supplied."), false)
        }
        let repo = CodeGit.repoRoot(of: resolved.root)
        var result: [String: Any] = [
            "root": resolved.root,
            "paneId": arguments["paneId"] ?? NSNull(),
            "repository": repo ?? NSNull(),
        ]
        if let repo {
            let status = CodeGit.status(in: repo)
            result["git"] = [
                "branch": status.branch as Any? ?? NSNull(),
                "error": status.error as Any? ?? NSNull(),
                "changes": status.changes.map {
                    ["path": $0.path, "status": $0.label, "staged": $0.isStaged]
                },
            ] as [String: Any]
        }
        return (result, nil, false)
    }

    private func canonicalWorkspaceMutation(
        _ operation: String, arguments: [String: Any]
    ) -> CanonicalActionExecution {
        if operation == "workspace.sidebar_visibility_set" {
            guard let visibility = (arguments["visibility"] as? String)?.lowercased(),
                  ["shown", "show", "hidden", "hide", "toggle"].contains(visibility)
            else { return missingCanonicalField("visibility", operation: operation) }
            let action = visibility == "shown" ? "show"
                : (visibility == "hidden" ? "hide" : visibility)
            return canonicalLegacyExecution(
                handleAppRequest("sidebar \(action)"), changed: true)
        }
        guard let resolved = onMain({ self.canonicalWorkspaceRoot(arguments) }) ?? nil else {
            return (nil, canonicalError(
                code: "WORKSPACE_NOT_FOUND", category: "not_found",
                message: "No live Files workspace or valid workspace path was supplied."), false)
        }
        let root = resolved.root
        let controller = resolved.controller
        switch operation {
        case "workspace.page_select":
            guard let page = arguments["page"] as? String else {
                return missingCanonicalField("page", operation: operation)
            }
            let changed = onMain { controller?.selectPage(named: page) == true } ?? false
            return changed
                ? (["root": root, "page": page.lowercased()], nil, true)
                : (nil, canonicalError(
                    code: "INVALID_WORKSPACE_PAGE", category: "validation",
                    message: "page must be files or changes.", field: "page"), false)
        case "workspace.folder_open":
            guard let path = arguments["path"] as? String else {
                return missingCanonicalField("path", operation: operation)
            }
            let targetURL = path.hasPrefix("/")
                ? URL(fileURLWithPath: path, isDirectory: true)
                : URL(fileURLWithPath: root, isDirectory: true)
                    .appendingPathComponent(path, isDirectory: true)
            let target = targetURL
                .resolvingSymlinksInPath().standardizedFileURL.path
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(
                atPath: target, isDirectory: &isDirectory), isDirectory.boolValue else {
                return (nil, canonicalError(
                    code: "INVALID_DIRECTORY", category: "validation",
                    message: "path must be an existing directory.", field: "path"), false)
            }
            _ = onMain { controller?.navigateToConnectedPath(target) }
            return (["root": target], nil, target != root)
        case "workspace.diff_mode_set":
            guard let mode = (arguments["mode"] as? String)?.lowercased(),
                  ["combined", "split", "side_by_side"].contains(mode) else {
                return missingCanonicalField("mode", operation: operation)
            }
            _ = onMain { controller?.setDiffModeForTesting(mode == "combined" ? 0 : 1) }
            return (["root": root, "mode": mode], nil, true)
        default: break
        }

        if operation == "workspace.file_create" {
            guard let relative = (arguments["path"] as? String)?.nilIfBlank else {
                return missingCanonicalField("path", operation: operation)
            }
            let target = URL(fileURLWithPath: root, isDirectory: true)
                .appendingPathComponent(relative).standardizedFileURL
            let rootPrefix = root.hasSuffix("/") ? root : root + "/"
            guard target.path.hasPrefix(rootPrefix),
                  !FileManager.default.fileExists(atPath: target.path) else {
                return (nil, canonicalError(
                    code: "INVALID_FILE_PATH", category: "validation",
                    message: "path must name a new file inside the workspace.",
                    field: "path"), false)
            }
            do {
                try FileManager.default.createDirectory(
                    at: target.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try (arguments["content"] as? String ?? "").write(
                    to: target, atomically: true, encoding: .utf8)
                _ = onMain { controller?.selectPage(named: "changes") }
                return (["root": root, "path": target.path], nil, true)
            } catch {
                return (nil, canonicalError(
                    code: "WORKSPACE_MUTATION_FAILED", category: "state",
                    message: error.localizedDescription), false)
            }
        }

        guard let repo = CodeGit.repoRoot(of: root) else {
            return (nil, canonicalError(
                code: "NOT_A_REPOSITORY", category: "state",
                message: "The workspace is not inside a Git repository."), false)
        }
        let error: String?
        switch operation {
        case "workspace.stage", "workspace.unstage":
            guard let path = arguments["path"] as? String, !path.isEmpty else {
                return missingCanonicalField("path", operation: operation)
            }
            error = operation == "workspace.stage"
                ? CodeGit.stage(in: repo, path: path)
                : CodeGit.unstage(in: repo, path: path)
        case "workspace.stage_all": error = CodeGit.stageAll(in: repo)
        case "workspace.commit":
            guard let message = (arguments["message"] as? String)?.nilIfBlank else {
                return missingCanonicalField("message", operation: operation)
            }
            error = CodeGit.commit(in: repo, message: message)
        case "workspace.branch_checkout":
            guard let branch = (arguments["branch"] as? String)?.nilIfBlank else {
                return missingCanonicalField("branch", operation: operation)
            }
            guard CodeGit.branches(in: repo).contains(branch) else {
                return (nil, canonicalError(
                    code: "BRANCH_NOT_FOUND", category: "not_found",
                    message: "No local branch is named \(branch).", field: "branch"), false)
            }
            error = CodeGit.checkout(in: repo, branch: branch)
        default:
            return (nil, canonicalError(
                code: "UNKNOWN_OPERATION", category: "validation",
                message: "Unknown workspace operation \(operation)."), false)
        }
        guard let error else {
            _ = onMain { controller?.selectPage(named: "changes") }
            return (canonicalWorkspaceSnapshot(["workspace": root]).value, nil, true)
        }
        return (nil, canonicalError(
            code: "WORKSPACE_MUTATION_FAILED", category: "state",
            message: error), false)
    }

    private func canonicalSurfaceSnapshot() -> [[String: Any]] {
        var values = surfaceWindows.map { id, window in
            ["surfaceId": id, "title": window.title, "target": "window",
             "visible": window.isVisible] as [String: Any]
        }
        for records in utilityPanels.values {
            for record in records where record.surface != nil {
                values.append([
                    "surfaceId": record.ledgerID,
                    "title": record.pane.paneHeader.title,
                    "target": "split",
                    "paneId": collaborationEndpoint(for: record.pane).id,
                    "visible": record.pane.window?.isVisible == true,
                ])
            }
        }
        return values.sorted {
            ($0["surfaceId"] as? String ?? "") < ($1["surfaceId"] as? String ?? "")
        }
    }

    private func canonicalSemanticExecution(
        changed: Bool,
        _ operation: @escaping @MainActor () async throws -> Any
    ) -> CanonicalActionExecution {
        guard !Thread.isMainThread else {
            return (nil, canonicalError(
                code: "ASYNC_OPERATION_UNAVAILABLE", category: "state",
                message: "This semantic operation cannot synchronously block AppKit.",
                remediation: "Invoke it through the Infinitty app-control transport."), false)
        }
        let box = CanonicalAsyncResultBox()
        let completed = DispatchSemaphore(value: 0)
        Task { @MainActor in
            do { box.set(.success(try await operation())) }
            catch { box.set(.failure(error)) }
            completed.signal()
        }
        guard completed.wait(timeout: .now() + 15) == .success,
              let result = box.get() else {
            return (nil, canonicalTimeoutError(), false)
        }
        switch result {
        case .success(let value):
            if let text = value as? String, text.hasPrefix("Error:") {
                return (nil, canonicalError(
                    code: "SEMANTIC_OPERATION_FAILED", category: "state",
                    message: String(text.dropFirst("Error:".count))
                        .trimmingCharacters(in: .whitespaces)), false)
            }
            return (value, nil, changed)
        case .failure(let error):
            return (nil, canonicalError(
                code: "SEMANTIC_OPERATION_FAILED", category: "state",
                message: error.localizedDescription), false)
        }
    }

    private func canonicalPetSnapshot() -> [String: Any] {
        var names = Set<String>()
        if Pet.resolveImagePath("infinitty") != nil { names.insert("infinitty") }
        let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"]
            ?? NSString(string: "~/.codex").expandingTildeInPath
        let directory = URL(fileURLWithPath: codexHome, isDirectory: true)
            .appendingPathComponent("pets", isDirectory: true)
        if let entries = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]) {
            for entry in entries where Pet.resolveImagePath(entry.path) != nil {
                names.insert(entry.lastPathComponent)
            }
        }
        return [
            "available": names.sorted(),
            "selected": config.pet ?? NSNull(),
            "visibility": config.petHidden ? "hidden" : "shown",
            "mode": config.petMode,
            "scale": Double(config.petScale),
        ]
    }

    private func applyCanonicalPetChange(
        _ mutate: () -> Bool
    ) -> CanonicalActionExecution {
        let previous = config
        let changed = mutate()
        guard changed else { return (canonicalPetSnapshot(), nil, false) }
        do {
            try config.saveAll()
            refreshPets()
            return (canonicalPetSnapshot(), nil, true)
        } catch {
            config = previous
            return (nil, canonicalError(
                code: "SETTINGS_WRITE_FAILED", category: "state",
                message: error.localizedDescription,
                remediation: "Check config file permissions and retry."), false)
        }
    }

    private func canonicalSettingsSnapshot() -> [String: Any] {
        func optional(_ value: String?) -> Any { value ?? NSNull() }
        func color(_ value: UInt32?) -> Any {
            value.map { String(format: "#%06X", $0) } ?? NSNull()
        }
        return [
            "font_name": optional(config.fontName),
            "font_style": optional(config.fontStyle),
            "font_thicken": config.fontThicken,
            "font_size": Double(config.fontSize), "margin": Double(config.margin),
            "line_spacing": Double(config.lineSpacing), "kerning": Double(config.kerning),
            "cell_width_extra": Double(config.cellWidthExtra),
            "cell_height_extra": Double(config.cellHeightExtra),
            "foreground": color(config.foreground), "background": color(config.background),
            "cursor_color": color(config.cursorColor),
            "selection_background": color(config.selectionBackground),
            "accent_color": color(config.accentColor),
            "interface_font_name": optional(config.interfaceFontName),
            "interface_font_style": optional(config.interfaceFontStyle),
            "interface_font_size": Double(config.interfaceFontSize),
            "traffic_lights": config.trafficLights,
            "pet": optional(config.pet), "pet_scale": Double(config.petScale),
            "pet_mode": config.petMode, "pet_hidden": config.petHidden,
            "background_opacity": Double(config.backgroundOpacity),
            "background_blur_radius": Double(config.backgroundBlurRadius),
            "notch": config.notch, "notch_display": config.notchDisplay,
            "markdown_command": config.markdownCommand,
            "markdown_render": config.markdownRender, "auto_update": config.autoUpdate,
            "quick_terminal_key": optional(config.quickTerminalKey),
            "quick_terminal_screen": config.quickTerminalScreen.rawValue,
            "quick_terminal_autohide": config.quickTerminalAutohide,
            "quick_terminal_animation_duration": config.quickTerminalAnimationDuration,
            "hints": config.hints, "hint_command": optional(config.hintCommand),
            "ai_base_url": optional(config.aiBaseURL), "ai_model": optional(config.aiModel),
            "ai_provider": config.aiProvider,
            "claude_model": optional(config.claudeModel),
            "codex_model": optional(config.codexModel),
            "opencode_model": optional(config.opencodeModel),
            "hermes_model": optional(config.hermesModel), "amp_model": optional(config.ampModel),
            "ai_turn_timeout": config.aiTurnTimeout ?? NSNull(),
            "ai_approval_timeout": config.aiApprovalTimeout ?? NSNull(),
            "ai_approval_timeout_action": config.aiApprovalTimeoutAction,
            "ai_permission_mode": config.aiPermissionMode,
            "recent_custom_models": config.recentCustomModels,
            "mcp_auto_register": config.mcpAutoRegister,
            "agent_glow": config.agentGlow, "side_tabs": config.sideTabs,
            "option_as_alt": config.optionAsAlt,
        ]
    }

    /// These settings define the authority available to model-driven callers.
    /// The v1 command envelope has no trusted-user principal or signed approval
    /// receipt, so canonical app-control must never change them directly.
    private func canonicalSensitiveSettingKeys(
        in arguments: [String: Any]
    ) -> Set<String> {
        let values = (arguments["values"] as? [String: Any])
            ?? (arguments["settings"] as? [String: Any]) ?? [:]
        let protected: Set<String> = [
            "ai_permission_mode",
            "ai_approval_timeout_action",
            "mcp_auto_register",
            "hint_command",
            "markdown_command",
            "ai_base_url",
        ]
        return protected.intersection(values.keys)
    }

    private func applyCanonicalSettings(
        _ values: [String: Any], persist: Bool = true
    ) -> CanonicalActionExecution {
        var staged = config
        func invalid(_ key: String, _ expectation: String) -> CanonicalActionExecution {
            (nil, canonicalError(
                code: "INVALID_SETTING", category: "validation",
                message: "\(key) must be \(expectation).", field: key), false)
        }
        func string(_ value: Any) -> String? { value as? String }
        func optionalString(_ value: Any) -> String? {
            value is NSNull ? "" : value as? String
        }
        func number(_ value: Any) -> Double? { (value as? NSNumber)?.doubleValue }
        func color(_ value: Any) -> UInt32?? {
            if value is NSNull { return .some(nil) }
            guard var text = value as? String else { return nil }
            if text.hasPrefix("#") { text.removeFirst() }
            guard text.count == 6, let parsed = UInt32(text, radix: 16) else { return nil }
            return .some(parsed)
        }
        let known = Set(canonicalSettingsSnapshot().keys)
        if let unknown = values.keys.first(where: { !known.contains($0) }) {
            return (nil, canonicalError(
                code: "UNKNOWN_SETTING", category: "validation",
                message: "Unknown setting key \(unknown).", field: unknown), false)
        }
        for (key, value) in values {
            switch key {
            case "font_name": guard let v = optionalString(value) else { return invalid(key, "a string or null") }; staged.fontName = v.nilIfBlank
            case "font_style": guard let v = optionalString(value) else { return invalid(key, "a string or null") }; staged.fontStyle = v.nilIfBlank
            case "font_thicken": guard let v = value as? Bool else { return invalid(key, "a boolean") }; staged.fontThicken = v
            case "font_size": guard let v = number(value), (6...72).contains(v) else { return invalid(key, "a number from 6 through 72") }; staged.fontSize = CGFloat(v)
            case "margin": guard let v = number(value), (0...100).contains(v) else { return invalid(key, "a number from 0 through 100") }; staged.margin = CGFloat(v)
            case "line_spacing": guard let v = number(value), (0.5...3).contains(v) else { return invalid(key, "a number from 0.5 through 3") }; staged.lineSpacing = CGFloat(v)
            case "kerning": guard let v = number(value), (0.5...3).contains(v) else { return invalid(key, "a number from 0.5 through 3") }; staged.kerning = CGFloat(v)
            case "cell_width_extra": guard let v = number(value), (-20...20).contains(v) else { return invalid(key, "a number from -20 through 20") }; staged.cellWidthExtra = CGFloat(v)
            case "cell_height_extra": guard let v = number(value), (-20...20).contains(v) else { return invalid(key, "a number from -20 through 20") }; staged.cellHeightExtra = CGFloat(v)
            case "foreground", "background", "cursor_color", "selection_background", "accent_color":
                guard let parsed = color(value) else { return invalid(key, "#RRGGBB or null") }
                switch key {
                case "foreground": staged.foreground = parsed
                case "background": staged.background = parsed
                case "cursor_color": staged.cursorColor = parsed
                case "selection_background": staged.selectionBackground = parsed
                default: staged.accentColor = parsed
                }
            case "interface_font_name": guard let v = optionalString(value) else { return invalid(key, "a string or null") }; staged.interfaceFontName = v.nilIfBlank
            case "interface_font_style": guard let v = optionalString(value) else { return invalid(key, "a string or null") }; staged.interfaceFontStyle = v.nilIfBlank
            case "interface_font_size": guard let v = number(value), (11...22).contains(v) else { return invalid(key, "a number from 11 through 22") }; staged.interfaceFontSize = CGFloat(v)
            case "traffic_lights": guard let v = string(value), ["circle", "square", "rectangle", "diamond"].contains(v) else { return invalid(key, "circle, square, rectangle, or diamond") }; staged.trafficLights = v
            case "pet": guard let v = optionalString(value) else { return invalid(key, "a string or null") }; if let pet = v.nilIfBlank, Pet.resolveImagePath(pet) == nil { return invalid(key, "an installed pet name or null") }; staged.pet = v.nilIfBlank
            case "pet_scale": guard let v = number(value), (0.1...2).contains(v) else { return invalid(key, "a number from 0.1 through 2") }; staged.petScale = CGFloat(v)
            case "pet_mode": guard let v = string(value), ["window", "pane"].contains(v) else { return invalid(key, "window or pane") }; staged.petMode = v
            case "pet_hidden": guard let v = value as? Bool else { return invalid(key, "a boolean") }; staged.petHidden = v
            case "background_opacity": guard let v = number(value), (0...1).contains(v) else { return invalid(key, "a number from 0 through 1") }; staged.backgroundOpacity = CGFloat(v)
            case "background_blur_radius": guard let v = number(value), (0...100).contains(v) else { return invalid(key, "a number from 0 through 100") }; staged.backgroundBlurRadius = CGFloat(v)
            case "notch": guard let v = value as? Bool else { return invalid(key, "a boolean") }; staged.notch = v
            case "notch_display": guard let v = string(value), ["builtin", "external", "primary", "all"].contains(v) else { return invalid(key, "builtin, external, primary, or all") }; staged.notchDisplay = v
            case "markdown_command": guard let v = string(value), !v.isEmpty else { return invalid(key, "a non-empty string") }; staged.markdownCommand = v
            case "markdown_render": guard let v = string(value), ["off", "auto"].contains(v) else { return invalid(key, "off or auto") }; staged.markdownRender = v
            case "auto_update": guard let v = string(value), ["check", "off"].contains(v) else { return invalid(key, "check or off") }; staged.autoUpdate = v
            case "quick_terminal_key": guard let v = optionalString(value), v.isEmpty || GlobalHotKeySpec.parse(v) != nil else { return invalid(key, "a valid shortcut string or null") }; staged.quickTerminalKey = v.nilIfBlank
            case "quick_terminal_screen": guard let v = string(value), let screen = QuickTerminalScreen(rawValue: v) else { return invalid(key, "a supported screen selector") }; staged.quickTerminalScreen = screen
            case "quick_terminal_autohide": guard let v = value as? Bool else { return invalid(key, "a boolean") }; staged.quickTerminalAutohide = v
            case "quick_terminal_animation_duration": guard let v = number(value), (0...5).contains(v) else { return invalid(key, "a number from 0 through 5") }; staged.quickTerminalAnimationDuration = v
            case "hints": guard let v = value as? Bool else { return invalid(key, "a boolean") }; staged.hints = v
            case "hint_command": guard let v = optionalString(value) else { return invalid(key, "a string or null") }; staged.hintCommand = v.nilIfBlank
            case "ai_base_url": guard let v = optionalString(value) else { return invalid(key, "a string or null") }; staged.aiBaseURL = v.nilIfBlank
            case "ai_model": guard let v = optionalString(value) else { return invalid(key, "a string or null") }; staged.aiModel = v.nilIfBlank
            case "ai_provider": guard let v = string(value), ["auto", "apple", "codex", "claude", "opencode", "hermes", "amp"].contains(v) else { return invalid(key, "a supported provider") }; staged.aiProvider = v
            case "claude_model", "codex_model", "opencode_model", "hermes_model", "amp_model":
                guard let v = optionalString(value) else { return invalid(key, "a string or null") }
                switch key { case "claude_model": staged.claudeModel = v.nilIfBlank; case "codex_model": staged.codexModel = v.nilIfBlank; case "opencode_model": staged.opencodeModel = v.nilIfBlank; case "hermes_model": staged.hermesModel = v.nilIfBlank; default: staged.ampModel = v.nilIfBlank }
            case "ai_turn_timeout": guard value is NSNull || number(value) != nil else { return invalid(key, "a number or null") }; staged.aiTurnTimeout = value is NSNull ? nil : number(value)
            case "ai_approval_timeout": guard value is NSNull || number(value) != nil else { return invalid(key, "a number or null") }; staged.aiApprovalTimeout = value is NSNull ? nil : number(value)
            case "ai_approval_timeout_action": guard let v = string(value), ["deny", "cancel", "allow-once", "allow-session"].contains(v) else { return invalid(key, "a supported timeout action") }; staged.aiApprovalTimeoutAction = v
            case "ai_permission_mode": guard let v = string(value), AssistantPermissionMode(rawValue: v) != nil else { return invalid(key, "ask, auto, always, or yolo") }; staged.aiPermissionMode = v
            case "recent_custom_models": guard let v = value as? [String], v.count <= 50, v.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 256 }) else { return invalid(key, "up to 50 model strings") }; staged.recentCustomModels = v
            case "mcp_auto_register": guard let v = value as? Bool else { return invalid(key, "a boolean") }; staged.mcpAutoRegister = v
            case "agent_glow": guard let v = value as? Bool else { return invalid(key, "a boolean") }; staged.agentGlow = v
            case "side_tabs": guard let v = value as? Bool else { return invalid(key, "a boolean") }; staged.sideTabs = v
            case "option_as_alt": guard let v = string(value), ["true", "false", "left", "right"].contains(v) else { return invalid(key, "true, false, left, or right") }; staged.optionAsAlt = v
            default: return invalid(key, "a supported value")
            }
        }
        guard staged != config else { return (canonicalSettingsSnapshot(), nil, false) }
        if !persist { return (["validated": true], nil, false) }
        do {
            try staged.saveAll()
            config = staged
            reloadConfig()
            return (canonicalSettingsSnapshot(), nil, true)
        } catch {
            return (nil, canonicalError(
                code: "SETTINGS_WRITE_FAILED", category: "state",
                message: error.localizedDescription), false)
        }
    }

    private var canonicalHandledOperationNames: Set<String> {
        [
            "capabilities.list", "app.snapshot", "pane.list",
            "window.create", "window.focus", "window.minimize", "window.close",
            "window.geometry_set", "tab.create", "tab.select", "tab.rename",
            "tab.pin", "tab.unpin", "tab.close",
            "pane.create", "pane.split", "pane.focus", "pane.move",
            "pane.zoom_set", "pane.resize", "pane.close", "pane.rename",
            "quick_terminal.visibility_set",
            "terminal.capture", "terminal.history", "terminal.last_output",
            "terminal.last_command", "terminal.exit_code", "terminal.send",
            "terminal.run", "terminal.cancel", "terminal.reset",
            "browser.list", "browser.snapshot", "browser.screenshot",
            "browser.open", "browser.navigate", "browser.click", "browser.type",
            "browser.press", "browser.scroll",
            "chat.list", "chat.snapshot", "chat.create", "chat.submit",
            "chat.new_thread", "chat.focus", "chat.close", "chat.cancel",
            "chat.select_thread", "chat.rename", "chat.workspace_set",
            "chat.model_set", "chat.effort_set", "chat.todos_get",
            "chat.todos_set", "chat.todo_update",
            "channel.snapshot", "channel.audit_query", "channel.audit_verify",
            "channel.context", "channel.register", "channel.unregister",
            "channel.link", "channel.role_assign", "channel.post",
            "channel.propose", "channel.apply", "channel.audit_export",
            "workspace.snapshot", "workspace.todos_get", "workspace.todos_set",
            "workspace.sidebar_visibility_set", "workspace.page_select",
            "workspace.folder_open", "workspace.diff_mode_set",
            "workspace.stage", "workspace.unstage", "workspace.stage_all",
            "workspace.commit", "workspace.branch_checkout", "workspace.file_create",
            "surface.list", "surface.present", "surface.close",
            "presence.cursor_set", "presence.cursor_remove",
            "presence.annotation_add", "presence.annotation_clear",
            "presence.activity_show", "presence.agent_park",
            "presence.agent_update", "presence.agent_dismiss",
            "system.settings_open", "system.about_open", "system.permission_open",
            "system.permission_status", "system.permission_request",
            "system.accessibility_audit",
            "system.config_reload", "system.voice_set", "system.updates_check",
            "system.app_quit", "system.settings_get", "system.settings_set",
            "system.pet_list", "system.pet_select", "system.pet_visibility_set",
            "system.pet_mode_set", "system.pet_scale_set",
        ]
    }

    private var canonicalUnavailableOperationReasons: [String: String] {
        [
            "browser.back": "Browser history navigation has no versioned automation seam.",
            "browser.forward": "Browser history navigation has no versioned automation seam.",
            "browser.reload": "Browser reload has no versioned automation seam.",
            "browser.stop": "Browser load cancellation has no versioned automation seam.",
            "browser.viewport_set": "Browser viewport selection is currently UI-only.",
            "browser.annotation_add": "Browser annotation editing is currently UI-only.",
            "browser.annotation_update": "Browser annotation editing is currently UI-only.",
            "browser.annotation_delete": "Browser annotation editing is currently UI-only.",
            "browser.annotation_clear": "Browser annotation editing is currently UI-only.",
            "browser.annotation_send": "Browser annotation handoff is currently UI-only.",
            "browser.site_access_set": "Browser site-access mutation is currently UI-only.",
            "chat.provider_set": "A live Chat cannot switch provider in place; provider selection is authoritative only when creating a new Chat.",
            "workspace.refresh": "Files refresh has no non-interactive controller seam.",
            "surface.update": "Agent surfaces are immutable after presentation.",
            "event.poll": "App events are stream-only; the server has no bounded replay buffer.",
        ]
    }

    private func canonicalCapabilitySnapshot() -> [String: Any] {
        [
            "v": 1,
            "instanceId": collaborationInstanceID,
            "domains": InfinittyCommandDomain.allCases.map(\.rawValue),
            "operations": InfinittyCommandOperationCatalog.all.map(\.name)
                .filter(canonicalHandledOperationNames.contains),
            "limits": ["maximumActions": 32, "maximumReplayEntries": 256],
        ]
    }

    private func canonicalWindowSnapshot() -> [[String: Any]] {
        let standard = NSApp.windows.filter {
            $0.tabbingIdentifier == "infinitty" && $0 !== quickTerminal.window
        }
        var seen = Set<ObjectIdentifier>()
        return standard.compactMap { window in
            let group = window.tabGroup
            let key = group.map(ObjectIdentifier.init) ?? ObjectIdentifier(window)
            guard seen.insert(key).inserted else { return nil }
            return canonicalWindowDescriptor(for: window)
        }
    }

    private func canonicalTabSnapshot() -> [[String: Any]] {
        NSApp.windows.filter {
            $0.tabbingIdentifier == "infinitty" && $0 !== quickTerminal.window
        }
            .map { canonicalTabDescriptor($0, selected: selectedTabWindow(for: $0) === $0) }
    }

    private func canonicalWindowDescriptor(for member: NSWindow) -> [String: Any] {
        let tabs = tabWindows(for: member)
        let selected = selectedTabWindow(for: member)
        return [
            "windowId": canonicalWindowID(selected),
            "title": selected.title,
            "key": selected === NSApp.keyWindow,
            "visible": selected.isVisible,
            "minimized": selected.isMiniaturized,
            "frame": canonicalFrame(selected.frame),
            "tabs": tabs.map {
                canonicalTabDescriptor($0, selected: $0 === selected)
            },
        ]
    }

    private func canonicalTabDescriptor(
        _ window: NSWindow, selected: Bool
    ) -> [String: Any] {
        [
            "tabId": canonicalTabID(window),
            "windowId": canonicalWindowID(window),
            "title": tabTitle(for: window),
            "selected": selected,
            "pinned": tabPins[ObjectIdentifier(window)] != nil,
            "paneIds": paneLeafViews(in: window).map { paneLedgerPaneID(for: $0) },
        ]
    }

    private func canonicalWindowID(_ window: NSWindow) -> String {
        let tabs = tabWindows(for: window)
        return canonicalWindowID(forTabKeys: tabs.map(ObjectIdentifier.init))
    }

    private func canonicalWindowID(forTabKeys keys: [ObjectIdentifier]) -> String {
        if let existing = keys.compactMap({ canonicalWindowIDsByTab[$0] }).first {
            for key in keys { canonicalWindowIDsByTab[key] = existing }
            return existing
        }
        let id = "window-\(nextCanonicalWindowID)"
        nextCanonicalWindowID += 1
        for key in keys { canonicalWindowIDsByTab[key] = id }
        return id
    }

    private func canonicalWindow(withID id: String) -> NSWindow? {
        let windows = NSApplication.shared.windows.filter {
            $0.tabbingIdentifier == "infinitty" && $0 !== quickTerminal.window
        }
        return windows.first { canonicalWindowID($0) == id }
    }

    private func canonicalTabID(_ window: NSWindow) -> String {
        paneLedgerTabIDs[ObjectIdentifier(window)] ?? "tab-\(window.windowNumber)"
    }

    private func canonicalTab(withID id: String) -> NSWindow? {
        NSApplication.shared.windows.first {
            $0.tabbingIdentifier == "infinitty"
                && $0 !== quickTerminal.window
                && canonicalTabID($0) == id
        }
    }

    private func canonicalTerminalSession(withHandle handle: String) -> TerminalSession? {
        guard let pane = controlPane(withHandle: handle) else { return nil }
        return sessions.first { $0.view === pane }
    }

    private func canonicalFocusedPaneID() -> String? {
        guard let window = standardKeyWindow(),
              let pane = focusedPaneLeaf(in: window) else { return nil }
        return paneLedgerPaneID(for: pane)
    }

    private func canonicalFocusedBrowserURL() -> String? {
        guard let window = standardKeyWindow(),
              let pane = focusedPaneLeaf(in: window) as? UtilityPaneView,
              let browser = utilityRecord(forPane: pane)?.browser else { return nil }
        return browser.controlState()["url"] as? String
    }

    private func canonicalResourceExists(_ id: String) -> Bool {
        controlPane(withHandle: id) != nil
            || canonicalWindow(withID: id) != nil
            || canonicalTab(withID: id) != nil
    }

    private func canonicalResourceNotFound(
        _ resource: String, id: String
    ) -> CanonicalActionExecution {
        (nil, canonicalError(
            code: "\(resource.uppercased().replacingOccurrences(of: " ", with: "_"))_NOT_FOUND",
            category: "not_found",
            message: "No \(resource) has id \(id).",
            remediation: "List current resources and retry with a live stable id."), false)
    }

    private func missingCanonicalField(
        _ field: String, operation: String
    ) -> CanonicalActionExecution {
        (nil, canonicalError(
            code: "MISSING_FIELD", category: "validation",
            message: "\(field) is required for \(operation).", field: field), false)
    }

    private func canonicalRequestedFrame(_ arguments: [String: Any]) -> NSRect? {
        let source = arguments["frame"] as? [String: Any] ?? arguments
        func number(_ key: String) -> Double? {
            (source[key] as? NSNumber)?.doubleValue
        }
        guard let x = number("x"), let y = number("y"),
              let width = number("width"), let height = number("height"),
              x.isFinite, y.isFinite, width.isFinite, height.isFinite,
              width > 0, height > 0 else { return nil }
        return NSRect(x: x, y: y, width: width, height: height)
    }

    private func canonicalFrame(_ rect: NSRect) -> [String: Any] {
        [
            "x": Int(rect.minX.rounded()), "y": Int(rect.minY.rounded()),
            "width": Int(rect.width.rounded()), "height": Int(rect.height.rounded()),
        ]
    }

    private func canonicalError(
        code: String, category: String, message: String,
        field: String? = nil, remediation: String? = nil
    ) -> [String: Any] {
        let normalizedCategory: String
        switch category {
        case "state", "precondition": normalizedCategory = "conflict"
        default: normalizedCategory = category
        }
        var error: [String: Any] = [
            "code": code, "category": normalizedCategory, "message": message,
            "retryable": normalizedCategory == "conflict" || normalizedCategory == "timeout",
        ]
        if let field { error["field"] = field }
        if let remediation { error["remediation"] = remediation }
        return error
    }

    private func canonicalTimeoutError() -> [String: Any] {
        canonicalError(
            code: "MAIN_ACTOR_TIMEOUT", category: "state",
            message: "Infinitty did not complete the UI command before its deadline.",
            remediation: "Retry after the current modal UI operation finishes.")
    }

    private func canonicalCommandResponse(
        requestID: String, revision: UInt64, results: [[String: Any]],
        partial: Bool, error: [String: Any]?
    ) -> String {
        var object: [String: Any] = [
            "v": 1, "ok": error == nil, "requestId": requestID,
            "replayed": false, "partial": partial,
            "revision": NSNumber(value: revision), "results": results,
            "warnings": [[
                "code": "CANONICAL_REVISION_SCOPE",
                "message": "revision advances for mutations completed through the canonical command dispatcher; unrelated UI changes are outside this counter.",
            ]],
        ]
        if let error { object["error"] = error }
        let data = (try? JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]))
            ?? Data(#"{"v":1,"ok":false}"#.utf8)
        return String(decoding: data, as: UTF8.self)
    }

    private func canonicalResponseMarkingReplay(_ response: String) -> String {
        guard let data = response.data(using: .utf8),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return response }
        object["replayed"] = true
        let encoded = (try? JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes])) ?? data
        return String(decoding: encoded, as: UTF8.self)
    }

    private func canonicalFingerprint(_ request: [String: Any]) -> String {
        var value = request
        value.removeValue(forKey: "requestId")
        let data = (try? JSONSerialization.data(
            withJSONObject: value,
            options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return data.base64EncodedString()
    }

    private func currentAppCommandRevision() -> UInt64 {
        appCommandStateLock.lock()
        defer { appCommandStateLock.unlock() }
        return appCommandRevision
    }

    private func advanceAppCommandRevision() -> UInt64 {
        appCommandStateLock.lock()
        defer { appCommandStateLock.unlock() }
        appCommandRevision &+= 1
        return appCommandRevision
    }

    private func cacheCanonicalResponse(
        _ response: String, fingerprint: String, key: String
    ) {
        appCommandStateLock.lock()
        defer { appCommandStateLock.unlock() }
        appCommandReplays[key] = (fingerprint, response)
        appCommandReplayOrder.removeAll { $0 == key }
        appCommandReplayOrder.append(key)
        while appCommandReplayOrder.count > Self.maximumAppCommandReplays {
            appCommandReplays.removeValue(forKey: appCommandReplayOrder.removeFirst())
        }
    }

    private func handleAppRequest(_ request: String) -> String {
        let parts = request.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
        let cmd = parts.first.map(String.init) ?? ""
        let arg = parts.count > 1 ? String(parts[1]) : ""

        func paneAndText(_ arg: String) -> (TerminalSession, String)? {
            let sub = arg.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            guard let first = sub.first, let id = Int(first),
                  let s = session(withID: id) else { return nil }
            return (s, sub.count > 1 ? String(sub[1]) : "")
        }

        func controlHandleAndText(_ arg: String) -> (String, String)? {
            let sub = arg.split(
                separator: " ",
                maxSplits: 1,
                omittingEmptySubsequences: false)
            guard let first = sub.first, !first.isEmpty else { return nil }
            return (
                String(first),
                sub.count > 1 ? String(sub[1]) : "")
        }

        switch cmd {
        case "ping":
            return "pong"
        case "version":
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
                ?? "dev"
            return "infinitty \(version)"
        case "instance":
            let descriptor: [String: Any] = [
                "id": collaborationInstanceID,
                "pid": Int(getpid()),
                "socket": appControl.path,
                "protocolVersion": 1,
            ]
            let data = (try? JSONSerialization.data(withJSONObject: descriptor))
                ?? Data("{}".utf8)
            return String(decoding: data, as: UTF8.self)
        case "app":
            return handleCanonicalAppCommand(arg)
        case "browser":
            return handleBrowserControl(arg)
        case "chat":
            return handleChatControl(arg)
        case "channel":
            return handleCollaborationControl(arg)
        case "audit":
            return collaborationCoordinator.executeAudit(arg)
        case "channel-panel":
            return handleChannelPanelControl(arg)
        case "channel-project":
            if let snapshot = CollaborationCoordinatorClient.projectedSnapshot(
                from: arg)
            {
                DispatchQueue.main.async { [weak self] in
                    self?.applyCollaborationProjection(snapshot)
                }
                return "ok"
            }
            return "error: invalid Channel projection"
        case "list":
            let panes = onMain { () -> [[String: Any]] in
                let key = NSApp.keyWindow
                return self.liveCollaborationPanes().compactMap { pane in
                    let endpoint = self.collaborationEndpoint(for: pane)
                    var descriptor: [String: Any] = [
                        "id": endpoint.id,
                        "title": endpoint.label,
                        "windowTitle": pane.window?.title ?? "",
                        "focused": key?.firstResponder === pane,
                        "kind": endpoint.kind.rawValue,
                        "channelEndpoint": [
                            "id": endpoint.id,
                            "kind": endpoint.kind.rawValue,
                            "label": endpoint.label,
                            "participantID": endpoint.participantID ?? "",
                            "instanceID": endpoint.instanceID ?? "",
                        ],
                    ]

                    // Layout and visibility. An agent that is going to point at
                    // something, or reason about what the person is looking at,
                    // needs to know which panes are actually on screen — a pane
                    // in a background tab or a miniaturized window is not.
                    let window = pane.window
                    let onScreen = (window?.isVisible ?? false)
                        && !(window?.isMiniaturized ?? true)
                    descriptor["visible"] = onScreen
                        && !pane.isHiddenOrHasHiddenAncestor
                        && pane.alphaValue > 0.01
                    descriptor["windowIsKey"] = window === key
                    if let content = window?.contentView {
                        var rect = pane.convert(pane.bounds, to: content)
                        // Report in the same top-left space infinitty_cursor uses.
                        if !content.isFlipped {
                            rect.origin.y = content.bounds.height - rect.maxY
                        }
                        descriptor["frame"] = [
                            "x": Int(rect.minX.rounded()),
                            "y": Int(rect.minY.rounded()),
                            "width": Int(rect.width.rounded()),
                            "height": Int(rect.height.rounded()),
                        ]
                    }

                    if let terminal = pane as? TerminalView,
                       let session = self.sessions.first(where: {
                           $0.view === terminal
                       })
                    {
                        // Preserve the legacy numeric terminal handle while
                        // exposing every utility pane through the same list.
                        descriptor["id"] = session.id
                        descriptor["terminalSessionID"] = session.id
                        descriptor["cols"] = session.terminal.cols
                        descriptor["rows"] = session.terminal.rows
                        descriptor["socket"] = session.control.path
                        // What is actually running in the pane right now, so an
                        // agent does not have to guess from the title.
                        if let process = session.processTracker?.current {
                            descriptor["running"] = process.displayName
                            descriptor["runningPID"] = Int(process.pid)
                        }
                        if let cwd = session.processTracker?.currentCwd {
                            descriptor["cwd"] = cwd
                        }
                        if let agent = session.agentSessionName {
                            descriptor["agentSession"] = agent
                        }
                    }
                    return descriptor
                }
            } ?? []
            let data = (try? JSONSerialization.data(withJSONObject: panes)) ?? Data("[]".utf8)
            return String(decoding: data, as: UTF8.self)
        case "cursor":
            return handleAgentCursorControl(arg)
        case "new-window":
            let trimmed = arg.trimmingCharacters(in: .whitespaces)
            var cwd: String?
            if !trimmed.isEmpty {
                guard let dir = LaunchOptions.workingDirectory(from: [trimmed]) else {
                    return "error: no such directory: \(trimmed)"
                }
                cwd = dir
            }
            let id = onMain { () -> Int in
                let (window, session) = self.makeTerminalWindow(cwd: cwd)
                // orderFront, NOT makeKey: an agent creating a pane must never
                // steal keyboard focus from whatever the user is typing in.
                window.orderFront(nil)
                self.recordPaneLedgerNote(
                    in: window, reason: "tab-presented", origin: "app-control-new-window")
                session.launch()
                DispatchQueue.main.async {
                    self.refreshPets()
                    self.updateTitle(for: window)
                    self.refreshShortcutHints()
                }
                return session.id
            }
            return id.map(String.init) ?? "error: could not create window"
        case "new-tab":
            let trimmed = arg.trimmingCharacters(in: .whitespaces)
            var cwd: String?
            if !trimmed.isEmpty {
                guard let dir = LaunchOptions.workingDirectory(from: [trimmed]) else {
                    return "error: no such directory: \(trimmed)"
                }
                cwd = dir
            }
            let id = onMain { () -> Int? in
                let key = NSApp.keyWindow.flatMap {
                    $0.tabbingIdentifier == "infinitty" ? $0 : nil
                }
                guard self.canUseNativeWindowTabs,
                      let host = key ?? NSApp.windows.first(where: { $0.tabbingIdentifier == "infinitty" }) else {
                    return nil
                }
                let t0 = CFAbsoluteTimeGetCurrent()
                let (window, session) = self.makeTerminalWindow(cwd: cwd)
                let t1 = CFAbsoluteTimeGetCurrent()
                host.addTabbedWindow(window, ordered: .above)
                let t2 = CFAbsoluteTimeGetCurrent()
                self.recordPaneLedgerNote(
                    in: window, reason: "tab-joined", origin: "app-control-new-tab")
                // Do not select/key the new tab — keep the user's focus put.
                session.launch()
                self.updateRendererVisibility(in: host)
                let t3 = CFAbsoluteTimeGetCurrent()
                PaneLog.log(String(
                    format: "SOCKTAB make=%.0f addTab=%.0f launch=%.0f total=%.0f ms",
                    (t1 - t0) * 1000, (t2 - t1) * 1000, (t3 - t2) * 1000,
                    (t3 - t0) * 1000))
                DispatchQueue.main.async {
                    self.refreshPets()
                    self.updateTitle(for: window)
                    self.refreshShortcutHints()
                    self.refreshTabStrips(in: window)
                }
                return session.id
            } ?? nil
            return id.map(String.init) ?? "error: no window to attach a tab to"
        case "split":
            guard let (handle, dir) = controlHandleAndText(arg) else {
                return "error: split <id> right|left|down|up"
            }
            let direction = dir.trimmingCharacters(in: .whitespaces).lowercased()
            guard ["right", "left", "down", "up"].contains(direction) else {
                return "error: split <id> right|left|down|up"
            }
            let newID = onMain { () -> Int? in
                guard let target = self.controlPane(withHandle: handle)
                else { return nil }
                let vertical =
                    direction == "right" || direction == "left"
                let newFirst =
                    direction == "left" || direction == "up"
                if let terminal = target as? TerminalView,
                   let session = self.sessions.first(where: {
                       $0.view === terminal
                   })
                {
                    return self.split(
                        session: session,
                        vertical: vertical,
                        newFirst: newFirst)?.id
                }
                return self.splitTerminal(
                    relativeTo: target,
                    vertical: vertical,
                    newFirst: newFirst)?.id
            } ?? nil
            if let newID { return String(newID) }
            return "error: split failed"
        case "focus":
            guard let (handle, _) = controlHandleAndText(arg) else {
                return "error: focus <id>"
            }
            let focused = onMain { () -> Bool in
                if let surfaceWindow = self.surfaceWindows[handle] {
                    surfaceWindow.makeKeyAndOrderFront(nil)
                    return true
                }
                guard let pane = self.controlPane(withHandle: handle),
                      let window = pane.window
                else { return false }
                if let terminal = pane as? TerminalView,
                   let session = self.sessions.first(where: {
                       $0.view === terminal
                   })
                {
                    self.focusSession(session)
                } else {
                    self.restorePaneZoom(revealing: pane)
                    window.makeKeyAndOrderFront(nil)
                    window.makeFirstResponder(pane)
                    self.updatePaneSelection(in: window, focused: pane)
                }
                return true
            }
            return focused == true ? "ok" : "error: no such pane: \(handle)"
        case "surface":
            guard let (s, json) = paneAndText(arg),
                  !json.trimmingCharacters(in: .whitespaces).isEmpty else {
                return "error: surface <id> <json>"
            }
            switch AgentSurfaceRequest.parse(json) {
            case .failure(let error):
                return "error: \(error.message)"
            case .success(let request):
                return onMain { self.openSurfacePanel(request, for: s) }
                    ?? "error: not ready"
            }
        case "surface-close":
            let surfaceID = arg.trimmingCharacters(in: .whitespaces)
            guard !surfaceID.isEmpty else { return "error: surface-close <surface-id>" }
            let closed = onMain { () -> Bool in
                if let window = self.surfaceWindows[surfaceID] {
                    window.close()
                    return true
                }
                for win in NSApp.windows {
                    if let record = self.utilityRecords(in: win).first(
                        where: { $0.ledgerID == surfaceID && $0.surface != nil }) {
                        return self.closeUtilityPanel(record, in: win)
                    }
                }
                return false
            } ?? false
            return closed ? "ok" : "error: no such surface: \(surfaceID)"
        case "todos":
            guard let (s, json) = paneAndText(arg) else {
                return "error: todos <id> [json-array]"
            }
            let trimmed = json.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                return onMain { PaneTodoParser.encode(s.todos) } ?? "[]"
            }
            guard let todos = PaneTodoParser.parse(trimmed) else {
                return "error: todos expects a JSON array"
            }
            _ = onMain { s.setTodos(todos) }
            return "ok"
        case "close":
            guard let (handle, _) = controlHandleAndText(arg) else {
                return "error: close <id>"
            }
            let closed = onMain { () -> Bool in
                if let surfaceWindow = self.surfaceWindows[handle] {
                    surfaceWindow.close()
                    return true
                }
                guard let pane = self.controlPane(withHandle: handle)
                else { return false }
                if let terminal = pane as? TerminalView,
                   let session = self.sessions.first(where: {
                       $0.view === terminal
                   })
                {
                    if let win = session.view.window {
                        self.recordPaneLedgerNote(
                            in: win,
                            paneID: self.paneLedgerTerminalID(session),
                            reason: "close-requested",
                            origin: "app-control-close")
                    }
                    session.terminate()
                    return true
                }
                guard let record = self.utilityRecord(forPane: pane),
                      let window = pane.window ?? record.ownerWindow
                else { return false }
                return self.closeUtilityPanel(record, in: window)
            }
            if closed == true { return "ok" }
            return "error: no such pane: \(handle)"
        case "send", "send-line":
            guard let (s, text) = paneAndText(arg) else { return "error: \(cmd) <id> <text>" }
            _ = onMain { s.view.showAgentGlow() }
            s.pty.write(Array(text.utf8) + (cmd == "send-line" ? [0x0D] : []))
            return "ok"
        case "screen":
            guard let (s, _) = paneAndText(arg) else { return "error: screen <id>" }
            return s.terminal.screenText()
        case "history":
            guard let (s, text) = paneAndText(arg) else { return "error: history <id> <n>" }
            let n = min(max(Int(text.trimmingCharacters(in: .whitespaces)) ?? 100, 1), Terminal.maxScrollback)
            return s.terminal.historyText(lines: n)
        case "last-output":
            guard let (s, _) = paneAndText(arg) else { return "error: last-output <id>" }
            return s.terminal.lastCommandOutput() ?? "error: no completed command (enable OSC 133)"
        case "last-command":
            guard let (s, _) = paneAndText(arg) else { return "error: last-command <id>" }
            return s.terminal.lastCommandLine() ?? "error: no command markers (enable OSC 133)"
        case "exit-code":
            guard let (s, _) = paneAndText(arg) else { return "error: exit-code <id>" }
            if let code = s.terminal.lastExitCode() { return String(code) }
            return "error: no completed command (enable OSC 133)"
        case "run":
            // Synchronous run: type the command, wait for its OSC 133 D
            // marker, return JSON with output + exit code.
            guard let (s, text) = paneAndText(arg), !text.isEmpty else {
                return "error: run <id> <command>"
            }
            let itemID = UUID()
            let sem = DispatchSemaphore(value: 0)
            var exitCode = -1
            var commandOutput = ""
            _ = onMain {
                let item = RunCommandQueue.Item(id: itemID, command: text) { code, output in
                    exitCode = code
                    commandOutput = output
                    sem.signal()
                }
                let queue = self.runQueues[s.id] ?? RunCommandQueue()
                self.runQueues[s.id] = queue
                if queue.enqueue(item) {
                    s.view.showAgentGlow()
                    s.pty.write(Array(text.utf8) + [0x0D])
                }
            }
            guard sem.wait(timeout: .now() + 120) == .success else {
                _ = onMain {
                    if let queue = self.runQueues[s.id] {
                        let next = queue.cancelTimedOut(id: itemID)
                        if queue.isEmpty {
                            self.runQueues[s.id] = nil
                        } else if let nextCmd = next {
                            s.pty.write(Array(nextCmd.utf8) + [0x0D])
                        }
                    }
                }
                return "error: timed out waiting for completion (is OSC 133 shell integration enabled?)"
            }
            let payload: [String: Any] = [
                "exitCode": exitCode,
                "output": commandOutput,
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            return String(decoding: data, as: UTF8.self)
        case "activity":
            _ = onMain { self.notch.showCustom(text: arg) }
            return "ok"
        case "toggle-quick-terminal":
            _ = onMain { self.quickTerminal.toggle() }
            return "ok"
        case "toggle-sidebar":
            let toggled = onMain { () -> Bool in
                guard let win = NSApp.keyWindow
                    ?? NSApp.windows.first(where: { $0.tabbingIdentifier == "infinitty" })
                else { return false }
                return self.toggleCodeView(in: win)
            } ?? false
            return toggled ? "ok" : "error: could not toggle sidebar"
        case "sidebar":
            // Compatibility surface: sidebar show|hide|toggle now controls
            // the Files pane, whose internal switch includes Changes.
            let action = arg.trimmingCharacters(in: .whitespaces).lowercased()
            guard ["show", "hide", "toggle", ""].contains(action) else {
                return "error: sidebar show|hide|toggle"
            }
            let changed = onMain { () -> Bool in
                guard let win = NSApp.keyWindow
                    ?? NSApp.windows.first(where: { $0.tabbingIdentifier == "infinitty" })
                else { return false }
                switch action {
                case "show":
                    return self.openCodeView(in: win) != nil
                case "hide":
                    guard self.utilityRecord(.files, in: win) != nil else { return true }
                    return self.toggleCodeView(in: win)
                default:
                    return self.toggleCodeView(in: win)
                }
            } ?? false
            return changed ? "ok" : "error: could not update sidebar"
        case "sidebar-tab":
            // Compatibility command: Files/Changes share one pane; Chat owns
            // its own independent pane.
            let name = arg.trimmingCharacters(in: .whitespaces).lowercased()
            guard ["files", "changes", "git", "chat"].contains(name) else {
                return "error: sidebar-tab files|changes|chat"
            }
            let ok = onMain { () -> Bool in
                guard let win = NSApp.keyWindow
                    ?? NSApp.windows.first(where: { $0.tabbingIdentifier == "infinitty" })
                else { return false }
                if name == "chat" { return self.openUtilityPanel(.chat, in: win) != nil }
                guard let controller = self.openCodeView(in: win) else { return false }
                return controller.selectPage(named: name)
            } ?? false
            return ok ? "ok" : "error: could not switch sidebar tab"
        case "chat-model", "chat-effort":
            // chat-model <name> | chat-effort <auto|low|medium|high> — let the
            // agent change its own chat model / reasoning depth. Opens the
            // sidebar chat first so the composer exists.
            let value = arg.trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { return "error: \(cmd) <value>" }
            let ok = onMain { () -> Bool in
                guard let win = NSApp.keyWindow
                    ?? NSApp.windows.first(where: { $0.tabbingIdentifier == "infinitty" }),
                      let controller = self.openUtilityPanel(.chat, in: win)?.controller
                else { return false }
                return cmd == "chat-model"
                    ? controller.setChatModel(value)
                    : controller.setChatEffort(value)
            } ?? false
            return ok ? "ok" : "error: no match for \(cmd) '\(value)'"
        default:
            return "error: unknown command '\(cmd)' (ping | version | list | new-window | new-tab | "
                + "split | focus | close | send | send-line | screen | history | last-output | "
                + "last-command | exit-code | run | activity | toggle-quick-terminal | toggle-sidebar | "
                + "sidebar | sidebar-tab | chat | chat-model | chat-effort | browser | channel | "
                + "channel-panel | subscribe)"
        }
    }

    // MARK: - config reload

    private func configureQuickTerminalHotKey() {
        guard let value = config.quickTerminalKey, !value.isEmpty else {
            quickTerminalHotKey = nil
            return
        }
        guard let spec = GlobalHotKeySpec.parse(value) else {
            quickTerminalHotKey = nil
            let message = "infinitty: invalid quick-terminal-key '\(value)'\n"
            FileHandle.standardError.write(Data(message.utf8))
            return
        }
        // Config reloads fire on every file write; keep the live Carbon
        // registration when the shortcut is unchanged.
        if quickTerminalHotKey?.spec == spec { return }
        quickTerminalHotKey = nil // unregister before claiming the new combo
        quickTerminalHotKey = GlobalHotKey(spec: spec) { [weak self] in
            self?.quickTerminal.toggle()
        }
        if quickTerminalHotKey == nil {
            let message = "infinitty: quick-terminal-key '\(value)' is unavailable or already in use\n"
            FileHandle.standardError.write(Data(message.utf8))
        }
    }

    @objc func reloadConfiguration(_ sender: Any?) {
        reloadConfig()
    }

    private func reloadConfig() {
        config = AppConfig.load()
        _ = MCPConfiguration.reconcileExternalInstallation(
            enabled: config.mcpAutoRegister)
        CodePalette.apply(config)
        ProviderPermissionPolicy.apply(config)
        // Don't apply interface font to native macOS menu bar - use system font
        FullDiskAccessAssistant.shared.applyInterfaceFont(config.interfaceFontFace)
        ScreenRecordingPermissionAssistant.shared.applyInterfaceFont(config.interfaceFontFace)
        configureSessionNotch()
        quickTerminal.applyConfig(config)
        configureQuickTerminalHotKey()
        // Chat typography/base colour are Settings-owned too. Update every
        // distinct assistant in place so transcripts and backend state survive.
        var updatedAssistants = Set<ObjectIdentifier>()
        let assistants = Array(petAssistants.values)
            + utilityPanels.values.flatMap { records in
                records.compactMap(\.assistant)
            }
        for assistant in assistants
        where updatedAssistants.insert(ObjectIdentifier(assistant)).inserted {
            assistant.applyConfig(config)
        }
        (settings as? SettingsWindowController)?.applyInterfaceFont(
            config.interfaceFontFace)
        settings?.window?.contentView?.applyInterfaceFontRecursively(config.interfaceFontFace)
        var windows = Set<NSWindow>()
        for s in sessions {
            let scale = s.view.window?.backingScaleFactor
                ?? NSScreen.main?.backingScaleFactor ?? 2
            s.renderer.applyConfig(config, scale: scale)
            s.applyMarkdownConfig(config)
            s.view.applyInterfaceFont(config.interfaceFontFace)
            s.view.needsLayout = true // re-derives cols/rows from new metrics
            s.terminal.touch()
            if let win = s.view.window { windows.insert(win) }
        }
        for win in windows {
            if let s = sessions.first(where: { $0.view.window === win }) {
                applyWindowBacking(to: win, renderer: s.renderer)
                win.contentResizeIncrements = s.renderer.cellSizePoints
                let color = s.renderer.chromeBackgroundColor
                terminalChromes[ObjectIdentifier(win)]?.setBacking(
                    color: color.withAlphaComponent(
                        PaneTint.chromeOpacity(config.backgroundOpacity)),
                    blur: config.backgroundBlur)
                utilityPanels[ObjectIdentifier(win)]?.forEach {
                    $0.pane.applyInterfaceFont(config.interfaceFontFace)
                    $0.controller?.applyConfig(config)
                    $0.browser?.applyConfig(config)
                    $0.surface?.applyConfig(config)
                    $0.pane.updateSurface(
                        background: color.withAlphaComponent(config.backgroundOpacity),
                        blurred: config.backgroundBlur)
                }
            }
            terminalChromes[ObjectIdentifier(win)]?.applyInterfaceFont(
                config.interfaceFontFace)
            win.contentView?.applyInterfaceFontRecursively(config.interfaceFontFace)
            applyTabTint(to: win)
            refreshTabStrips(in: win)
        }
        refreshPets()
        if config.notch { notch.show(display: config.notchDisplay) } else { notch.hide() }
        watchConfigFile() // re-arm (file may have been atomically replaced)
    }

    /// Watch the active config file; editors replace files atomically, so
    /// events re-arm the watcher after a debounced reload.
    private func watchConfigFile() {
        configWatcher?.cancel()
        configWatcher = nil
        guard let path = config.sourcePath else { return }
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .delete],
            queue: .main
        )
        src.setEventHandler { [weak self] in self?.scheduleReload() }
        src.setCancelHandler { close(fd) }
        src.resume()
        configWatcher = src
    }

    private func scheduleReload() {
        guard !reloadPending else { return }
        reloadPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.reloadPending = false
            self?.reloadConfig()
        }
    }

    // MARK: - window delegate

    /// Veto tab/window closes while a pane still runs a process: closing
    /// terminates it, so confirm first.
    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender.tabbingIdentifier == "infinitty",
              sender !== quickTerminal.window else { return true }
        let running = ForegroundProcessTracker.runningProcesses(
            in: activeSessions(in: sender))
        guard !running.isEmpty else {
            recordPaneLedgerNote(
                in: sender, reason: "tab-close-approved", origin: "window-close")
            return true
        }
        let alert = ForegroundProcessTracker.closeConfirmationAlert(
            for: running.map(\.info))
        let approved = alert.runModal() == .alertSecondButtonReturn
        recordPaneLedgerNote(
            in: sender,
            reason: approved ? "tab-close-approved" : "tab-close-vetoed",
            origin: "window-close")
        return approved
    }

    public func windowWillClose(_ notification: Notification) {
        guard let win = notification.object as? NSWindow else { return }
        if paneDragState?.sourceView.window === win {
            endPaneDrag(at: .zero, cancelled: true)
        }
        let zoomKeys = paneZoomStates.compactMap { key, value in
            value.pane.window === win || value.root.window === win ? key : nil
        }
        zoomKeys.forEach { restorePaneZoom(key: $0, refocus: false, animated: false) }
        let restoringKeys = paneZoomRestoreStates.compactMap { key, value in
            value.pane.window === win || value.root.window === win ? key : nil
        }
        restoringKeys.forEach { finishPaneZoomRestore(key: $0, refocus: false) }
        // Do this before clearing the window's utility/session maps so the
        // final `-` records include Files and Chat in the tab's state.
        closePaneLedgerTab(for: win, reason: "window-closed", origin: "window-close")
        // Cancel any in-flight tab rename in this window's strip.
        terminalChromes[ObjectIdentifier(win)]?.strip.cancelRename()
        titleOverrides.removeValue(forKey: ObjectIdentifier(win))
        canonicalWindowIDsByTab.removeValue(forKey: ObjectIdentifier(win))
        tabPins.removeValue(forKey: ObjectIdentifier(win))
        tabTints.removeValue(forKey: ObjectIdentifier(win))
        var invalidatedAssistants = Set<ObjectIdentifier>()
        for record in utilityRecords(in: win) {
            leaveCollaborationPane(record.pane)
            record.browser?.cancelPendingAutomation()
            record.surface?.teardown()
            if let assistant = record.assistant,
               invalidatedAssistants.insert(ObjectIdentifier(assistant)).inserted {
                assistant.invalidate()
            }
            record.assistant = nil
        }
        utilityPanels.removeValue(forKey: ObjectIdentifier(win))
        sidebarToggleAccessories.removeValue(forKey: ObjectIdentifier(win))?.detach()
        terminalChromes.removeValue(forKey: ObjectIdentifier(win))
        updateIndicators.removeValue(forKey: ObjectIdentifier(win))
        win.subtitle = ""
        let closing = sessions.filter { $0.view.window === win }
        for s in closing {
            leaveCollaborationPane(s.view)
            s.shutdown()
        }
        sessions.removeAll { s in closing.contains { $0 === s } }
        // Free per-session state now instead of waiting for the PTY EOF —
        // a child that keeps the pty open (nohup) would otherwise pin the
        // whole session graph forever.
        for s in closing {
            pendingLaunchCommands.removeValue(forKey: s.id)
            petAssistants.removeValue(forKey: s.id)?.invalidate()
            runQueues.removeValue(forKey: s.id)?.cancelAll()
        }
        // Repaint the surviving siblings' strips on the next runloop (after
        // AppKit drops this window from the tab group); without this a closed
        // background tab lingers in every other tab's strip until the next
        // key-window change.
        let siblings = canUseNativeWindowTabs
            ? tabWindows(for: win).filter { $0 !== win }
            : []
        if siblings.isEmpty, let groupID = tabGroupID(for: win) {
            lastSelectedTabIndex.removeValue(forKey: groupID)
        }
        if let survivor = siblings.first {
            DispatchQueue.main.async { [weak self] in
                self?.refreshTabStrips(in: survivor)
            }
        }
    }

    // MARK: - menu

    public static func buildMenu() -> NSMenu {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "About infinitty",
            action: #selector(AppDelegate.showAbout(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(
            withTitle: "Check for Updates…",
            action: #selector(AppDelegate.checkForUpdates(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Settings…",
            action: #selector(AppDelegate.openSettings(_:)),
            keyEquivalent: ","
        )
        appMenu.addItem(
            withTitle: "Full Disk Access…",
            action: #selector(AppDelegate.showFullDiskAccessPermission(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(
            withTitle: "Screen Recording Permission…",
            action: #selector(AppDelegate.showScreenRecordingPermission(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Quit infinitty",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appItem.submenu = appMenu

        let fileItem = NSMenuItem()
        main.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "New Window", action: #selector(AppDelegate.newWindow(_:)), keyEquivalent: "n")
        fileMenu.addItem(withTitle: "New Tab", action: #selector(AppDelegate.newTab(_:)), keyEquivalent: "t")
        fileMenu.addItem(
            withTitle: "Toggle Quick Terminal",
            action: #selector(AppDelegate.toggleQuickTerminal(_:)),
            keyEquivalent: "")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Split Right", action: #selector(AppDelegate.splitRight(_:)), keyEquivalent: "d")
        fileMenu.addItem(withTitle: "Split Down", action: #selector(AppDelegate.splitDown(_:)), keyEquivalent: "D")
        fileMenu.addItem(withTitle: "Split Left", action: #selector(AppDelegate.splitLeft(_:)), keyEquivalent: "")
        fileMenu.addItem(withTitle: "Split Up", action: #selector(AppDelegate.splitUp(_:)), keyEquivalent: "")
        let zoomPane = fileMenu.addItem(
            withTitle: "Toggle Pane Zoom",
            action: #selector(AppDelegate.togglePaneZoom(_:)),
            keyEquivalent: "\r")
        zoomPane.keyEquivalentModifierMask = [.command, .shift]
        let renameTab = fileMenu.addItem(
            withTitle: "Rename Tab…",
            action: #selector(AppDelegate.renameTab(_:)),
            keyEquivalent: "t")
        renameTab.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Reload Configuration", action: #selector(AppDelegate.reloadConfiguration(_:)), keyEquivalent: "r")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close Pane", action: #selector(AppDelegate.closePane(_:)), keyEquivalent: "w")
        fileMenu.addItem(withTitle: "Close Window", action: #selector(AppDelegate.closeWindow(_:)), keyEquivalent: "W")
        fileItem.submenu = fileMenu

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(
            withTitle: "Copy",
            action: #selector(TerminalView.copy(_:)),
            keyEquivalent: "c"
        )
        editMenu.addItem(
            withTitle: "Paste",
            action: #selector(TerminalView.paste(_:)),
            keyEquivalent: "v"
        )
        editMenu.addItem(
            withTitle: "Select All",
            action: #selector(NSText.selectAll(_:)),
            keyEquivalent: "a"
        )
        editItem.submenu = editMenu

        let windowItem = NSMenuItem()
        main.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(
            withTitle: "Design Gallery",
            action: #selector(AppDelegate.showDesignGallery(_:)),
            keyEquivalent: "")
        let voiceItem = windowMenu.addItem(
            withTitle: "Voice",
            action: #selector(AppDelegate.toggleVoice(_:)),
            keyEquivalent: "v")
        voiceItem.keyEquivalentModifierMask = [.command, .shift]
        windowMenu.addItem(.separator())

        let previousTab = windowMenu.addItem(
            withTitle: "Previous Tab",
            action: #selector(AppDelegate.selectPreviousTab(_:)),
            keyEquivalent: "\u{F702}")
        previousTab.keyEquivalentModifierMask = [.command, .shift]
        let nextTab = windowMenu.addItem(
            withTitle: "Next Tab",
            action: #selector(AppDelegate.selectNextTab(_:)),
            keyEquivalent: "\u{F703}")
        nextTab.keyEquivalentModifierMask = [.command, .shift]

        let selectTabItem = NSMenuItem(title: "Select Tab", action: nil, keyEquivalent: "")
        let selectTabMenu = NSMenu(title: "Select Tab")
        for number in 1...9 {
            let title = number == 9 ? "Last Tab" : "Tab \(number)"
            let item = selectTabMenu.addItem(
                withTitle: title,
                action: #selector(AppDelegate.selectTabByNumber(_:)),
                keyEquivalent: String(number))
            item.tag = number
        }
        selectTabItem.submenu = selectTabMenu
        windowMenu.addItem(selectTabItem)

        let codeViewItem = windowMenu.addItem(
            withTitle: "Code View",
            action: #selector(AppDelegate.toggleCodeView(_:)),
            keyEquivalent: "e")
        codeViewItem.keyEquivalentModifierMask = [.command, .shift]

        let browserItem = windowMenu.addItem(
            withTitle: "Browser",
            action: #selector(AppDelegate.openBrowserPane(_:)),
            keyEquivalent: "b")
        browserItem.keyEquivalentModifierMask = [.command, .shift]
        let newBrowserItem = windowMenu.addItem(
            withTitle: "New Browser Pane",
            action: #selector(AppDelegate.newBrowserPane(_:)),
            keyEquivalent: "b")
        newBrowserItem.keyEquivalentModifierMask = [.command, .option]

        let focusPaneItem = NSMenuItem(title: "Focus Pane", action: nil, keyEquivalent: "")
        let focusPaneMenu = NSMenu(title: "Focus Pane")
        let paneBindings: [(String, Selector, String)] = [
            ("Left", #selector(AppDelegate.focusPaneLeft(_:)), "\u{F702}"),
            ("Right", #selector(AppDelegate.focusPaneRight(_:)), "\u{F703}"),
            ("Up", #selector(AppDelegate.focusPaneUp(_:)), "\u{F700}"),
            ("Down", #selector(AppDelegate.focusPaneDown(_:)), "\u{F701}"),
        ]
        for (title, action, key) in paneBindings {
            let item = focusPaneMenu.addItem(
                withTitle: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = [.shift, .option]
        }
        focusPaneMenu.addItem(.separator())
        // AppKit displays these equivalents in the menu, but shifted Option
        // digits become symbols before menu matching. The local key monitor
        // above uses physical number-key codes for that keyboard path and
        // only consumes the event while the hold-⇧⌥ hint overlay is up and a
        // pane selection can actually be performed; a bare ⇧⌥digit chord
        // stays text input for the pty.
        for number in 1...9 {
            let item = focusPaneMenu.addItem(
                withTitle: "Pane \(number)",
                action: #selector(AppDelegate.selectPaneByNumber(_:)),
                keyEquivalent: String(number))
            item.tag = number
            item.keyEquivalentModifierMask = [.shift, .option]
        }
        focusPaneItem.submenu = focusPaneMenu
        windowMenu.addItem(focusPaneItem)
        windowItem.submenu = windowMenu
        NSApp.windowsMenu = windowMenu

        main.applyInterfaceFontRecursively(BundledTypography.interfaceFontFamily)
        return main
    }
}

// MARK: - Voice (realtime speech-to-speech)

/// Owns the single voice session and the tool handler it drives.
/// Lives here rather than in an AppDelegate stored property because extensions
/// can't add storage, and the wiring needs AppDelegate's file-private helpers.
@MainActor
final class VoiceHub: ObservableObject {
    static let shared = VoiceHub()

    let controller = VoiceController()
    let toolHandler = FloatingCursorToolHandler()
    let agentStore = VoiceAgentDockStore()
    private var elementDetector: ElementDetector?
    private var agentMonitors: [UUID: VoiceAgentSessionMonitor] = [:]
    private var chatAgentMonitors: [UUID: VoiceChatAgentMonitor] = [:]
    private(set) var voiceWorkroomChatID: String?
    private(set) var voiceWorkroomThreadID: String?
    private var voiceChatThreads: [String: Set<String>] = [:]
    private var wired = false

    private init() {
        toolHandler.computerUse.confirmHID = { VoiceHIDSessionConsent.confirm($0) }
    }
    

    /// Push-to-talk pressed: bring the session up if it isn't already.
    func startFromShortcut() {
        guard let delegate = NSApp.delegate as? AppDelegate else { return }
        wire(to: delegate)
        refreshComputerUseConfiguration()
        if VoiceSettingsStore.shared.cursorEnabled,
           let window = NSApp.keyWindow ?? NSApp.windows.first {
            FloatingCursorIntegration.installIn(window)
        }
        Task { @MainActor in
            do {
                try await controller.startSession()
                controller.syncContext()
            } catch {
                NSLog("[Voice] start failed: %@", error.localizedDescription)
                VoiceHub.shared.lastError = error.localizedDescription
            }
        }
    }

    /// Push-to-talk released: submit the recorded turn instead of killing it.
    func stopFromShortcut() {
        controller.finishInput()
    }

    /// Surfaced by the Voice settings panel so a failed start isn't silent.
    @Published var lastError: String?

    func wire(to delegate: AppDelegate) {
        guard !wired else { return }
        wired = true

        let detector = ElementDetector()
        elementDetector = detector
        toolHandler.elementDetector = detector
        toolHandler.agentStore = agentStore
        agentStore.onCompletion = { [weak controller] item in
            controller?.reportAgentCompletion(item)
        }
        toolHandler.computerUse.visionAPIKey = VoiceSettingsStore.shared.openAIKey
            .nilIfBlank ?? ProcessInfo.processInfo.environment["OPENAI_API_KEY"]
        toolHandler.computerUse.visionModel = UserDefaults.standard.string(
            forKey: "VoiceVisionModel") ?? "gpt-5.4"
        VoiceAgentDockWindowManager.shared.install(store: agentStore)
        toolHandler.onExecuteCommand = { [weak delegate] command in
            delegate?.voiceExecuteCommand(command)
        }
        toolHandler.onScheduleWork = { [weak delegate] agent, work in
            delegate?.voiceScheduleWork(agent: agent, work: work)
        }
        toolHandler.onGetContext = { [weak delegate] in
            delegate?.voiceContextSnapshot()
        }
        toolHandler.onStartAgent = { [weak delegate] request in
            guard let delegate else {
                throw VoiceAgentDockError.actionUnavailable("start")
            }
            return try delegate.voiceStartAgent(request)
        }
        toolHandler.onListAgents = { [weak delegate] in
            delegate?.voiceAgentSummary()
                ?? "No agents are parked or seated in Chat."
        }
        toolHandler.onMessageAgent = { [weak delegate] agent, message in
            guard let delegate else {
                throw VoiceAgentDockError.actionUnavailable("message")
            }
            return try delegate.voiceMessageAgent(agent: agent, message: message)
        }
        toolHandler.onOpenURL = { [weak delegate] url in
            guard let delegate else { return "Infinitty is unavailable" }
            return try await delegate.voiceOpenURL(url)
        }
        toolHandler.onBrowserAction = { [weak delegate] request in
            guard let delegate else { return "Infinitty browser is unavailable" }
            return try await delegate.voiceBrowserAction(request)
        }
        toolHandler.onOpenFolder = { [weak delegate] url, destination in
            guard let delegate else { return "Infinitty is unavailable" }
            return try delegate.voiceOpenFolder(url, destination: destination)
        }

        controller.toolHandler = toolHandler
        controller.canonicalCommandDispatch = { [weak delegate] request in
            guard let delegate else {
                return VoiceToolResultEnvelope.failure(
                    tool: "infinitty_command", code: "app_unavailable",
                    message: "Infinitty is shutting down.", category: "unavailable")
            }
            do {
                return try delegate.dispatchCanonicalCommand(request)
            } catch {
                return VoiceToolResultEnvelope.failure(
                    tool: "infinitty_command", code: "command_encoding_failed",
                    message: error.localizedDescription, category: "internal")
            }
        }
        controller.contextProvider = { [weak delegate] in delegate?.voiceContextSnapshot() }
        controller.onStateChange = { [weak self] state in
            FloatingCursorManager.shared.updateVoiceState(
                state, activity: self?.controller.activity)
        }
        controller.onTranscript = { [weak delegate] turn in
            print("[Voice] \(turn.role): \(turn.text)")
            delegate?.voiceMergeTranscriptTurnIntoAgentChats(turn)
        }
    }

    func refreshComputerUseConfiguration() {
        toolHandler.computerUse.visionAPIKey = VoiceSettingsStore.shared.openAIKey
            .nilIfBlank ?? ProcessInfo.processInfo.environment["OPENAI_API_KEY"]
        toolHandler.computerUse.visionModel = UserDefaults.standard.string(
            forKey: "VoiceVisionModel") ?? "gpt-5.4"
    }

    func monitor(session: TerminalSession, itemID: UUID) {
        let monitor = VoiceAgentSessionMonitor(
            session: session, itemID: itemID, store: agentStore)
        monitor.onTerminalState = { [weak self] in
            self?.agentMonitors.removeValue(forKey: itemID)
        }
        agentMonitors[itemID] = monitor
        monitor.startMonitoring()
    }

    func setVoiceWorkroom(chatID: String?, threadID: String?) {
        voiceWorkroomChatID = chatID
        voiceWorkroomThreadID = threadID
    }

    func registerVoiceChat(chatID: String, threadID: String) {
        voiceChatThreads[chatID, default: []].insert(threadID)
    }

    func registeredVoiceChatThreads() -> [(chatID: String, threadID: String)] {
        voiceChatThreads.flatMap { chatID, threadIDs in
            threadIDs.map { (chatID: chatID, threadID: $0) }
        }
    }

    func unregisterVoiceChat(_ chatID: String) {
        voiceChatThreads.removeValue(forKey: chatID)
    }

    func monitor(
        assistant: PetAssistant, agentID: String, threadID: String, itemID: UUID
    ) {
        let monitor = VoiceChatAgentMonitor(
            assistant: assistant, agentID: agentID, threadID: threadID,
            itemID: itemID,
            store: agentStore)
        monitor.onFinished = { [weak self] in
            self?.chatAgentMonitors.removeValue(forKey: itemID)
        }
        chatAgentMonitors[itemID] = monitor
        monitor.startMonitoring()
    }

    func terminalExited(for itemID: UUID) {
        agentMonitors[itemID]?.markExited()
        agentMonitors.removeValue(forKey: itemID)
    }
}

private extension String {
    var nilIfBlank: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

extension AppDelegate {
    /// Cmd+Shift+V — start or stop the realtime voice session.
    @MainActor
    @objc func toggleVoice(_ sender: Any?) {
        let hub = VoiceHub.shared
        hub.wire(to: self)
        hub.refreshComputerUseConfiguration()

        // The cursor overlay is what the voice tools point and draw with.
        if VoiceSettingsStore.shared.cursorEnabled, let window = NSApp.keyWindow {
            FloatingCursorIntegration.installIn(window)
        }

        Task { @MainActor in
            do {
                try await hub.controller.toggleListening()
            } catch {
                let alert = NSAlert()
                alert.messageText = "Voice unavailable"
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
    }

    /// Tool: execute_command — types the command into the focused pane.
    func voiceExecuteCommand(_ command: String) {
        guard let session = focusedSession() ?? activeSessions(in: NSApp.keyWindow ?? NSWindow()).first
        else { return }
        session.view.showAgentGlow()
        session.pty.write(Array(command.utf8) + [0x0D])
    }

    /// Tool: schedule_work — opens a tab running the named agent CLI on the work.
    @MainActor
    func voiceScheduleWork(agent: String, work: String) {
        do {
            _ = try voiceStartAgent(VoiceAgentStartRequest(arguments: [
                "agent": agent, "work": work,
            ]))
        } catch {
            VoiceHub.shared.lastError = error.localizedDescription
        }
    }

    @MainActor
    func voiceAgentSummary() -> String {
        var sections: [String] = []
        let store = VoiceHub.shared.agentStore
        if !store.items.isEmpty {
            sections.append("Parked agents:\n\(store.summary())")
        }
        let chatLines = utilityPanels.values.flatMap { records in
            records.compactMap { record -> String? in
                guard record.kind == .chat, let assistant = record.assistant else { return nil }
                let roster = assistant.agentRosterSummaryFromControl()
                guard !roster.isEmpty else { return nil }
                return "\(record.ledgerID): " + roster.joined(separator: ", ")
            }
        }
        if !chatLines.isEmpty {
            sections.append("Agents already in Chat:\n" + chatLines.joined(separator: "\n"))
        }
        return sections.isEmpty
            ? "No agents are parked or seated in Chat."
            : sections.joined(separator: "\n")
    }

    @MainActor
    func voiceMessageAgent(agent: String, message: String) throws -> String {
        let id = try voiceStartAgent(VoiceAgentStartRequest(arguments: [
            "agent": agent,
            "work": message,
            "destination": "shared_chat",
        ]))
        return "Adopted, parked, and sent the follow-up to \(agent) [\(id.uuidString.prefix(8))]."
    }

    /// Keep the common spoken thread live inside every Chat that voice has
    /// launched into. PetAssistant de-duplicates turns by thread and id.
    @MainActor
    func voiceMergeTranscriptTurnIntoAgentChats(_ turn: VoiceTranscriptTurn) {
        let hub = VoiceHub.shared
        var staleChatIDs = Set<String>()
        for destination in hub.registeredVoiceChatThreads() {
            guard let assistant = chatRecord(withID: destination.chatID)?.assistant else {
                staleChatIDs.insert(destination.chatID)
                continue
            }
            assistant.mergeVoiceConversation(
                [turn], threadID: destination.threadID)
        }
        for chatID in staleChatIDs { hub.unregisterVoiceChat(chatID) }
    }

    /// Restore the surface that actually owns an MCP-parked worker. A pane id
    /// wins because it identifies one exact Infinitty terminal; otherwise walk
    /// the caller's process ancestry until the owning GUI application can be
    /// activated. No new Chat is created by this path.
    @MainActor
    private func openParkedAgentSource(
        paneID: String?, processID: pid_t?
    ) {
        if let paneID,
           let pane = controlPane(withHandle: paneID),
           let window = pane.window {
            NSApp.activate(ignoringOtherApps: true)
            pane.isHidden = false
            window.makeKeyAndOrderFront(nil)
            restorePaneZoom(revealing: pane)
            window.makeFirstResponder(pane)
            updatePaneSelection(in: window, focused: pane)
            return
        }
        guard var candidate = processID, candidate > 1 else { return }
        var visited = Set<pid_t>()
        while candidate > 1, visited.insert(candidate).inserted {
            if let application = NSRunningApplication(
                processIdentifier: candidate),
               application.activate(options: [.activateAllWindows]) {
                return
            }
            guard let parent = Self.parentProcessID(of: candidate),
                  parent != candidate else { return }
            candidate = parent
        }
    }

    private static func parentProcessID(of processID: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.stride
        let read = proc_pidinfo(
            processID, PROC_PIDTBSDINFO, 0, &info, Int32(size))
        guard read == Int32(size), info.pbi_ppid > 0 else { return nil }
        return pid_t(info.pbi_ppid)
    }

    /// Voice-created agents default to one shared Chat workroom. A terminal is
    /// retained as an explicit destination for users who ask for a shell.
    @MainActor
    func voiceStartAgent(_ request: VoiceAgentStartRequest) throws -> UUID {
        if request.destination == .terminal {
            return try voiceStartTerminalAgent(
                agent: request.agent, work: request.work, folder: request.folder)
        }

        let currentDirectory = focusedSession()?.currentDirectory()
        let cwd: String?
        if let folder = request.folder {
            let base = currentDirectory.map(URL.init(fileURLWithPath:))
            cwd = try VoiceFileOperations.existingDirectory(
                path: folder, baseDirectory: base).path
        } else {
            cwd = currentDirectory
        }

        let hub = VoiceHub.shared
        let window: NSWindow
        if let existing = standardKeyWindow()
            ?? NSApp.windows.first(where: { $0.tabbingIdentifier == "infinitty" }) {
            window = existing
        } else {
            let created = makeTerminalWindow()
            window = created.0
            window.makeKeyAndOrderFront(nil)
            created.1.launch()
        }

        let previousFirstResponder = window.firstResponder
        let record: UtilityPanelRecord
        var createdWorkerChat = false
        switch request.destination {
        case .chat:
            guard let chatID = request.chatID,
                  let existing = chatRecord(withID: chatID) else {
                throw VoiceAgentDockError.actionUnavailable(
                    "start because the requested Chat pane was not found")
            }
            record = existing
        case .newChat:
            guard let created = openUtilityPanel(
                .chat, in: window, forceNewInstance: true,
                chatWorkspaceDirectory: cwd, chatTitle: "Voice Agents") else {
                throw VoiceAgentDockError.actionUnavailable("create a Chat pane")
            }
            record = created
            createdWorkerChat = true
        case .sharedChat:
            if let id = hub.voiceWorkroomChatID,
               let existing = chatRecord(withID: id) {
                record = existing
            } else {
                guard let created = openUtilityPanel(
                    .chat, in: window, forceNewInstance: true,
                    chatWorkspaceDirectory: cwd, chatTitle: "Voice Workroom") else {
                    throw VoiceAgentDockError.actionUnavailable(
                        "create the voice Chat workroom")
                }
                record = created
                guard let assistant = created.assistant else {
                    throw VoiceAgentDockError.actionUnavailable(
                        "reach the voice Chat workroom")
                }
                createdWorkerChat = true
                hub.setVoiceWorkroom(
                    chatID: created.ledgerID,
                    threadID: assistant.controlState().activeThreadID)
            }
        case .terminal:
            fatalError("terminal destination handled above")
        }

        guard let assistant = record.assistant else {
            throw VoiceAgentDockError.actionUnavailable("reach the Chat agent roster")
        }
        if createdWorkerChat {
            setVoiceWorkerChatVisible(
                record, visible: false,
                restoring: previousFirstResponder)
        }
        if request.destination == .sharedChat,
           let threadID = hub.voiceWorkroomThreadID {
            _ = assistant.selectThreadFromControl(threadID)
        }
        if let cwd { assistant.setWorkspaceDirectory(cwd) }
        assistant.mergeVoiceConversation(hub.controller.transcript)
        let agentThreadID = assistant.controlState().activeThreadID
        let configured: ConfiguredChatAgent
        if request.destination == .chat {
            configured = try assistant.addOrReuseAgentFromControl(
                query: request.agent, alias: request.name,
                effort: request.effort)
        } else {
            configured = try assistant.addAgentFromControl(
                query: request.agent, alias: request.name,
                effort: request.effort)
        }
        hub.registerVoiceChat(chatID: record.ledgerID, threadID: agentThreadID)

        let store = hub.agentStore
        let itemID = store.park(
            agentName: configured.displayName, task: request.work,
            source: .infinittyChat)
        store.bind(itemID, binding: .init(
            open: { [weak self, weak record] in
                guard let self, let record, let window = record.ownerWindow else { return }
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                self.setVoiceWorkerChatVisible(record, visible: true)
                _ = record.assistant?.selectThreadFromControl(agentThreadID)
                record.controller?.focusChatInput()
            },
            hide: { [weak self, weak record] in
                guard let self, let record else { return }
                self.setVoiceWorkerChatVisible(record, visible: false)
            },
            isVisible: { [weak record] in
                guard let record else { return false }
                return record.pane.window != nil && !record.pane.isHidden
            },
            message: { [weak assistant, weak hub] message in
                guard let assistant, let hub else {
                    throw VoiceAgentDockError.actionUnavailable(
                        "accept messages because its Chat was closed")
                }
                try assistant.submitToAgentFromControl(
                    agentID: configured.id, threadID: agentThreadID,
                    text: message)
                hub.monitor(
                    assistant: assistant, agentID: configured.id,
                    threadID: agentThreadID, itemID: itemID)
            },
            stop: { [weak assistant] in
                assistant?.cancelAgentWorkFromControl(
                    agentID: configured.id, threadID: agentThreadID)
            },
            acceptsFollowUpsWhenDone: true))
        store.update(itemID, status: .running, detail: "@\(configured.alias) in \(record.ledgerID)")
        do {
            try assistant.submitToAgentFromControl(
                agentID: configured.id, threadID: agentThreadID,
                text: request.work)
        } catch {
            store.update(
                itemID, status: .failed,
                detail: "Could not dispatch the task: \(error.localizedDescription)")
            throw error
        }
        hub.monitor(
            assistant: assistant, agentID: configured.id,
            threadID: agentThreadID, itemID: itemID)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            guard let center = VoiceAgentDockWindowManager.shared.iconCenter(for: itemID) else {
                return
            }
            FloatingCursorIntegration.point(
                atAppKitScreenPoint: center,
                caption: "\(configured.displayName) is working in Chat")
        }
        return itemID
    }

    @MainActor
    private func setVoiceWorkerChatVisible(
        _ record: UtilityPanelRecord,
        visible: Bool,
        restoring responder: NSResponder? = nil
    ) {
        guard let window = record.ownerWindow else { return }
        if visible {
            record.pane.isHidden = false
            restorePaneZoom(revealing: record.pane)
            record.pane.superview?.layoutSubtreeIfNeeded()
            window.makeFirstResponder(record.pane)
            recordPaneLedgerNote(
                in: window, paneID: record.ledgerID,
                reason: "voice-worker-opened", origin: "voice-agent-dock")
            return
        }

        restorePaneZoom(containing: record.pane, refocus: false)
        record.pane.isHidden = true
        record.pane.superview?.layoutSubtreeIfNeeded()

        if let view = responder as? NSView,
           view.window === window,
           view !== record.pane,
           !view.isDescendant(of: record.pane),
           !view.isHidden {
            window.makeFirstResponder(view)
        } else if let fallback = paneLeafViews(in: window).first(where: {
            $0 !== record.pane && !$0.isHidden
        }) {
            window.makeFirstResponder(fallback)
        }
        recordPaneLedgerNote(
            in: window, paneID: record.ledgerID,
            reason: "voice-worker-parked", origin: "voice-agent-dock")
    }

    @MainActor
    private func voiceStartTerminalAgent(
        agent: String, work: String, folder: String?
    ) throws -> UUID {
        let launch = try VoiceAgentLaunchResolver.resolve(agent)
        let currentDirectory = focusedSession()?.currentDirectory()
        let cwd: String?
        if let folder, !folder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let base = currentDirectory.map(URL.init(fileURLWithPath:))
            cwd = try VoiceFileOperations.existingDirectory(
                path: folder, baseDirectory: base).path
        } else {
            cwd = currentDirectory
        }

        let store = VoiceHub.shared.agentStore
        let hub = VoiceHub.shared
        var parkedID: UUID?
        let session = openBackgroundTab(
            cwd: cwd, launchCommand: launch.command(work: work),
            beforeLaunch: { session in
                let itemID = store.park(
                    agentName: launch.provider.displayName, task: work,
                    source: .infinittyTerminal)
                parkedID = itemID
                store.bind(itemID, binding: .init(
                    open: { [weak session] in
                        guard let session, let window = session.view.window else { return }
                        NSApp.activate(ignoringOtherApps: true)
                        window.makeKeyAndOrderFront(nil)
                        window.makeFirstResponder(session.view)
                    },
                    message: { [weak session] message in
                        session?.view.showAgentGlow()
                        session?.pty.write(Array(message.utf8) + [0x0D])
                        session?.processTracker?.poke()
                    },
                    stop: { [weak session] in session?.terminate() }
                ))

                let previousExit = session.onExited
                session.onExited = { [weak hub] exited in
                    hub?.terminalExited(for: itemID)
                    previousExit?(exited)
                }
            },
            afterLaunch: { session in
                guard let itemID = parkedID else { return }
                hub.monitor(session: session, itemID: itemID)
            })
        guard let itemID = parkedID else {
            throw VoiceAgentDockError.actionUnavailable("park")
        }
        session.processTracker?.poke()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            guard let center = VoiceAgentDockWindowManager.shared.iconCenter(for: itemID) else { return }
            FloatingCursorIntegration.point(
                atAppKitScreenPoint: center,
                caption: "\(launch.provider.displayName) is working")
        }
        return itemID
    }

    @MainActor
    func voiceOpenURL(_ rawURL: String) async throws -> String {
        guard let url = Self.voiceNormalizedURL(rawURL) else {
            return "The URL is invalid."
        }

        let window: NSWindow
        if let existing = standardKeyWindow()
            ?? NSApp.windows.first(where: { $0.tabbingIdentifier == "infinitty" }) {
            window = existing
        } else {
            let created = makeTerminalWindow()
            window = created.0
            window.makeKeyAndOrderFront(nil)
            created.1.launch()
        }
        guard let record = openUtilityPanel(.browser, in: window),
              let browser = record.browser else {
            return "Infinitty could not open a browser pane."
        }
        restorePaneZoom(revealing: record.pane)
        let response = await voiceBrowserAutomation(
            browser, request: ["op": "navigate", "url": url.absoluteString])
        return response
    }

    @MainActor
    func voiceBrowserAction(_ arguments: [String: Any]) async throws -> String {
        let keyWindowBrowser = NSApp.keyWindow.flatMap { window in
            utilityRecords(in: window).last(where: {
                $0.browser != nil && !$0.pane.isHiddenOrHasHiddenAncestor
            })?.browser
        }
        let visibleBrowser = utilityPanels.values
            .flatMap { $0 }
            .last(where: {
                $0.browser != nil
                    && ($0.pane.window?.isVisible ?? false)
                    && !$0.pane.isHiddenOrHasHiddenAncestor
            })?.browser
        guard let browser = keyWindowBrowser ?? visibleBrowser else {
            return "No Infinitty browser is open. Open a URL first."
        }
        var request: [String: Any] = arguments
        request["op"] = arguments["operation"] as? String ?? "snapshot"
        if let snapshotID = arguments["snapshot_id"] { request["snapshotId"] = snapshotID }
        if let deltaX = arguments["delta_x"] { request["deltaX"] = deltaX }
        if let deltaY = arguments["delta_y"] { request["deltaY"] = deltaY }
        request.removeValue(forKey: "operation")
        request.removeValue(forKey: "snapshot_id")
        request.removeValue(forKey: "delta_x")
        request.removeValue(forKey: "delta_y")
        return await voiceBrowserAutomation(browser, request: request)
    }

    @MainActor
    func voiceOpenFolder(_ url: URL, destination: String) throws -> String {
        if destination.lowercased() == "finder" {
            NSWorkspace.shared.open(url)
            return "Opened \(url.path) in Finder"
        }
        _ = openTab(cwd: url.path)
        return "Opened an Infinitty tab at \(url.path)"
    }

    /// What the model is told about the app when it asks.
    func voiceContextSnapshot() -> VoiceContextSnapshot? {
        guard let window = NSApp.keyWindow else { return nil }
        let active = focusedSession()
        return VoiceContextSnapshot(
            activePane: active?.title,
            visiblePanes: activeSessions(in: window).map { $0.title },
            selectedText: active?.terminal.selectedText(),
            recentTerminalOutput: active?.terminal.historyText(lines: 40),
            currentDirectory: active?.currentDirectory(),
            timestamp: Date())
    }

    private static func voiceNormalizedURL(_ value: String) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = URL(string: trimmed)?.scheme == nil ? "https://\(trimmed)" : trimmed
        guard let url = URL(string: candidate),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil else { return nil }
        return url
    }

    @MainActor
    private func voiceBrowserAutomation(
        _ browser: BrowserPaneController, request: [String: Any]
    ) async -> String {
        let operation = VoiceBrowserOperation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                operation.install(continuation)
                guard !operation.isCancelled else { return }
                browser.performAutomation(
                    request,
                    isCancelled: { operation.isCancelled },
                    completion: { operation.complete($0) })
            }
        } onCancel: {
            operation.cancel()
        }
    }
}
