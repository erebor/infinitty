import AppKit

struct ProjectFolderSwitchChoice {
    let title: String
    let path: String
}

/// A small, opt-in project-folder proposal shown directly below a pane header.
/// It deliberately overlays the pane instead of changing the terminal/chat
/// working directory behind the user's back.
final class ProjectFolderSwitchPromptView: NSView {
    let path: String

    private let messageLabel = NSTextField(labelWithString: "")
    private let dismissButton = NSButton()
    private let choices: [ProjectFolderSwitchChoice]
    private var choiceButtons: [NSButton] = []
    private var onChoose: ((Int) -> Bool)?
    private var onDismiss: (() -> Void)?
    private let failureMessage: (ProjectFolderSwitchChoice) -> String

    convenience init(
        path: String,
        interfaceFontFamily: String? = BundledTypography.interfaceFontFamily,
        onAccept: @escaping () -> Bool
    ) {
        self.init(
            message: "Switch this pane to \((path as NSString).abbreviatingWithTildeInPath)?",
            choices: [ProjectFolderSwitchChoice(title: "Switch", path: path)],
            interfaceFontFamily: interfaceFontFamily,
            onChoose: { _ in onAccept() },
            onDismiss: nil,
            failureMessage: { choice in
                let displayPath = (choice.path as NSString).abbreviatingWithTildeInPath
                return "Finish the active process before switching to \(displayPath)."
            })
    }

    init(
        message: String,
        choices: [ProjectFolderSwitchChoice],
        interfaceFontFamily: String? = BundledTypography.interfaceFontFamily,
        onChoose: @escaping (Int) -> Bool,
        onDismiss: (() -> Void)?,
        failureMessage: @escaping (ProjectFolderSwitchChoice) -> String
    ) {
        precondition(!choices.isEmpty)
        self.path = choices[0].path
        self.choices = choices
        self.onChoose = onChoose
        self.onDismiss = onDismiss
        self.failureMessage = failureMessage
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor
            .withAlphaComponent(0.97).cgColor
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.7).cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 7
        layer?.masksToBounds = true

        messageLabel.stringValue = message
        messageLabel.font = InterfaceTypography.appKitFont(
            family: interfaceFontFamily,
            size: 11, weight: .medium)
        messageLabel.lineBreakMode = .byTruncatingMiddle
        messageLabel.setContentCompressionResistancePriority(
            .defaultLow, for: .horizontal)
        messageLabel.toolTip = choices.map { "\($0.title): \($0.path)" }
            .joined(separator: "\n")

        for (index, choice) in choices.enumerated() {
            let button = NSButton(title: choice.title, target: self,
                                  action: #selector(choicePressed(_:)))
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.tag = index
            button.toolTip = "Use \(choice.path)"
            button.setAccessibilityLabel("\(choice.title): \(choice.path)")
            choiceButtons.append(button)
        }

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

        for subview in [messageLabel] + choiceButtons + [dismissButton] {
            addSubview(subview)
        }

        setAccessibilityRole(.group)
        setAccessibilityLabel(message)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let dismissSize = NSSize(width: 22, height: 22)
        dismissButton.frame = NSRect(
            x: max(0, bounds.width - dismissSize.width - 6),
            y: floor((bounds.height - dismissSize.height) / 2),
            width: dismissSize.width,
            height: dismissSize.height)

        var trailing = dismissButton.frame.minX - 4
        for button in choiceButtons.reversed() {
            let size = button.intrinsicContentSize
            let width = min(max(44, ceil(size.width)), max(44, trailing))
            button.frame = NSRect(
                x: trailing - width,
                y: floor((bounds.height - ceil(size.height)) / 2),
                width: width,
                height: ceil(size.height))
            trailing = button.frame.minX - 4
        }

        let labelHeight = ceil(messageLabel.intrinsicContentSize.height)
        messageLabel.frame = NSRect(
            x: 10,
            y: floor((bounds.height - labelHeight) / 2),
            width: max(0, trailing - 8 - 10),
            height: labelHeight)
    }

    @objc private func choicePressed(_ sender: NSButton) {
        let index = sender.tag
        guard choices.indices.contains(index), let action = onChoose else { return }
        guard action(index) else {
            showFailure(for: choices[index])
            messageLabel.textColor = .systemOrange
            return
        }
        onChoose = nil
        onDismiss = nil
        removeFromSuperview()
    }

    @objc private func dismissPressed() {
        guard onChoose != nil || onDismiss != nil else { return }
        let dismiss = onDismiss
        onChoose = nil
        onDismiss = nil
        dismiss?()
        removeFromSuperview()
    }

    fileprivate func showFailure(for choice: ProjectFolderSwitchChoice) {
        messageLabel.stringValue = failureMessage(choice)
        messageLabel.textColor = .systemOrange
    }

