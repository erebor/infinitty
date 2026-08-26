import AppKit

/// A small, opt-in project-folder proposal shown directly below a pane header.
/// It deliberately overlays the pane instead of changing the terminal/chat
/// working directory behind the user's back.
final class ProjectFolderSwitchPromptView: NSView {
    let path: String

    private let messageLabel = NSTextField(labelWithString: "")
    private let switchButton = NSButton(title: "Switch", target: nil, action: nil)
    private let dismissButton = NSButton()
    private var onAccept: (() -> Bool)?

    init(
        path: String,
        interfaceFontFamily: String? = BundledTypography.interfaceFontFamily,
        onAccept: @escaping () -> Bool
    ) {
        self.path = path
        self.onAccept = onAccept
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor
            .withAlphaComponent(0.97).cgColor
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.7).cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 7
        layer?.masksToBounds = true

        let displayPath = (path as NSString).abbreviatingWithTildeInPath
        messageLabel.stringValue = "Switch this pane to \(displayPath)?"
        messageLabel.font = InterfaceTypography.appKitFont(
            family: interfaceFontFamily,
            size: 11, weight: .medium)
        messageLabel.lineBreakMode = .byTruncatingMiddle
        messageLabel.toolTip = path

        switchButton.bezelStyle = .rounded
        switchButton.controlSize = .small
        switchButton.target = self
        switchButton.action = #selector(acceptPressed)
        switchButton.toolTip = "Switch this pane to \(path)"

        dismissButton.title = ""
        dismissButton.image = NSImage(
            systemSymbolName: "xmark", accessibilityDescription: "Dismiss")
        dismissButton.imagePosition = .imageOnly
        dismissButton.isBordered = false
        dismissButton.contentTintColor = .secondaryLabelColor
        dismissButton.target = self
        dismissButton.action = #selector(dismissPressed)
        dismissButton.toolTip = "Keep current folder"
        dismissButton.setAccessibilityLabel("Keep current folder")

        for subview in [messageLabel, switchButton, dismissButton] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            addSubview(subview)
        }
        NSLayoutConstraint.activate([
            messageLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            messageLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            messageLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: switchButton.leadingAnchor, constant: -8),

            switchButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            switchButton.trailingAnchor.constraint(
                equalTo: dismissButton.leadingAnchor, constant: -4),

            dismissButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            dismissButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            dismissButton.widthAnchor.constraint(equalToConstant: 22),
            dismissButton.heightAnchor.constraint(equalToConstant: 22),
        ])

        setAccessibilityRole(.group)
        setAccessibilityLabel("Switch this pane to \(path)?")
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func acceptPressed() {
        guard let action = onAccept else { return }
        guard action() else {
            let displayPath = (path as NSString).abbreviatingWithTildeInPath
            messageLabel.stringValue =
                "Finish the active process before switching to \(displayPath)."
            messageLabel.textColor = .systemOrange
            return
        }
        onAccept = nil
        removeFromSuperview()
    }

    @objc private func dismissPressed() {
        onAccept = nil
        removeFromSuperview()
    }

    var messageForTesting: String { messageLabel.stringValue }
    var pathForTesting: String { path }
    func acceptForTesting() { acceptPressed() }
    func dismissForTesting() { dismissPressed() }
}

private extension NSView {
    func showProjectFolderSwitchPrompt(
        below header: PaneHeaderView,
        path: String,
        interfaceFontFamily: String?,
        onAccept: @escaping () -> Bool
    ) {
        subviews.compactMap { $0 as? ProjectFolderSwitchPromptView }
            .forEach { $0.removeFromSuperview() }
        let prompt = ProjectFolderSwitchPromptView(
            path: path,
            interfaceFontFamily: interfaceFontFamily,
            onAccept: onAccept)
        prompt.translatesAutoresizingMaskIntoConstraints = false
        addSubview(prompt, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            prompt.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            prompt.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 6),
            prompt.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -6),
            prompt.heightAnchor.constraint(equalToConstant: 34),
        ])
    }

    var projectFolderSwitchPrompt: ProjectFolderSwitchPromptView? {
        subviews.compactMap { $0 as? ProjectFolderSwitchPromptView }.last
    }
}

extension TerminalView {
    func showProjectFolderSwitchPrompt(
        path: String,
        interfaceFontFamily: String? = BundledTypography.interfaceFontFamily,
        onAccept: @escaping () -> Bool
    ) {
        showProjectFolderSwitchPrompt(
            below: paneHeader, path: path,
            interfaceFontFamily: interfaceFontFamily,
            onAccept: onAccept)
    }

    var projectFolderSwitchPromptForTesting: ProjectFolderSwitchPromptView? {
        projectFolderSwitchPrompt
    }

    func dismissProjectFolderSwitchPrompt() {
        projectFolderSwitchPrompt?.removeFromSuperview()
    }
}

extension UtilityPaneView {
    func showProjectFolderSwitchPrompt(
        path: String,
        interfaceFontFamily: String? = BundledTypography.interfaceFontFamily,
        onAccept: @escaping () -> Bool
    ) {
        showProjectFolderSwitchPrompt(
            below: paneHeader, path: path,
            interfaceFontFamily: interfaceFontFamily,
            onAccept: onAccept)
    }

    var projectFolderSwitchPromptForTesting: ProjectFolderSwitchPromptView? {
        projectFolderSwitchPrompt
    }

    func dismissProjectFolderSwitchPrompt() {
        projectFolderSwitchPrompt?.removeFromSuperview()
    }
}