    var messageForTesting: String { messageLabel.stringValue }
    var pathForTesting: String { path }
    var choiceTitlesForTesting: [String] { choiceButtons.map(\.title) }
    var controlsFitForTesting: Bool {
        let firstChoice = choiceButtons.first?.frame.minX
            ?? dismissButton.frame.minX
        let lastChoice = choiceButtons.last?.frame.maxX
            ?? messageLabel.frame.maxX
        return messageLabel.frame.maxX <= firstChoice + 0.5
            && lastChoice <= dismissButton.frame.minX + 0.5
            && dismissButton.frame.maxX <= bounds.maxX + 0.5
            && messageLabel.frame.minX >= bounds.minX - 0.5
    }
    func chooseForTesting(_ index: Int) {
        guard choiceButtons.indices.contains(index) else { return }
        choicePressed(choiceButtons[index])
    }
    func acceptForTesting() { chooseForTesting(0) }
    func dismissForTesting() { dismissPressed() }
}

private final class PairedProjectFolderSwitchCoordinator {
    private let choices: [ProjectFolderSwitchChoice]
    private let interfaceFontFamily: String?
    private var onChoose: ((Int) -> Bool)?
    private var prompts: [WeakProjectFolderPrompt] = []

    init(
        choices: [ProjectFolderSwitchChoice],
        interfaceFontFamily: String?,
        onChoose: @escaping (Int) -> Bool
    ) {
        self.choices = choices
        self.interfaceFontFamily = interfaceFontFamily
        self.onChoose = onChoose
    }

    func present(first: NSView, second: NSView) {
        for host in [first, second] {
            guard let header = host.projectFolderPromptHeader else { continue }
            let prompt = ProjectFolderSwitchPromptView(
                message: "Folder driver:",
                choices: choices,
                interfaceFontFamily: interfaceFontFamily,
                onChoose: { index in self.choose(index) },
                onDismiss: { self.dismissAll() },
                failureMessage: { choice in
                    let displayPath = (choice.path as NSString)
                        .abbreviatingWithTildeInPath
                    return "Could not switch to \(displayPath). "
                        + "Finish the active process and try again."
                })
            prompt.setAccessibilityLabel(
                "Which pane drives the current folder?")
            host.installProjectFolderSwitchPrompt(prompt, below: header)
            prompts.append(WeakProjectFolderPrompt(prompt))
        }
    }

    private func choose(_ index: Int) -> Bool {
        guard choices.indices.contains(index), let action = onChoose else {
            return false
        }
        guard action(index) else {
            for prompt in prompts.compactMap(\.value) {
                prompt.showFailure(for: choices[index])
            }
            return false
        }
        onChoose = nil
        dismissAll()
        return true
    }

    private func dismissAll() {
        onChoose = nil
        for prompt in prompts.compactMap(\.value) {
            prompt.removeFromSuperview()
        }
        prompts.removeAll()
    }
}

private final class WeakProjectFolderPrompt {
    weak var value: ProjectFolderSwitchPromptView?
    init(_ value: ProjectFolderSwitchPromptView) { self.value = value }
}

func showPairedProjectFolderSwitchPrompt(
    first: NSView,
    second: NSView,
    choices: [ProjectFolderSwitchChoice],
    interfaceFontFamily: String? = BundledTypography.interfaceFontFamily,
    onChoose: @escaping (Int) -> Bool
) {
    guard !choices.isEmpty else { return }
    PairedProjectFolderSwitchCoordinator(
        choices: choices,
        interfaceFontFamily: interfaceFontFamily,
        onChoose: onChoose
    ).present(first: first, second: second)
}

private extension NSView {
    var projectFolderPromptHeader: PaneHeaderView? {
        if let terminal = self as? TerminalView { return terminal.paneHeader }
        if let utility = self as? UtilityPaneView { return utility.paneHeader }
        return nil
    }

    func installProjectFolderSwitchPrompt(
        _ prompt: ProjectFolderSwitchPromptView,
        below header: PaneHeaderView
    ) {
        subviews.compactMap { $0 as? ProjectFolderSwitchPromptView }
            .forEach { $0.removeFromSuperview() }
        layoutSubtreeIfNeeded()
        prompt.frame = NSRect(
            x: header.frame.minX + 6,
            y: header.frame.minY - 4 - 34,
            width: max(0, header.frame.width - 12),
            height: 34)
        prompt.autoresizingMask = [.width, .minYMargin]
        addSubview(prompt, positioned: .above, relativeTo: nil)
    }

    func showProjectFolderSwitchPrompt(
        below header: PaneHeaderView,
        path: String,
        interfaceFontFamily: String?,
        onAccept: @escaping () -> Bool
    ) {
        let prompt = ProjectFolderSwitchPromptView(
            path: path,
            interfaceFontFamily: interfaceFontFamily,
            onAccept: onAccept)
        installProjectFolderSwitchPrompt(prompt, below: header)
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
